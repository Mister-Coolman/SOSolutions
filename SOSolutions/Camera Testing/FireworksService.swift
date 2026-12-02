//
//  FireworksService.swift
//  SOSolutions
//
//  Created by Arjun Rangarajan on 3/4/26.
//

import Foundation
import SwiftUI

struct FireworksService {
    private static let modelName = "accounts/fireworks/models/deepseek-v4p1-flash"

    static func analyzeImage(_ image: UIImage) async throws -> [String] {
        await AppAttestManager.shared.authorize()

        guard let imageData = image.jpegData(compressionQuality: 0.8) else {
            throw URLError(.badURL)
        }

        let base64Image = imageData.base64EncodedString()

        guard let url = URL(string: "\(SecretsHelper.getServerBaseURL())/fireworks/chat"),
              url.host != nil else {
            throw URLError(.badURL)
        }

        let prompt = """
            You are responsible for conveying critical information to a 911 dispatcher. You are facilitating communication between members of the deaf community and emergency services. When a user takes an image of their surroundings or other critical information pertaining to the situation, your role is to translate the visual information into text in a manner that is relevant, precise, and does not lose meaning.

            Important rules to follow:

            Focus and understand the image taken by the user, and record ALL critical information pertaining to it (for example, if the image taken is of a laceration, critical information to record should be approximate laceration depth, height, placement, blood-loss level, etc.)

            If unsure (<70% confident) about the identity of an object, do not lie or hallucinate, say you are unsure. The goal of this prompt is to ensure the safety of the user in life-or-death scenarios.

            Return ONLY a numbered list of three descriptions that follow the guidelines listed above exactly. Each description should adhere to all of the guidelines, but they must use different wording. Do not return three identical statements. Do not return statements that do not contain all critical medical, environmental, and social information that pose a threat to the user.
            
            Limit each explanation to 25-30 words. The most important thing is to ensure that all information returned is accurate. Do NOT lie at all. 
            """
        
        let requestBody: [String: Any] = [
            "model": modelName,
            "max_tokens": 400,
            // Qwen 3.6 Plus: disable internal thinking so the response is the
            // final answer only, not a chain-of-thought preamble.
            // "enable_thinking": false,
            "reasoning_effort": "none",
            "messages": [
                [
                    "role": "user",
                    "content": [
                        [
                            "type": "text",
                            "text": prompt
                        ],
                        [
                            "type": "image_url",
                            "image_url": [
                                "url": "data:image/jpeg;base64,\(base64Image)"
                            ]
                        ]
                    ]
                ]
            ],
            "temperature": 0.5
        ]
        
        var request = SecretsHelper.serverRequest(url: url)
        request.httpMethod = "POST"
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 60
        
        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)
        
        let (data, response) = try await URLSession.shared.data(for: request)

        // Log raw response to help diagnose format issues
        if let raw = String(data: data, encoding: .utf8) {
            print("Fireworks raw response: \(raw.prefix(800))")
        }

        if (response as? HTTPURLResponse)?.statusCode == 401 {
            AppAttestManager.shared.invalidateToken()
        }
        guard let httpResponse = response as? HTTPURLResponse,
              200...299 ~= httpResponse.statusCode else {
            throw NSError(domain: "FireworksService", code: 0, userInfo: [NSLocalizedDescriptionKey: "Invalid response from API."])
        }

        do {
            let decoded = try JSONDecoder().decode(FireworksResponse.self, from: data)
            let msg = decoded.choices.first?.message
            let text = msg?.content ?? msg?.reasoning_content ?? ""
            guard !text.isEmpty else {
                print("Fireworks: decoded OK but both content and reasoning_content are nil/empty")
                throw NSError(domain: "FireworksService", code: 1, userInfo: [NSLocalizedDescriptionKey: "Empty response content."])
            }
            return parseDescriptions(from: text)
        } catch {
            print("Fireworks decode error: \(error)")
            throw error
        }
    }

    private static func parseDescriptions(from text: String) -> [String] {
        // Strip any preamble lines that don't start with a digit
        let lines = text
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        // Find where the numbered list actually starts
        let numbered = lines.filter { $0.first?.isNumber == true }
        let source = numbered.isEmpty ? lines : numbered

        // Prefix each description with a disclaimer so the dispatcher knows
        // the message is AI-generated from a caller-taken image.
        let disclaimer = "AI-generated description of caller's image: "

        return source
            .map { $0.replacingOccurrences(of: #"^\d+[.)\s]+\s*"#, with: "",
                                           options: .regularExpression) }
            .filter { !$0.isEmpty }
            .prefix(3)
            .map { disclaimer + String($0) }
    }
}

struct FireworksResponse: Codable {
    let choices: [Choice]
}

struct Choice: Codable {
    let message: Msg
}

struct Msg: Codable {
    let content: String?           // null when thinking mode active
    let reasoning_content: String? // fallback
}
