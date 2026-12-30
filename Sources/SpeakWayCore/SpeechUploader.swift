import Foundation

/// Sends captured audio for transcription, one request at a time, each with its own usage receipt.
/// It holds the key, settings and voice reference of one attempt.
@MainActor public final class SpeechUploader {
    /// OpenAI did not answer, or refused the request. The live connection fails with the same error.
    /// The recording stays, but only a click sends it again.
    public struct RequestFailed: LocalizedError {
        /// The HTTP status of the answer. Nil when no answer arrived.
        public let status: Int?
        public var rejectedKey: Bool { status == 401 }
        public init(status: Int?) { self.status = status }

        public var errorDescription: String? {
            switch status {
            case nil: return "The connection to OpenAI was lost before the transcript arrived. Check your connection, then try again."
            case 401, 403: return "OpenAI rejected this request. Check your API key and access to the transcription model."
            case 404: return "OpenAI does not offer this speech model to you. Check the model in Settings, or turn off Only my voice, then try again."
            case 413: return "OpenAI rejected the audio as too large. Record a shorter turn and try again."
            case 429: return "OpenAI is rate limiting transcription requests. Wait a moment, then try again."
            case 400: return "OpenAI could not accept the audio transcription request. Check model access and try again."
            case let status?: return "OpenAI transcription failed with HTTP \(status). Check your connection and model access, then try again."
            }
        }
    }

    private let key: String
    private let settings: Settings
    private let mode: VoiceMode
    private let usage: UsageStore
    private let client: SpeechHTTPClient
    private let reference: CachedVoiceReference?
    private var meter: SpeechUsageMeter?
    private var cancelled = false

    public init(key: String, settings: Settings, mode: VoiceMode, usage: UsageStore, client: SpeechHTTPClient,
                reference: CachedVoiceReference? = nil) {
        self.key = key; self.settings = settings; self.mode = mode
        self.usage = usage; self.client = client; self.reference = reference
    }

    /// Transcribes everything in `pcm` with the model chosen in Settings. A live model takes no files, so
    /// OpenAI's current file model stands in for it.
    public func transcribe(pcm: Data) async throws -> SpeakerTranscription.Result {
        let model = settings.transcriptionModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let takesFiles = !model.isEmpty && !model.hasPrefix("gpt-live") && !model.hasPrefix("gpt-realtime")
        return try await transcribe(takesFiles ? .quietRoom(model: model) : .quietRoom(), pcm: pcm)
    }

    public func transcribe(_ route: SpeakerTranscription, pcm: Data) async throws -> SpeakerTranscription.Result {
        let upload = try await route.prepare(pcm: pcm, key: key, locale: settings.locale, keywords: settings.keywords,
                                             cachedReference: reference)
        try checkCancellation()
        let meter = SpeechUsageMeter(store: usage, mode: mode, model: upload.modelName)
        self.meter = meter
        defer { self.meter = nil }
        // Count the audio before it leaves. A cancelled or lost request may still be billed.
        meter.willSendAudio()
        meter.didSendAudio(bytes: upload.sentPCMBytes)
        let data: Data, response: HTTPURLResponse
        do { (data, response) = try await client.send(upload.request) }
        catch {
            meter.finish(providerSeconds: nil, completed: false)
            try checkCancellation()
            throw RequestFailed(status: nil)
        }
        guard (200..<300).contains(response.statusCode) else {
            meter.reject()
            try checkCancellation()
            throw RequestFailed(status: response.statusCode)
        }
        meter.finish(providerSeconds: upload.providerDuration(in: data), completed: true)
        try checkCancellation()
        return try upload.transcript(from: data)
    }

    /// The receipt of a request in flight is complete at once. Cancelling the calling task stops the request.
    public func cancel() {
        cancelled = true
        meter?.finish(providerSeconds: nil, completed: false)
    }

    private func checkCancellation() throws {
        try Task.checkCancellation()
        if cancelled { throw CancellationError() }
    }
}
