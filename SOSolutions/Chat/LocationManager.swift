import Combine
import CoreLocation
import UIKit

/// Where the caller is, in the forms the call needs.
struct LocationFix: Equatable {
    var address: String?          // "123 Main St, Albany, NY 12207"
    var landmark: String?         // "Washington Park"
    var latitude: Double
    var longitude: Double
    var accuracyMeters: Double

    /// For the dispatcher: the address (and a landmark), then coordinates a dispatcher can
    /// type into a map, and how accurate they are. Written out ("north", "west") so the
    /// text-to-speech voice doesn't read "minus". No final period: the server's intro puts
    /// it inside "They are located at … ."
    var spoken: String {
        var parts: [String] = []
        if let address {
            parts.append(landmark.map { "\(address), near \($0)" } ?? address)
        }
        parts.append("GPS latitude \(Self.degrees(latitude)) \(latitude >= 0 ? "north" : "south"), "
            + "longitude \(Self.degrees(longitude)) \(longitude >= 0 ? "east" : "west"), "
            + accuracyPhrase)
        return parts.joined(separator: "; ")
    }

    /// For the call screen: short enough for one line.
    var short: String {
        let place = address ?? "\(Self.degrees(latitude)), \(Self.degrees(longitude))"
        return "\(place) (±\(Self.roundedMeters(accuracyMeters)) m)"
    }

    private var accuracyPhrase: String {
        let meters = Self.roundedMeters(accuracyMeters)
        return accuracyMeters > 100
            ? "accurate only to about \(meters) meters"
            : "accurate to about \(meters) meters"
    }

    // 4 decimals is about 11 m; absolute value, the hemisphere is said in words.
    private static func degrees(_ value: Double) -> String {
        String(format: "%.4f", abs(value))
    }

    private static func roundedMeters(_ value: Double) -> Int {
        max(5, Int((value / 5).rounded()) * 5)
    }
}

/// The caller's current location for the call: a best-accuracy fix taken within a few
/// seconds, then reverse-geocoded. `onCoordinates` fires as soon as there's a fix (so the
/// call has *something* if geocoding is slow); `completion` gets the full result, or nil
/// when location is off or no fix came.
final class LocationManager: NSObject, CLLocationManagerDelegate, ObservableObject {
    /// Location permission is off: the call screen tells the user to say where they are.
    @Published private(set) var isDenied = false

    private let manager = CLLocationManager()
    private let geocoder = CLGeocoder()
    private var waiters: [(onCoordinates: (LocationFix) -> Void, completion: (LocationFix?) -> Void)] = []
    private var best: CLLocation?
    private var isUpdating = false
    private var deadline: DispatchWorkItem?

    /// Stop early at this accuracy; otherwise take the best fix after `maxWait`.
    private let goodEnoughMeters: CLLocationAccuracy = 20
    private let maxWait: TimeInterval = 3.5

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        isDenied = [.denied, .restricted].contains(manager.authorizationStatus)
    }

    func requestFix(onCoordinates: @escaping (LocationFix) -> Void = { _ in },
                    completion: @escaping (LocationFix?) -> Void) {
        waiters.append((onCoordinates, completion))
        guard !isUpdating else { return } // joins the fix already being taken
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization() // continues in didChangeAuthorization
        case .authorizedWhenInUse, .authorizedAlways:
            start()
        default:
            finish(nil)
        }
    }

    static func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    private func start() {
        isUpdating = true
        best = nil
        manager.startUpdatingLocation()
        let work = DispatchWorkItem { [weak self] in self?.stopAndGeocode() }
        deadline = work
        DispatchQueue.main.asyncAfter(deadline: .now() + maxWait, execute: work)
    }

    private func stopAndGeocode() {
        guard isUpdating else { return }
        isUpdating = false
        deadline?.cancel()
        deadline = nil
        manager.stopUpdatingLocation()

        guard let location = best else {
            finish(nil)
            return
        }
        var fix = LocationFix(
            address: nil, landmark: nil,
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            accuracyMeters: max(location.horizontalAccuracy, 0)
        )
        for waiter in waiters { waiter.onCoordinates(fix) }

        geocoder.reverseGeocodeLocation(location) { [weak self] placemarks, _ in
            if let p = placemarks?.first {
                let street = [p.subThoroughfare, p.thoroughfare].compactMap { $0 }.joined(separator: " ")
                let stateZip = [p.administrativeArea, p.postalCode].compactMap { $0 }.joined(separator: " ")
                let parts = [street, p.locality ?? "", stateZip].filter { !$0.isEmpty }
                fix.address = parts.isEmpty ? nil : parts.joined(separator: ", ")
                fix.landmark = p.areasOfInterest?.first
            }
            DispatchQueue.main.async { self?.finish(fix) }
        }
    }

    private func finish(_ fix: LocationFix?) {
        let current = waiters
        waiters = []
        for waiter in current { waiter.completion(fix) }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        isDenied = [.denied, .restricted].contains(manager.authorizationStatus)
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            if !waiters.isEmpty && !isUpdating { start() }
        case .denied, .restricted:
            finish(nil)
        default:
            break
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        for location in locations where location.horizontalAccuracy >= 0 {
            if best == nil || location.horizontalAccuracy < best!.horizontalAccuracy {
                best = location
            }
        }
        if let best, best.horizontalAccuracy <= goodEnoughMeters {
            stopAndGeocode()
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // kCLErrorLocationUnknown is temporary: keep waiting for the deadline.
        if (error as? CLError)?.code == .locationUnknown { return }
        if isUpdating { stopAndGeocode() } else { finish(nil) }
    }
}
