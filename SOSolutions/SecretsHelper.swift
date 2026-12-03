//
//  SecretsHelper.swift
//  SOSolutions
//
//  Created by Arjun Rangarajan on 3/5/26.
//

import Foundation

struct SecretsHelper {

    // Converts any common phone number format to E.164 (e.g. "(518) 555-1234" → "+15185551234").
    // Returns nil if the result isn't a plausible E.164 number.
    static func normalizeToE164(_ input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasPlus = trimmed.hasPrefix("+")
        let digits = trimmed.filter { $0.isNumber }

        var candidate: String
        if hasPlus {
            candidate = "+" + digits
        } else if digits.count == 10 {
            candidate = "+1" + digits          // assume US
        } else if digits.count == 11 && digits.hasPrefix("1") {
            candidate = "+" + digits           // US with country code
        } else {
            candidate = digits                 // leave bare for validation
        }

        let pattern = #"^\+[1-9]\d{7,14}$"#
        guard candidate.range(of: pattern, options: .regularExpression) != nil else {
            return nil
        }
        return candidate
    }

    // For display only (dial with the E.164 form): "+15185551234" -> "+1 (518) 555-1234".
    // Other numbers are shown as they are.
    static func displayFormat(_ number: String) -> String {
        let digits = Array(number.dropFirst(2))
        guard number.hasPrefix("+1"), digits.count == 10, digits.allSatisfy(\.isNumber) else {
            return number
        }
        let s = String(digits)
        let area = s.prefix(3), mid = s.dropFirst(3).prefix(3), last = s.suffix(4)
        return "+1 (\(area)) \(mid)-\(last)"
    }

    static func getPhoneNumbers() -> [String] {
        guard let numbersString = Bundle.main.object(forInfoDictionaryKey: "PHONE_NUMBERS") as? String else {
            print("PHONE_NUMBERS not found in Info.plist")
            return []
        }
        
        let numbers = numbersString
            .components(separatedBy: ",")
            .compactMap { normalizeToE164($0) }
        
        return numbers
    }
    static func getArray(for key: String) -> [String] {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String else {
            print("⚠️ Key \(key) not found in Info.plist")
            return []
        }
        return value
            .components(separatedBy: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
    
    // Base URL of SOSolutions-Server, e.g. "https://example.up.railway.app" (no trailing slash).
    static func getServerBaseURL() -> String {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "SERVER_BASE_URL") as? String,
              !value.isEmpty, !value.hasPrefix("$(") else {
            print("SERVER_BASE_URL not set — add it to SOSolutions/Configs/*.xcconfig")
            return ""
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    // Shared key the server expects in the X-App-Key header.
    static func getAppAPIKey() -> String {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "APP_API_KEY") as? String,
              !value.isEmpty, !value.hasPrefix("$(") else {
            print("APP_API_KEY not set — add it to SOSolutions/Configs/Secrets.xcconfig")
            return ""
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // URLRequest to SOSolutions-Server with the app key and App Attest token (if any) attached.
    static func serverRequest(url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue(getAppAPIKey(), forHTTPHeaderField: "X-App-Key")
        if let token = AppAttestManager.shared.currentToken {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }
}
