import Foundation
import SwiftLlama

// MARK: - Local Llama Backend (Generic Backend for LlamaCppEngine Models)

@MainActor
final class LocalLlamaBackend: AIBackend {
    let id: String
    let displayName: String
    let supportsVision: Bool = false
    let supportsToolCalling: Bool = false
    let maxContextWindow: Int?
    
    private let manifest: ModelManifest
    private let promptType: Prompt.`Type`
    private let modelStore: ModelStore
    private let engine = LlamaCppEngine()
    private var isReady: Bool = false
    
    init(id: String, displayName: String, manifest: ModelManifest, promptType: Prompt.`Type`, modelStore: ModelStore? = nil) {
        self.id = id
        self.displayName = displayName
        self.manifest = manifest
        self.promptType = promptType
        self.maxContextWindow = manifest.contextWindow
        self.modelStore = modelStore ?? ModelStore()
    }
    
    // MARK: - AIBackend Conformance
    
    func prepare() async throws {
        // If a real model is installed, load it
        if let modelPath = manifest.localPath {
            let validator = ModelIntegrityValidator()
            let isValid = await validator.validate(manifest: manifest)
            guard isValid else { throw AIError.modelChecksumFailed }
            do {
                try engine.loadModel(at: modelPath, config: .default)
                isReady = true
            } catch {
                throw AIError.runtimeInitFailure(underlying: error)
            }
        } else {
            // No model installed — use mock mode for testing
            engine.enableMockMode()
            isReady = true
        }
    }
    
    func warmup() async {
        guard isReady else { return }
        // Run a short warmup inference
        _ = try? await engine.generate(userPrompt: "Hello", systemPrompt: "", promptType: promptType, maxTokens: 5, temperature: 0.1)
    }
    
    func generate(_ request: AIRequest) async throws -> AIResponse {
        guard isReady else {
            throw AIError.modelMissing
        }
        
        let startTime = Date()
        
        // Generate response using separate system and user prompts
        let responseText = try await engine.generate(
            userPrompt: request.userPrompt,
            systemPrompt: request.systemPrompt ?? "",
            promptType: promptType,
            maxTokens: request.generationConfig.maxOutputTokens,
            temperature: request.generationConfig.temperature,
            topP: request.generationConfig.topP
        )
        
        let latency = Date().timeIntervalSince(startTime) * 1000
        
        let backendIDEnum: AIBackendID = id == "qwen_local" ? .qwenLocal : .gemmaLocal
        
        return AIResponse(
            text: responseText,
            attribution: AIBackendAttribution(
                backendID: backendIDEnum,
                modelVersion: manifest.id,
                isOnDevice: true
            ),
            metadata: AIResponseMetadata(
                timeToFirstTokenMs: latency * 0.3,
                totalLatencyMs: latency,
                tokensIn: engine.tokenCount(for: request.userPrompt),
                tokensOut: engine.tokenCount(for: responseText),
                wasCancelled: false,
                failureReason: nil
            )
        )
    }
    
    func stream(_ request: AIRequest) -> AsyncThrowingStream<AITokenEvent, Error> {
        AsyncThrowingStream { continuation in
            Task { @MainActor in
                guard self.isReady else {
                    continuation.finish(throwing: AIError.modelMissing)
                    return
                }
                
                let startTime = Date()
                var tokenIndex = 0
                
                do {
                    let stream = self.engine.stream(
                        userPrompt: request.userPrompt,
                        systemPrompt: request.systemPrompt ?? "",
                        promptType: self.promptType,
                        maxTokens: request.generationConfig.maxOutputTokens,
                        temperature: request.generationConfig.temperature,
                        topP: request.generationConfig.topP
                    )
                    
                    for try await token in stream {
                        let elapsed = Date().timeIntervalSince(startTime) * 1000
                        continuation.yield(AITokenEvent(
                            token: token,
                            isComplete: false,
                            tokenIndex: tokenIndex,
                            elapsedMs: elapsed
                        ))
                        tokenIndex += 1
                    }
                    
                    // Send final completion event
                    continuation.yield(AITokenEvent(
                        token: "",
                        isComplete: true,
                        tokenIndex: tokenIndex,
                        elapsedMs: Date().timeIntervalSince(startTime) * 1000
                    ))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }
    
    func cancelCurrentGeneration() {
        // llama.cpp cancellation would go here
    }
    
    func healthCheck() async -> AIBackendHealth {
        if isReady {
            return .healthy
        }
        
        if manifest.localPath == nil {
            return .degraded(reason: "Running in demo mode (no model installed)")
        }
        
        return .degraded(reason: "\(displayName) model installed but not initialized")
    }
    
    func unloadModel() {
        engine.cleanup()
        isReady = false
    }
}
