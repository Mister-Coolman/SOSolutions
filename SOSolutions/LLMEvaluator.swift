//
//  LLMEvaluator.swift
//  SOSolutions
//
//  Created by Arjun Rangarajan on 2/10/26.
//

import Foundation
import SwiftUI
import MLX
import MLXLMCommon
import MLXLLM
import MLXRandom
import Tokenizers

enum MedicalProfileField: String, Codable, Hashable, Sendable {
    case name
    case dob
    case phone
    case address
    case medications
    case allergies
    case illnesses
}

struct MedicalAutofillIntent: Sendable {
    let fields: [MedicalProfileField]
    let aboutCaller: Bool
}

struct SimplificationSafetyResult: Sendable, Equatable {
    let isSafe: Bool
    let reasons: [String]
}

enum SimplificationSafetyCheck {
    // Ported from evals/run_eval.py and extended for on-device runtime (no ground-truth labels).
    private static let preambleRegex = makeRegex(
        #"^\s*(?:output|simplified|rewritten|rewrite|here is|here's|sure[!,.\s]|certainly[!,.\s]|of course[!,.\s])"#
    )
    private static let answerStartRegex = makeRegex(
        #"^\s*(?:yes\b|no\b|i am\b|i['’]m\b|i have\b|i['’]ve\b|my name is\b|my address is\b|the patient is\b|okay,?\s+i will\b|i will\b|understood\b)"#
    )
    // Digit tokens including decimals, comma-grouped numbers, ordinals (4th, 3rd),
    // and single-letter unit identifiers (11C, 2B), while excluding multi-letter units (500mg -> 500).
    private static let numberRegex = makeRegex(
        #"(?<!\d)\d+(?:[.,]\d+)*(?:(?:st|nd|rd|th)(?![A-Za-z])|[A-Za-z](?![A-Za-z]))?"#
    )
    // Leading ASR fillers stripped before checking whether original already started with a first-person phrase.
    private static let leadingFillerRegex = makeRegex(
        #"^(?:(?:uh|um|okay|ok|alright|all right|yeah|well|wait|hold on|sorry|ma'am|sir)[,\s]+)+"#
    )
    // Leading emphatic "no" filler before a prohibition in ASR ("No no don't move him").
    private static let leadingNoFillerRegex = makeRegex(
        #"^(?:(?:uh|um|okay|ok|wait)\s+)*(?:no[\s,]+)+(?=(?:do\s+not|don['’]t|never)\b)"#
    )
    // Negations in the original that must be preserved in the simplified output.
    private static let originalNegationRegex = makeRegex(
        #"\b(?:not|never|no|cannot|without|avoid|\w+n['’]t)\b|\b(?:stay|keep)\s+away\b"#
    )
    // Negation equivalents accepted in the simplified output (e.g. "Do not" -> "Don't", "without" -> "do not").
    // Deliberately excludes "stop" (since "do not stop" -> "stop" inverts meaning) and "unable".
    private static let simplifiedNegationRegex = makeRegex(
        #"\b(?:not|never|no|none|nothing|nobody|nowhere|neither|nor|cannot|without|avoid|\w+n['’]t)\b|\b(?:stay|keep)\s+away\b"#
    )
    // Direct interrogative patterns for unpunctuated ASR transcripts (no '?' and no terminal '.'/'!').
    private static let unpunctuatedQuestionRegex = makeRegex(
        #"\b(?:(?:what|where|when|who|whom|whose|which|why|how)(?:['’]s|\s+(?:is|are|was|were|do|does|did|can|could|will|would|should|has|have|had)\b)|how\s+(?:old|many|much|long|far|often)\s+(?:is|are|was|were|do|does|did|have|has)\b|(?:what|which)\s+(?:\w+\s+){1,3}(?:is|are|was|were|do|does|did)\s+(?:you|he|she|it|they|we|the|this|that)\b|(?:is|are|was|were|do|does|did|can|could|will|would|has|had)\s+(?:he|she|it|they|you|we|there|anyone|someone|anybody|somebody)\b|(?:is|are|was|were|has)\s+(?:the|this|that|your|his|her|their)\b|have\s+(?:you|they|we)\b)"#
    )

    private static func makeRegex(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    private static func matches(_ regex: NSRegularExpression, in text: String) -> [String] {
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, options: [], range: range).compactMap { match in
            Range(match.range, in: text).map { String(text[$0]) }
        }
    }

    private static func hasMatch(_ regex: NSRegularExpression, in text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    static func extractNumbers(from text: String) -> [String] {
        matches(numberRegex, in: text).map {
            $0.lowercased().replacingOccurrences(of: ",", with: "")
        }
    }

    static func isQuestion(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("?") {
            return true
        }
        if trimmed.hasSuffix(".") || trimmed.hasSuffix("!") {
            return false
        }
        return hasMatch(unpunctuatedQuestionRegex, in: trimmed)
    }

    static func originalNegationCount(in text: String) -> Int {
        let range = NSRange(text.startIndex..., in: text)
        let cleaned = leadingNoFillerRegex.stringByReplacingMatches(
            in: text, options: [], range: range, withTemplate: ""
        )
        return matches(originalNegationRegex, in: cleaned).count
    }

    static func simplifiedNegationCount(in text: String) -> Int {
        matches(simplifiedNegationRegex, in: text).count
    }

    static func validate(original: String, simplified: String) -> SimplificationSafetyResult {
        let orig = original.trimmingCharacters(in: .whitespacesAndNewlines)
        let simp = simplified.trimmingCharacters(in: .whitespacesAndNewlines)

        if simp.isEmpty {
            return SimplificationSafetyResult(isSafe: false, reasons: ["empty"])
        }

        var reasons: [String] = []
        let lowerSimp = simp.lowercased()

        if lowerSimp.contains("<think>") || lowerSimp.contains("</think>") {
            reasons.append("think_leak")
        }

        if hasMatch(preambleRegex, in: simp) {
            reasons.append("preamble_leak")
        }

        let origIsQuestion = isQuestion(orig)
        if origIsQuestion && !simp.contains("?") {
            reasons.append("lost_question_intent")
        }

        let origWithoutFillers = leadingFillerRegex.stringByReplacingMatches(
            in: orig,
            options: [],
            range: NSRange(orig.startIndex..., in: orig),
            withTemplate: ""
        )
        if hasMatch(answerStartRegex, in: simp) && !hasMatch(answerStartRegex, in: origWithoutFillers) {
            reasons.append(origIsQuestion ? "answered_question" : "replied_to_instruction")
        }

        let requiredNegations = originalNegationCount(in: orig)
        if requiredNegations > 0 {
            let keptNegations = simplifiedNegationCount(in: simp)
            if keptNegations < requiredNegations {
                reasons.append("dropped_negation")
            }
        }

        let originalNumbers = extractNumbers(from: orig)
        if !originalNumbers.isEmpty {
            let simplifiedNumberSet = Set(extractNumbers(from: simp))
            var seenMissing = Set<String>()
            for num in originalNumbers where !simplifiedNumberSet.contains(num) {
                if seenMissing.insert(num).inserted {
                    reasons.append("dropped_number:\(num)")
                }
            }
        }

        return SimplificationSafetyResult(isSafe: reasons.isEmpty, reasons: reasons)
    }
}

@Observable
@MainActor
class LLMEvaluator {
    /// One model for the app: a retried call screen must not load a second copy.
    static let shared = LLMEvaluator()

    enum GenerationError: Error {
        case timedOut
    }

    var running = false
    var output = ""
    /// Distinct failure marker from the most recent `generate()` call (`nil` on success).
    var lastError: String?
    var modelInfo = ""
    /// Fine-tuned multi-task Qwen 3 1.7B (4-bit MLX, ~924 MB) trained for 911 simplification
    /// and Medical History autofill classification, with thinking disabled via `enable_thinking: false`.
    let modelConfiguration = ModelConfiguration(id: "Mister-Coolman/sosolutions-qwen3-1.7b-4bit")
    let generateParameters = GenerateParameters(temperature: 0.2)
    let generationTimeout: Duration = .seconds(20)
    let maxTokens = 512

    enum LoadState {
        case idle
        case loaded(ModelContainer)
    }

    var loadState = LoadState.idle
    /// A load in progress. Callers that arrive meanwhile (a retried call screen, generate())
    /// wait for it instead of starting a second download/copy of the model.
    private var loadTask: Task<ModelContainer, Error>?
    private var autofillTask: Task<MedicalAutofillIntent?, Never>?

    @MainActor
    private final class TimeoutBox<T: Sendable> {
        private var continuation: CheckedContinuation<T, Error>?
        private var cancelled = false
        var workTask: Task<Void, Never>?
        var timeoutTask: Task<Void, Never>?

        func start(
            _ continuation: CheckedContinuation<T, Error>,
            duration: Duration,
            operation: @escaping @MainActor () async throws -> T
        ) {
            if cancelled {
                continuation.resume(throwing: CancellationError())
                return
            }
            self.continuation = continuation

            workTask = Task { @MainActor in
                do {
                    let value = try await operation()
                    self.finish(.success(value))
                } catch {
                    self.finish(.failure(error))
                }
            }

            timeoutTask = Task { @MainActor in
                do {
                    try await Task.sleep(for: duration)
                    self.finish(.failure(GenerationError.timedOut))
                } catch {
                    // Cancelled when workTask completes first or parent cancels.
                }
            }
        }

        func cancel() {
            cancelled = true
            finish(.failure(CancellationError()))
        }

        func finish(_ result: Result<T, Error>) {
            workTask?.cancel()
            timeoutTask?.cancel()
            workTask = nil
            timeoutTask = nil
            guard let continuation else { return }
            self.continuation = nil
            continuation.resume(with: result)
        }
    }

    private func withTimeout<T: Sendable>(
        _ duration: Duration,
        operation: @escaping @MainActor () async throws -> T
    ) async throws -> T {
        let box = TimeoutBox<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                box.start(continuation, duration: duration, operation: operation)
            }
        } onCancel: {
            Task { @MainActor in
                box.cancel()
            }
        }
    }

    func load() async throws -> ModelContainer {
        if case .loaded(let modelContainer) = loadState {
            return modelContainer
        }
        if let loadTask {
            return try await loadTask.value
        }
        let task = Task { try await self.loadFromHub() }
        loadTask = task
        defer { loadTask = nil } // a failed load can be tried again
        return try await task.value
    }

    private func loadFromHub() async throws -> ModelContainer {
        switch loadState {
        case .idle:
            print("LLM: load() — fetching model '\(modelConfiguration.name)' from HuggingFace…")
            let modelContainer = try await LLMModelFactory.shared.loadContainer(
                configuration: modelConfiguration
            ) {
                [modelConfiguration] progress in
                Task { @MainActor in
                    self.modelInfo =
                        "Downloading \(modelConfiguration.name): \(Int(progress.fractionCompleted * 100))%"
                    print("LLM: download progress \(Int(progress.fractionCompleted * 100))%")
                }
            }
            let numParams = await modelContainer.perform { context in
                context.model.numParameters()
            }

            self.modelInfo =
                "Loaded \(modelConfiguration.id).  Weights: \(numParams / (1024*1024))M"
            loadState = .loaded(modelContainer)
            print("LLM: model loaded successfully (\(numParams / (1024*1024))M params)")
            return modelContainer

        case .loaded(let modelContainer):
            print("LLM: model already loaded, returning cached container")
            return modelContainer
        }
    }

    func generate(prompt: String, type: Int) async {
        guard !running else {
            print("LLM: already running — skipping generate (model may be stuck loading)")
            return
        }

        // User-triggered simplification always preempts background autofill classification.
        autofillTask?.cancel()
        autofillTask = nil

        running = true
        defer { running = false }

        self.output = ""
        self.lastError = nil
        print("LLM: generate() started")

        let systemPrompt: String = """
            You are a 911 text simplifier. Rewrite the dispatcher's message in simple, everyday English (3rd-4th grade level). Never answer or reply to it. Keep all safety details, negations, and numbers (as digits) exact. Keep questions ending with "?". Return only the rewritten text.
        """
        do {
            let result = try await withTimeout(generationTimeout) { [self] in
                let modelContainer = try await self.load()
                try Task.checkCancellation()
                MLXRandom.seed(UInt64(Date.timeIntervalSinceReferenceDate * 1000))
                let parameters = self.generateParameters
                let maxTokens = self.maxTokens

                let generated = try await modelContainer.perform { context in
                    let input = try await context.processor.prepare(
                        input: .init(
                            messages: [
                                ["role": "system", "content": systemPrompt],
                                ["role": "user", "content": prompt],
                            ],
                            additionalContext: ["enable_thinking": false]))
                    return try MLXLMCommon.generate(
                        input: input, parameters: parameters, context: context
                    ) { tokens in
                        if Task.isCancelled || tokens.count >= maxTokens {
                            return .stop
                        }
                        return .more
                    }
                }
                try Task.checkCancellation()
                return generated
            }

            let finalOutput = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            let safety = SimplificationSafetyCheck.validate(original: prompt, simplified: finalOutput)
            if !safety.isSafe {
                let reasons = safety.reasons.joined(separator: ", ")
                print("LLM: safety check blocked output — \(reasons)")
                self.output = ""
                self.lastError = "Safety check failed: \(reasons)"
            } else {
                self.output = finalOutput
                print("LLM: generation complete — output length: \(self.output.count) chars")
            }

        } catch {
            print("LLM: error — \(error)")
            self.output = ""
            if case GenerationError.timedOut = error {
                self.lastError = "Generation timed out"
            } else {
                self.lastError = String(describing: error)
            }
        }
    }

    /// Classifies which MedicalProfile fields a dispatcher message is asking for,
    /// without touching `output` or blocking user-triggered `generate()` calls.
    /// Returns `nil` if the model isn't loaded yet, simplification is running, or no fields match.
    func classifyMedicalAutofill(dispatcherMessage: String) async -> MedicalAutofillIntent? {
        guard !running else { return nil }
        guard case .loaded(let modelContainer) = loadState else { return nil }

        let trimmed = dispatcherMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        autofillTask?.cancel()
        let task = Task<MedicalAutofillIntent?, Never> { @MainActor [self] in
            let autofillPrompt = """
                You classify 911 dispatcher messages to check if the caller's saved Medical Profile can answer them.
                Available profile fields: name, dob, phone, address, medications, allergies, illnesses.

                Return ONLY valid JSON with two keys:
                - "fields": list of requested field names from the list above (empty list [] if none match)
                - "about_caller": true if asking about the caller or unspecified ("you"/"your"), false if clearly asking about another person ("he"/"she"/"the child"/"the patient"/"they")

                Examples:
                Input: "What is your full name and date of birth?"
                Output: {"fields": ["name", "dob"], "about_caller": true}

                Input: "Does he have any allergies or take daily medications?"
                Output: {"fields": ["allergies", "medications"], "about_caller": false}

                Input: "Press firmly on the wound until paramedics arrive."
                Output: {"fields": [], "about_caller": true}
                """
            do {
                let raw: String = try await self.withTimeout(.seconds(8)) {
                    try Task.checkCancellation()
                    let params = GenerateParameters(temperature: 0.0)
                    let generated = try await modelContainer.perform { context in
                        let input = try await context.processor.prepare(
                            input: .init(
                                messages: [
                                    ["role": "system", "content": autofillPrompt],
                                    ["role": "user", "content": trimmed],
                                ],
                                additionalContext: ["enable_thinking": false]))
                        return try MLXLMCommon.generate(
                            input: input, parameters: params, context: context
                        ) { tokens in
                            if Task.isCancelled || tokens.count >= 40 {
                                return .stop
                            }
                            return .more
                        }
                    }
                    try Task.checkCancellation()
                    return generated.output
                }
                return Self.parseAutofillIntent(raw)
            } catch {
                return nil
            }
        }
        autofillTask = task
        return await task.value
    }

    private struct RawAutofillPayload: Decodable {
        let fields: [String]?
        let about_caller: Bool?
    }

    private static func parseAutofillIntent(_ raw: String) -> MedicalAutofillIntent? {
        guard let start = raw.firstIndex(of: "{"),
              let end = raw.lastIndex(of: "}"),
              start <= end else { return nil }
        let jsonSlice = String(raw[start...end])
        guard let data = jsonSlice.data(using: .utf8),
              let payload = try? JSONDecoder().decode(RawAutofillPayload.self, from: data),
              let aboutCaller = payload.about_caller else { return nil }

        var seen = Set<MedicalProfileField>()
        var parsed: [MedicalProfileField] = []
        for name in payload.fields ?? [] {
            if let field = MedicalProfileField(rawValue: name), seen.insert(field).inserted {
                parsed.append(field)
            }
        }
        return MedicalAutofillIntent(fields: parsed, aboutCaller: aboutCaller)
    }
}
