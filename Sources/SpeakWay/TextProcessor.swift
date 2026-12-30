import Foundation
import FoundationModels
import SpeakWayCore

@MainActor enum TextProcessor {
    private static let client = TextHTTPClient()
    static var localAvailability: String {
        switch SystemLanguageModel.default.availability {
        case .available: return "Ready on this Mac"
        case .unavailable(.appleIntelligenceNotEnabled): return "Enable Apple Intelligence in System Settings"
        case .unavailable(.modelNotReady): return "Apple Intelligence is still downloading its model"
        case .unavailable(.deviceNotEligible): return "Apple Intelligence is not available on this Mac"
        case .unavailable: return "Apple Intelligence is unavailable"
        @unknown default: return "Apple Intelligence availability is unknown"
        }
    }

    static func run(_ request: TextRequest, settings: Settings, key: String, fallbackKey: String = "", usage: UsageStore? = nil,
                    onPreview: @escaping @MainActor (String) -> Void = { _ in },
                    onFallback: @escaping @MainActor (String) -> Void = { _ in }) async throws -> TextResult {
        try request.validate(); try Task.checkCancellation()
        switch settings.textProvider {
        case .apple:
            guard SystemLanguageModel.default.availability == .available else { throw SpeakWayError.message(localAvailability + ". Choose OpenAI or Ollama in Settings to continue.") }
            guard request.input.count < 10_000 else { throw SpeakWayError.message("This passage is too long for Apple Intelligence. Select less text or choose OpenAI or Ollama.") }
            let session = LanguageModelSession(instructions: request.instructions)
            let response = try await session.respond(to: request.input, options: GenerationOptions(temperature: 0.2, maximumResponseTokens: 2048))
            try Task.checkCancellation()
            return TextResult(text: response.content)
        case .openAI:
            guard !key.isEmpty else { throw SpeakWayError.message("Add your OpenAI API key in Settings to continue.") }
            let note = request.mode == .ask && request.webSearch
                ? "\(TextFallback.title) answered instead, without web search."
                : "\(TextFallback.title) produced this text instead."
            let model = settings.openAIModel
            let primary: @MainActor (@escaping @MainActor () -> Void) async throws -> TextResult = { started in
                try await openAI(request, model: model, key: key, usage: usage, onStart: started, onPreview: onPreview)
            }
            var fallback: (@MainActor () async throws -> TextResult)?
            if !fallbackKey.isEmpty { fallback = { try await deepSeek(request, key: fallbackKey, usage: usage) } }
            return try await TextFallback.run(note: note, onFallback: { onFallback(TextFallback.title) }, primary: primary, fallback: fallback)
        case .thinkingMachines:
            guard !key.isEmpty else { throw SpeakWayError.message("Add your Tinker API key in Settings to try Inkling.") }
            let body = ProviderWire.inklingBody(request: request, model: settings.inklingModel)
            let data = try await client.post(url: URL(string: "https://tinker.thinkingmachines.dev/services/tinker-prod/anthropic/api/v1/messages")!,
                body: body, provider: "Thinking Machines", headers: ["x-api-key": key, "anthropic-version": "2023-06-01"])
            return try ProviderWire.decodeInkling(data)
        case .ollama:
            let body: [String: Any] = ["model": settings.ollamaModel, "stream": false, "messages": [
                ["role": "system", "content": request.instructions], ["role": "user", "content": request.input]
            ]]
            let data = try await client.post(url: URL(string: "http://127.0.0.1:11434/api/chat")!, body: body, provider: "Ollama")
            guard let result = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  result["done"] as? Bool == true,
                  let message = result["message"] as? [String: Any], let text = message["content"] as? String,
                  result["done_reason"] as? String != "length" else {
                throw SpeakWayError.message("Ollama did not return a complete answer. Check the model name or use a shorter request.")
            }
            return TextResult(text: text)
        }
    }

    private static func openAI(_ request: TextRequest, model: String, key: String, usage: UsageStore?,
                               onStart: @escaping @MainActor () -> Void, onPreview: @escaping @MainActor (String) -> Void) async throws -> TextResult {
        let body = ProviderWire.responseBody(request: request, model: model)
        var receipt = UsageRecord(mode: request.mode, kind: .text, model: model)
        usage?.record(receipt)
        defer { receipt.interrupt(); usage?.record(receipt) }
        let data = try await client.post(url: URL(string: "https://api.openai.com/v1/responses")!, body: body, provider: "OpenAI",
                                         headers: ["Authorization": "Bearer \(key)"], streaming: true, onStart: onStart,
                                         onRejected: { receipt.rejected() }, onPreview: onPreview,
                                         onResponse: { receipt.receiveResponse($0) })
        return try ProviderWire.decodeResponse(data)
    }

    /// The fallback has no web search tool, so Ask runs with search declared unavailable.
    private static func deepSeek(_ request: TextRequest, key: String, usage: UsageStore?) async throws -> TextResult {
        let request = TextRequest(mode: request.mode, transcript: request.transcript, selection: request.selection,
                                  preContext: request.preContext, targetLanguage: request.targetLanguage, webSearch: false,
                                  keywords: request.keywords)
        let body = ProviderWire.deepSeekBody(request: request, model: TextFallback.model)
        var receipt = UsageRecord(mode: request.mode, kind: .text, model: TextFallback.model)
        usage?.record(receipt)
        defer { receipt.interrupt(); usage?.record(receipt) }
        let data = try await client.post(url: TextFallback.url, body: body, provider: "DeepSeek", headers: ["Authorization": "Bearer \(key)"],
                                         onRejected: { receipt.rejected() }, onResponse: { receipt.receiveResponse($0) })
        return try ProviderWire.decodeDeepSeek(data)
    }
}
