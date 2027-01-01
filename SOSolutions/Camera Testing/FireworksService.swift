//
//  FireworksService.swift
//  SOSolutions
//
//  Created by Arjun Rangarajan on 3/4/26.
//

import Foundation
import SwiftUI

struct PhotoDescription: Identifiable, Equatable, Decodable {
    let id = UUID()
    let focus: String
    let text: String

    private enum CodingKeys: String, CodingKey {
        case focus
        case text
    }
}

struct FireworksService {
    private struct PhotoDescriptionsResponse: Decodable {
        let descriptions: [PhotoDescription]
    }

    static func analyzeImage(_ image: UIImage) async throws -> [PhotoDescription] {
        await AppAttestManager.shared.authorize()

        guard let imageData = image.jpegData(compressionQuality: 0.8) else {
            throw URLError(.badURL)
        }

        let base64Image = imageData.base64EncodedString()

        guard let url = URL(string: "\(SecretsHelper.getServerBaseURL())/fireworks/chat"),
              url.host != nil else {
            throw URLError(.badURL)
        }

        let requestBody: [String: Any] = [
            "image": "data:image/jpeg;base64,\(base64Image)"
        ]

        var request = SecretsHelper.serverRequest(url: url)
        request.httpMethod = "POST"
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 60
        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)

        let (data, response) = try await URLSession.shared.data(for: request)

        if let raw = String(data: data, encoding: .utf8) {
            print("Fireworks raw response: \(raw.prefix(800))")
        }

        if (response as? HTTPURLResponse)?.statusCode == 401 {
            AppAttestManager.shared.invalidateToken()
        }
        guard let httpResponse = response as? HTTPURLResponse,
              200...299 ~= httpResponse.statusCode else {
            throw NSError(
                domain: "FireworksService",
                code: 0,
                userInfo: [NSLocalizedDescriptionKey: "Invalid response from API."]
            )
        }

        do {
            let decoded = try JSONDecoder().decode(PhotoDescriptionsResponse.self, from: data)
            guard !decoded.descriptions.isEmpty else {
                print("Fireworks: decoded OK but descriptions array is empty")
                throw NSError(
                    domain: "FireworksService",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Empty response content."]
                )
            }
            return decoded.descriptions
        } catch {
            print("Fireworks decode error: \(error)")
            throw error
        }
    }
}
