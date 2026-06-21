import Foundation

// MARK: - Orchestrator Protocol

protocol AIOrchestrating {
    func activeBackend(for task: AITask) async throws -> any AIBackend
    func generate(_ request: AIRequest) async throws -> AIResponse
    func stream(_ request: AIRequest) -> AsyncThrowingStream<AITokenEvent, Error>
}

// MARK: - AI Orchestrator

@MainActor
final class AIOrchestrator: ObservableObject, AIOrchestrating {
    
    static let shared = AIOrchestrator()
    
    private let storage = UserDefaults.standard
    @Published var activeBackendOverride: AIBackendID? = nil {
        didSet {
            if let override = activeBackendOverride {
                let name: String
                switch override {
                case .appleFoundation: name = "Apple Intelligence"
                case .gemmaLocal: name = "Gemma 2 2B"
                case .qwenLocal: name = "Qwen 3.5 (Peptide)"
                }
                toastMessage = "Switched to \(name)"
                
                // Persist the selection
                UserDefaults.standard.set(override.rawValue, forKey: "selectedAIBackend")
                
                // Clear toast after 2 seconds
                Task {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    if self.toastMessage == "Switched to \(name)" {
                        self.toastMessage = nil
                    }
                }
            }
        }
    }
    @Published var isGenerating: Bool = false
    @Published var toastMessage: String? = nil
        
    private let appleBackend: AppleFoundationBackend
    private let gemmaBackend: LocalLlamaBackend
    private let qwenBackend: LocalLlamaBackend
    private let safetyFilter: HealthSafetyFilter
    private let telemetry: AITelemetry
    
    init(
        appleBackend: AppleFoundationBackend? = nil,
        gemmaBackend: LocalLlamaBackend? = nil,
        qwenBackend: LocalLlamaBackend? = nil,
        safetyFilter: HealthSafetyFilter? = nil,
        telemetry: AITelemetry? = nil
    ) {
        self.appleBackend = appleBackend ?? AppleFoundationBackend()
        self.gemmaBackend = gemmaBackend ?? LocalLlamaBackend(
            id: "gemma_local",
            displayName: "Gemma 2 2B",
            manifest: ModelManifest.gemma2_default,
            promptType: .gemma
        )
        self.qwenBackend = qwenBackend ?? LocalLlamaBackend(
            id: "qwen_local",
            displayName: "Qwen 3.5 (Peptide)",
            manifest: ModelManifest.qwen_peptide,
            promptType: .chatML
        )
        self.safetyFilter = safetyFilter ?? HealthSafetyFilter()
        self.telemetry = telemetry ?? AITelemetry()
        
        // Load persisted backend preference
        if let saved = storage.string(forKey: "selectedAIBackend"),
           let id = AIBackendID(rawValue: saved) {
            self.activeBackendOverride = id
        }
    }
    
    // MARK: - Backend Selection
    
    nonisolated func activeBackend(for task: AITask) async throws -> any AIBackend {
        // Obey override if set
        if let override = await MainActor.run(body: { activeBackendOverride }) {
            switch override {
            case .appleFoundation:
                if case .degraded = await appleBackend.healthCheck() {
                    try? await appleBackend.prepare()
                }
                return appleBackend
            case .gemmaLocal:
                if case .degraded = await gemmaBackend.healthCheck() {
                    try? await gemmaBackend.prepare()
                }
                return gemmaBackend
            case .qwenLocal:
                if case .degraded = await qwenBackend.healthCheck() {
                    try? await qwenBackend.prepare()
                }
                return qwenBackend
            }
        }
        
        // Priority 1: Gemma local for general tasks
        let gemmaHealth = await gemmaBackend.healthCheck()
        switch gemmaHealth {
        case .healthy:
            return gemmaBackend
        case .degraded:
            try? await gemmaBackend.prepare()
            return gemmaBackend
        default:
            break
        }
        
        // Priority 2: Qwen local fallback
        let qwenHealth = await qwenBackend.healthCheck()
        switch qwenHealth {
        case .healthy:
            return qwenBackend
        case .degraded:
            try? await qwenBackend.prepare()
            return qwenBackend
        default:
            break
        }
        
        // Priority 3: Apple Foundation fallback
        let appleHealth = await appleBackend.healthCheck()
        switch appleHealth {
        case .healthy:
            return appleBackend
        case .degraded, .unavailable:
            try? await appleBackend.prepare()
            let newHealth = await appleBackend.healthCheck()
            if case .healthy = newHealth {
                return appleBackend
            }
        }
        
        throw AIError.noBackendAvailable
    }
    
    // MARK: - Generate
    
    // MARK: - Generate
    
    nonisolated func generate(_ request: AIRequest) async throws -> AIResponse {
        await MainActor.run { isGenerating = true }
        
        defer {
            // Use synchronous MainActor access to avoid race condition
            Task { @MainActor [weak self] in self?.isGenerating = false }
        }
        
        // Pre-generation safety check
        let safetyResult = await safetyFilter.checkInput(request.userPrompt, task: request.task)
        switch safetyResult {
        case .blocked(let category):
            throw AIError.safetyTriggered(category: category)
        case .cautionRequired(let warning):
            // Append safety disclaimer to the request context
            let modifiedRequest = AIRequest(
                task: request.task,
                userPrompt: request.userPrompt,
                systemPrompt: (request.systemPrompt ?? "") + "\n\nIMPORTANT: Always include this disclaimer in your response: \(warning)",
                images: request.images,
                retrievedContext: request.retrievedContext,
                generationConfig: request.generationConfig,
                tools: request.tools,
                outputSchema: request.outputSchema,
                conversationID: request.conversationID
            )
            return try await performGenerate(modifiedRequest)
        case .safe:
            break
        }
        
        return try await performGenerate(request)
    }
    
    /// Internal generation logic shared by direct and caution-modified requests
    private nonisolated func performGenerate(_ request: AIRequest) async throws -> AIResponse {
        let backend = try await activeBackend(for: request.task)
        
        // Ensure backend is prepared
        try await backend.prepare()
        
        let startTime = Date()
        
        do {
            let response = try await backend.generate(request)
            
            // Post-generation safety check
            let outputSafety = await safetyFilter.checkOutput(response.text, task: request.task)
            if case .blocked(let category) = outputSafety {
                throw AIError.safetyTriggered(category: category)
            }
            
            // Log telemetry
            let duration = Date().timeIntervalSince(startTime) * 1000
            await telemetry.log(
                backendID: backend.id,
                task: request.task,
                latencyMs: duration,
                tokensIn: response.metadata.tokensIn,
                tokensOut: response.metadata.tokensOut,
                success: true
            )
            
            return response
        } catch {
            let duration = Date().timeIntervalSince(startTime) * 1000
            await telemetry.log(
                backendID: backend.id,
                task: request.task,
                latencyMs: duration,
                tokensIn: 0,
                tokensOut: 0,
                success: false,
                failureReason: error.localizedDescription
            )
            throw error
        }
    }
    
    // MARK: - Stream
    
    nonisolated func stream(_ request: AIRequest) -> AsyncThrowingStream<AITokenEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                await MainActor.run { isGenerating = true }
                
                do {
                    // Pre-generation safety check
                    let safetyResult = await safetyFilter.checkInput(request.userPrompt, task: request.task)
                    if case .blocked(let category) = safetyResult {
                        throw AIError.safetyTriggered(category: category)
                    }
                    
                    let backend = try await activeBackend(for: request.task)
                    
                    // Ensure backend is prepared
                    try await backend.prepare()
                    
                    let stream = backend.stream(request)
                    var fullResponse = ""
                    
                    for try await event in stream {
                        fullResponse += event.token
                        
                        // Post-generation safety check on chunks is hard, but we can check periodically or at the end
                        // For now, we yield the token
                        continuation.yield(event)
                        
                        if event.isComplete {
                            // Final safety check
                            let outputSafety = await safetyFilter.checkOutput(fullResponse, task: request.task)
                            if case .blocked(let category) = outputSafety {
                                continuation.finish(throwing: AIError.safetyTriggered(category: category))
                                return
                            }
                            
                            await MainActor.run { isGenerating = false }
                            continuation.finish()
                            return
                        }
                    }
                    
                    await MainActor.run { isGenerating = false }
                    continuation.finish()
                } catch {
                    await MainActor.run { isGenerating = false }
                    continuation.finish(throwing: error)
                }
            }
        }
    }
}