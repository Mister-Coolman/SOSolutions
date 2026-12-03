//
//  AppAttestManager.swift
//  SOSolutions
//

import CryptoKit
import DeviceCheck
import Foundation

// Proves to SOSolutions-Server that requests come from a genuine copy of the app
// (Apple App Attest) and caches the short-lived bearer token the server returns.
// When App Attest is unavailable (simulator, build without the entitlement) or
// disabled on the server, requests fall back to X-App-Key only.
@MainActor
final class AppAttestManager {
    static let shared = AppAttestManager()

    private enum AttestError: Error {
        case unknownKey
        case disabledOnServer
        case badResponse(Int)
    }

    private let keyIdDefaultsKey = "appAttestKeyId"
    private let refreshMargin: TimeInterval = 30 * 60
    private var token: String?
    private var tokenExpiry = Date.distantPast
    private var inFlight: Task<Void, Never>?
    // After a failed attempt, skip attestation until this time so every server
    // request (dialing, each reply) doesn't repeat the failing round trips.
    private var retryAfter = Date.distantPast
    private let unavailableBackoff: TimeInterval = 15 * 60  // App Attest off (no entitlement / server)
    private let transientBackoff: TimeInterval = 30         // network or server hiccup

    var currentToken: String? {
        tokenExpiry > Date() ? token : nil
    }

    // Call when the server rejects the token (401) so the next authorize() gets a new one.
    func invalidateToken() {
        token = nil
        tokenExpiry = .distantPast
        retryAfter = .distantPast
    }

    // Ensures a token with at least `refreshMargin` left, if App Attest is available.
    func authorize() async {
        guard DCAppAttestService.shared.isSupported else { return }

        if tokenExpiry > Date().addingTimeInterval(refreshMargin) { return }
        if retryAfter > Date() { return }

        if let inFlight {
            await inFlight.value
            return
        }
        let task = Task {
            do {
                try await refreshToken()
            } catch {
                // DCError: this build/device can't attest (e.g. no App Attest entitlement).
                var unavailable = error is DCError
                if case AttestError.disabledOnServer = error { unavailable = true }
                let backoff = unavailable ? self.unavailableBackoff : self.transientBackoff
                self.retryAfter = Date().addingTimeInterval(backoff)
                print("App Attest failed (retrying in \(Int(backoff)) s): \(error)")
            }
        }
        inFlight = task
        await task.value
        inFlight = nil
    }

    private func refreshToken() async throws {
        let keyId = try await existingOrNewKeyId()
        do {
            try await requestSession(keyId: keyId)
        } catch AttestError.unknownKey {
            // Server lost the key, or the key is no longer valid on this device: attest a new one.
            UserDefaults.standard.removeObject(forKey: keyIdDefaultsKey)
            try await requestSession(keyId: try await existingOrNewKeyId())
        }
    }

    private func existingOrNewKeyId() async throws -> String {
        if let keyId = UserDefaults.standard.string(forKey: keyIdDefaultsKey) {
            return keyId
        }
        let challenge = try await fetchChallenge()
        let service = DCAppAttestService.shared
        let keyId = try await service.generateKey()
        let attestation = try await service.attestKey(keyId, clientDataHash: hash(challenge))
        let (_, status) = try await post("/attest/register", body: [
            "keyId": keyId,
            "attestation": attestation.base64EncodedString(),
            "challenge": challenge,
        ])
        guard status == 204 else { throw AttestError.badResponse(status) }
        UserDefaults.standard.set(keyId, forKey: keyIdDefaultsKey)
        return keyId
    }

    private func requestSession(keyId: String) async throws {
        let challenge = try await fetchChallenge()
        let assertion: Data
        do {
            assertion = try await DCAppAttestService.shared.generateAssertion(keyId, clientDataHash: hash(challenge))
        } catch let error as DCError where error.code == .invalidKey {
            throw AttestError.unknownKey
        }

        let (data, status) = try await post("/attest/session", body: [
            "keyId": keyId,
            "assertion": assertion.base64EncodedString(),
            "challenge": challenge,
        ])
        if status == 404 { throw AttestError.unknownKey }
        guard status == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let newToken = json["token"] as? String,
              let expiresIn = json["expiresIn"] as? Double else {
            throw AttestError.badResponse(status)
        }

        token = newToken
        tokenExpiry = Date().addingTimeInterval(expiresIn)
    }

    private func fetchChallenge() async throws -> String {
        guard let url = URL(string: "\(SecretsHelper.getServerBaseURL())/attest/challenge") else {
            throw URLError(.badURL)
        }
        let (data, response) = try await URLSession.shared.data(for: SecretsHelper.serverRequest(url: url))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404 { throw AttestError.disabledOnServer }
        guard status == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let challenge = json["challenge"] as? String else {
            throw AttestError.badResponse(status)
        }
        return challenge
    }

    private func post(_ path: String, body: [String: String]) async throws -> (Data, Int) {
        guard let url = URL(string: "\(SecretsHelper.getServerBaseURL())\(path)") else {
            throw URLError(.badURL)
        }
        var request = SecretsHelper.serverRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private func hash(_ challenge: String) -> Data {
        Data(SHA256.hash(data: Data(challenge.utf8)))
    }
}
