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
    let displayEveryNTokens = 4

    enum LoadState {
        case idle
        case loaded(ModelContainer)
    }

    var loadState = LoadState.idle
    /// A load in progress. Callers that arrive meanwhile (a retried call screen, generate())
    /// wait for it instead of starting a second download/copy of the model.
    private var loadTask: Task<ModelContainer, Error>?
    private var autofillTask: Task<MedicalAutofillIntent?, Never>?
    private var generationID = 0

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

        generationID += 1
        let runID = generationID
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
                let displayEveryNTokens = self.displayEveryNTokens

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
                        if Task.isCancelled {
                            return .stop
                        }
                        // Show the text in the view as it generates
                        if tokens.count % displayEveryNTokens == 0 {
                            let text = context.tokenizer.decode(tokens: tokens)
                            Task { @MainActor in
                                if self.generationID == runID && self.running {
                                    self.output = text
                                }
                            }
                        }
                        if tokens.count >= maxTokens {
                            return .stop
                        } else {
                            return .more
                        }
                    }
                }
                try Task.checkCancellation()
                return generated
            }

            if result.output != self.output {
                self.output = result.output
            }
            print("LLM: generation complete — output length: \(self.output.count) chars")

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
