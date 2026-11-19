import Foundation
import Combine

@MainActor public protocol SpeechSession: AnyObject {
    func start(onText: @escaping (String) -> Void, onLevel: @escaping (Float) -> Void, onFailure: @escaping (Error) -> Void) async throws
    func finish(onStatus: @MainActor (String) -> Void) async throws -> String
    func cancel()
}

/// Progress reported by the text provider while a turn is processing.
public enum ProcessingUpdate: Sendable {
    case preview(String)
    /// OpenAI failed or did not answer in time; `provider` is now producing the text.
    case fallback(provider: String)
}

@MainActor public final class VoiceController: ObservableObject {
    public enum Phase: String { case idle, preparing, listening, processing, ready, failed }
    @Published public private(set) var phase: Phase = .idle
    @Published public private(set) var mode: VoiceMode = .dictate
    @Published public private(set) var transcript = ""
    @Published public private(set) var preContext = ""
    @Published public private(set) var previewText = ""
    @Published public private(set) var processingTitle = ""
    /// Set while the fallback provider is producing this turn's text, for the capture bar.
    @Published public private(set) var fallbackProvider: String?
    @Published public private(set) var result: TextResult?
    @Published public private(set) var resultWasEdited = false
    @Published public private(set) var error: String?
    @Published public private(set) var level: Float = 0
    @Published public private(set) var liveDictationStatus: LiveDictationStatus = .off
    public var busy: Bool { [.preparing, .listening, .processing].contains(phase) }
    public var didFinish: ((VoiceMode, TextResult) -> Void)?
    /// Bounds the model call once the transcript is final. A slow or silent provider
    /// fails the turn so the captured speech stays visible instead of an endless spinner.
    /// Ask gets longer because web search can run before any text arrives.
    public var processingTimeout: (VoiceMode) -> Duration = { $0 == .ask ? .seconds(120) : .seconds(45) }
    private var generation: UUID?
    private var session: (any SpeechSession)?
    private var work: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var process: ((TextRequest, @escaping @MainActor (ProcessingUpdate) -> Void) async throws -> TextResult)?
    private var selection = ""
    private var targetLanguage = "English"
    private var webSearch = false
    private var liveSession: LiveDictationSession?
    private var liveUpdate: Task<Void, Never>?
    private var previewUpdate: Task<Void, Never>?
    private var pendingPreview = ""
    public init() {}

    public func start(mode: VoiceMode, selection: String, preContext: String = "", settings: Settings, session: any SpeechSession,
                      liveTarget: (any LiveDictationTarget)? = nil,
                      process: @escaping (TextRequest, @escaping @MainActor (ProcessingUpdate) -> Void) async throws -> TextResult) {
        guard !busy else { return }
        if mode == .translate && selection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && preContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            reject("Select text in another app first. If the app does not expose its selection, copy it and use ‘Use clipboard’.")
            return
        }
        guard selection.count <= 24_000 else { reject("Select a shorter passage (up to 24,000 characters)."); return }
        guard preContext.count <= 24_000 else { reject("Use a shorter transcription as context (up to 24,000 characters)."); return }
        self.mode = mode; self.selection = mode == .dictate ? "" : selection
        self.preContext = preContext
        self.targetLanguage = settings.targetLanguage; self.webSearch = settings.webSearch
        self.process = process; self.session = session
        if settings.onlyMyVoice {
            processingTitle = settings.adaptiveVoiceMatching ? "Checking for background sound…" : "Matching your voice…"
        } else {
            processingTitle = "Finishing your transcript…"
        }
        liveUpdate?.cancel(); liveUpdate = nil; liveSession?.stop(); liveSession = nil
        liveDictationStatus = .off
        // Speaker matching happens only after capture finishes. Never let a
        // previously enabled live-typing preference bypass that boundary.
        if mode == .dictate && settings.autoInsert && settings.liveDictation && !settings.onlyMyVoice {
            liveSession = liveTarget.flatMap { LiveDictationSession(target: $0) }
            liveDictationStatus = liveSession == nil ? .unavailable : .typing
        }
        clearPreview(); fallbackProvider = nil
        transcript = ""; result = nil; resultWasEdited = false; error = nil; level = 0
        let id = UUID(); generation = id; phase = .preparing
        work = Task { [self] in
            do {
                try await session.start(onText: { [weak self] text in
                    guard let self, self.generation == id else { return }
                    self.transcript = text
                    self.scheduleLiveUpdate(id: id)
                }, onLevel: { [weak self] level in
                    guard let self, self.generation == id else { return }
                    self.level = level
                }, onFailure: { [weak self] error in self?.fail(error, id: id) })
                guard generation == id, !Task.isCancelled else { session.cancel(); return }
                phase = .listening
                deadline = Task {
                    try? await Task.sleep(for: .seconds(300))
                    if !Task.isCancelled, generation == id, phase == .listening { finish() }
                }
            } catch { fail(error, id: id) }
        }
    }

    public func finish() {
        guard phase == .listening, let id = generation, let session, let process else { return }
        phase = .processing; level = 0; deadline?.cancel()
        work = Task { [self] in
            do {
                let finalText = try await session.finish { [weak self] title in
                    guard let self, self.generation == id, self.phase == .processing else { return }
                    self.processingTitle = title
                }
                guard generation == id, !Task.isCancelled else { return }
                transcript = finalText
                scheduleLiveUpdate(id: id)
                let request = TextRequest(mode: mode, transcript: finalText, selection: selection,
                                          preContext: preContext,
                                          targetLanguage: targetLanguage, webSearch: webSearch)
                try request.validate()
                processingTitle = request.mode == .dictate ? "Polishing your words…" : Self.activity(for: request.mode) + "…"
                deadline = Task { [weak self] in
                    try? await Task.sleep(for: self?.processingTimeout(request.mode) ?? .seconds(45))
                    guard let self, !Task.isCancelled, generation == id, phase == .processing else { return }
                    work?.cancel()
                    fail(SpeakWayError.message("\(Self.activity(for: request.mode)) took too long. Your transcript is still available; try again."), id: id)
                }
                let output = try await process(request) { [weak self] update in
                    guard let self, self.generation == id, self.phase == .processing else { return }
                    switch update {
                    case .preview(let text): self.updatePreview(text, id: id)
                    case .fallback(let provider):
                        // OpenAI's partial text is abandoned; the capture bar shows the switch instead.
                        self.clearPreview(); self.fallbackProvider = provider
                        self.processingTitle = "Switching to \(provider)…"
                    }
                }
                guard generation == id, !Task.isCancelled else { return }
                guard !output.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw SpeakWayError.message("The model returned no text. Your transcript is still available.")
                }
                liveUpdate?.cancel(); liveUpdate = nil; deadline?.cancel()
                result = output; phase = .ready; self.session = nil
                clearPreview()
                didFinish?(mode, output)
            } catch { fail(error, id: id) }
        }
    }

    public func cancel() {
        clearPreview(); fallbackProvider = nil
        generation = nil; work?.cancel(); deadline?.cancel(); session?.cancel()
        liveUpdate?.cancel(); liveUpdate = nil; liveSession?.cancel(); liveSession = nil
        liveDictationStatus = .off
        work = nil; session = nil; process = nil; level = 0; phase = .idle
        transcript = ""; result = nil; error = nil; selection = ""; preContext = ""
    }

    public func reject(_ message: String) {
        guard !busy else { return }
        clearPreview(); fallbackProvider = nil
        liveUpdate?.cancel(); liveUpdate = nil; liveSession?.stop(); liveSession = nil
        liveDictationStatus = .off
        result = nil; transcript = ""; preContext = ""; error = message; phase = .failed
    }

    private static func activity(for mode: VoiceMode) -> String {
        switch mode {
        case .dictate: return "Polishing"
        case .translate: return "Translating"
        case .ask: return "Finding an answer"
        }
    }

    private func fail(_ error: Error, id: UUID) {
        guard generation == id else { return }
        clearPreview()
        generation = nil; deadline?.cancel(); session?.cancel(); session = nil
        liveUpdate?.cancel(); liveUpdate = nil; liveSession?.stop()
        if let liveSession { liveDictationStatus = liveSession.status }
        self.error = error.localizedDescription; level = 0; phase = .failed
    }

    @discardableResult public func editResult(_ text: String) -> Bool {
        guard phase == .ready, mode == .dictate, let result,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.count <= 24_000 else { return false }
        self.result = TextResult(text: text, sources: result.sources, note: result.note)
        resultWasEdited = true
        // Editing never replays automatic insertion or changes raw speech.
        return true
    }

    /// Called after the result is published, instead of inserting it a second time.
    public func completeLiveDictation() {
        guard phase == .ready, mode == .dictate, let result, let liveSession else { return }
        liveSession.finish(RichTextDocument(result.text).plainText)
        liveDictationStatus = liveSession.status
    }

    private func clearPreview() {
        previewUpdate?.cancel(); previewUpdate = nil
        pendingPreview = ""; previewText = ""
    }

    private func updatePreview(_ text: String, id: UUID) {
        pendingPreview = text
        // Show the first text immediately; coalesce subsequent UI revisions.
        if previewText.isEmpty { previewText = text }
        guard previewUpdate == nil else { return }
        previewUpdate = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard let self, generation == id, phase == .processing else { return }
            previewUpdate = nil
            previewText = pendingPreview
        }
    }

    private func scheduleLiveUpdate(id: UUID) {
        guard liveDictationStatus == .typing, liveUpdate == nil else { return }
        // Coalesce streaming deltas; no extra model requests or per-token AX work.
        liveUpdate = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled, generation == id, busy else { return }
            liveUpdate = nil
            liveSession?.update(transcript)
            if let liveSession { liveDictationStatus = liveSession.status }
        }
    }
}
