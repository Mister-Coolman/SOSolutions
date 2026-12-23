import Combine
import CoreLocation
import UIKit

/// Where the caller is, in the forms the call needs.
struct LocationFix: Equatable {
    var address: String?          // "123 Main St, Albany, NY 12207", or "Albany, NY" when vague
    var landmark: String?         // "Washington Park"
    /// Too inaccurate for a street address (e.g. Precise Location off): only the town is given.
    var addressIsApproximate = false
    var latitude: Double
    var longitude: Double
    var accuracyMeters: Double

    /// For the dispatcher: the address (and a landmark), then coordinates a dispatcher can
    /// type into a map, and how accurate they are. Coordinates are always included, with
    /// or without an address: voice is the only way location reaches the dispatcher.
    /// Written out ("north", "west") so the text-to-speech voice doesn't read "minus". No
    /// final period: the server's intro puts it inside "They are located at … ."
    var spoken: String {
        var parts: [String] = []
        if let address {
            if addressIsApproximate {
                parts.append("somewhere in or near \(address)")
            } else {
                parts.append(landmark.map { "\(address), near \($0)" } ?? address)
            }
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

    // "Within" is a bound: round up, so 11.8 m is said as 15, not 10.
    private var accuracyPhrase: String {
        let meters = max(5, Int((accuracyMeters / 5).rounded(.up)) * 5)
        return accuracyMeters > 100
            ? "accurate only within \(meters) meters"
            : "accurate within \(meters) meters"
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
    /// Denied by the user (not restricted): Settings can turn it back on.
    @Published private(set) var canTurnOn = false

    private let manager = CLLocationManager()
    private var waiters: [Waiter] = []
    private var best: CLLocation?
    /// The best sample from before a joining request restarted the window: used only if no
    /// newer one comes (weak GPS), so a few-seconds-old fix beats "couldn't find you".
    private var staleBest: CLLocation?
    private let staleBestMaxAge: TimeInterval = 15
    private var isUpdating = false
    private var startedAt = Date.distantPast
    private var deadline: DispatchWorkItem?
    private var deadlineAt = Date.distantPast

    /// Stop early at this accuracy; otherwise take the best fix after the wait (3.5 s, or
    /// the `maxWait` a request asks for).
    private let goodEnoughMeters: CLLocationAccuracy = 20
    private let defaultMaxWait: TimeInterval = 3.5
    private var nextMaxWait: TimeInterval?
    /// Worse than this, a reverse-geocoded street is likely wrong: give the town only.
    private let streetAddressMaxMeters: CLLocationAccuracy = 100
    /// Info.plist NSLocationTemporaryUsageDescriptionDictionary key.
    private let fullAccuracyPurposeKey = "EmergencyCall"

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        isDenied = [.denied, .restricted].contains(manager.authorizationStatus)
        canTurnOn = manager.authorizationStatus == .denied
    }

    func requestFix(maxWait: TimeInterval? = nil,
                    onCoordinates: @escaping (LocationFix) -> Void = { _ in },
                    completion: @escaping (LocationFix?) -> Void) {
        waiters.append((onCoordinates, completion))
        if isUpdating {
            // Joins the fix being taken, but only fixes from now on count: a sample from
            // before this request could be where the user was, not where they are.
            restartWindow()
            return
        }
        nextMaxWait = maxWait
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization() // continues in didChangeAuthorization
        case .authorizedWhenInUse, .authorizedAlways:
            start()
        default:
            finishAll(nil)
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
        staleBest = nil
        startedAt = Date()
        // Precise Location off: ask for it for this call (the fix goes ahead either way).
        if manager.accuracyAuthorization == .reducedAccuracy {
            manager.requestTemporaryFullAccuracyAuthorization(withPurposeKey: fullAccuracyPurposeKey)
        }
        manager.startUpdatingLocation()
        scheduleDeadline(after: nextMaxWait ?? defaultMaxWait)
        nextMaxWait = nil
    }

    // Sets the samples so far aside (only a fallback) and waits at least the default time
    // again (or what was left of the running wait, if longer), for every waiter.
    private func restartWindow() {
        // The newest window's best: an older, more accurate one may be past its age limit.
        if let best { staleBest = best }
        best = nil
        startedAt = Date()
        scheduleDeadline(after: max(deadlineAt.timeIntervalSinceNow, defaultMaxWait))
    }

    private func scheduleDeadline(after wait: TimeInterval) {
        deadline?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.stopAndGeocode() }
        deadline = work
        deadlineAt = Date().addingTimeInterval(wait)
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }

    private func stopAndGeocode() {
        guard isUpdating else { return }
        deadline?.cancel()
        deadline = nil
        manager.stopUpdatingLocation()

        // These waiters get this fix; a request made while it's geocoded starts afresh.
        let batch = waiters
        waiters = []
        isUpdating = false

        let recentStale = staleBest.flatMap {
            $0.timestamp > Date().addingTimeInterval(-staleBestMaxAge) ? $0 : nil
        }
        staleBest = nil
        guard let location = best ?? recentStale else {
            finish(batch, nil)
            return
        }
        let accuracy = max(location.horizontalAccuracy, 0)
        let coordinatesOnly = LocationFix(
            address: nil, landmark: nil,
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            accuracyMeters: accuracy
        )
        for waiter in batch { waiter.onCoordinates(coordinatesOnly) }

        let approximate = accuracy > streetAddressMaxMeters
        // A new geocoder per lookup: one CLGeocoder runs one request at a time.
        CLGeocoder().reverseGeocodeLocation(location) { [weak self] placemarks, _ in
            var resolved = coordinatesOnly
            if let p = placemarks?.first {
                let street = approximate ? ""
                    : [p.subThoroughfare, p.thoroughfare].compactMap { $0 }.joined(separator: " ")
                let state = approximate ? p.administrativeArea
                    : [p.administrativeArea, p.postalCode].compactMap { $0 }.joined(separator: " ")
                let parts = [street, p.locality ?? "", state ?? ""].filter { !$0.isEmpty }
                resolved.address = parts.isEmpty ? nil : parts.joined(separator: ", ")
                resolved.addressIsApproximate = approximate
                resolved.landmark = approximate ? nil : p.areasOfInterest?.first
            }
            let result = resolved
            DispatchQueue.main.async { self?.finish(batch, result) }
        }
    }

    private typealias Waiter = (onCoordinates: (LocationFix) -> Void, completion: (LocationFix?) -> Void)

    private func finish(_ batch: [Waiter], _ fix: LocationFix?) {
        for waiter in batch { waiter.completion(fix) }
    }

    private func finishAll(_ fix: LocationFix?) {
        let batch = waiters
        waiters = []
        finish(batch, fix)
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        isDenied = [.denied, .restricted].contains(manager.authorizationStatus)
        canTurnOn = manager.authorizationStatus == .denied
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            if !waiters.isEmpty && !isUpdating { start() }
        case .denied, .restricted:
            finishAll(nil)
        default:
            break
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // Skip the cached fix iOS hands over first: it can be hours old yet look accurate.
        for location in locations
        where location.horizontalAccuracy >= 0 && location.timestamp > startedAt.addingTimeInterval(-2) {
            if best == nil || location.horizontalAccuracy < best!.horizontalAccuracy {
                best = location
            }
        }
        if let best, best.horizontalAccuracy <= goodEnoughMeters {
            stopAndGeocode()
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let code = (error as? CLError)?.code
        // kCLErrorLocationUnknown is temporary: keep waiting for the deadline.
        if code == .locationUnknown { return }
        if isUpdating {
            stopAndGeocode()
        } else if code == .denied {
            finishAll(nil)
        }
        // Otherwise (e.g. while the permission prompt is up) the request stays pending.
    }
}
