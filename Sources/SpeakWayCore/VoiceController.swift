import Foundation
import Combine

/// One attempt to turn speech into text, made from the settings, key and voice samples of that moment.
/// The recording belongs to the turn. It outlives the attempt, so another attempt can use it.
@MainActor public protocol SpeechSession: AnyObject {
    var recording: PCMRecording { get }
    func start(onText: @escaping (String) -> Void, onLevel: @escaping (Float) -> Void, onFailure: @escaping (Error) -> Void) async throws
    /// Keeps the audio captured up to `end`, in seconds of system uptime, and turns the microphone off.
    /// Returns false when some of that audio may be missing.
    func stopMicrophone(at end: TimeInterval) async -> Bool
    /// Transcribes the recording. A session that never started transcribes the recording it was given.
    func finish(onStatus: @MainActor (String) -> Void) async throws -> String
    /// Tells the user what `finish` left out of the transcript.
    var note: String? { get }
    /// Turns the microphone off and closes every connection. The recording stays.
    func cancel()
}

extension SpeechSession {
    public var note: String? { nil }
}

/// Progress reported by the text provider while a turn is processing.
public enum ProcessingUpdate: Sendable {
    case preview(String)
    /// OpenAI failed or did not answer in time; `provider` is now producing the text.
    case fallback(provider: String)
}

@MainActor public final class VoiceController: ObservableObject {
    /// Turns the final transcript into the result.
    public typealias TextStep = (TextRequest, @escaping @MainActor (ProcessingUpdate) -> Void) async throws -> TextResult
    public enum Phase: String { case idle, preparing, listening, processing, ready, failed }

    /// What the user said, and what it refers to. It outlives a failed attempt, so another attempt can use it.
    private struct Turn {
        let mode: VoiceMode
        var selection: String
        var preContext: String
        let recording: PCMRecording
        /// All audio up to the finish press arrived.
        var recordingIsComplete = false
        var transcript = ""
        var liveStatus = LiveDictationStatus.off
        var canBeRetried: Bool { recording.count >= ProtectedSpeechRouting.minimumVerifiedBytes }
    }

    @Published public private(set) var phase: Phase = .idle
    @Published private var turn: Turn?
    /// The failed turn that a new recording is about to replace. It comes back when that recording does not start.
    private var kept: Turn?
    public var mode: VoiceMode { turn?.mode ?? .dictate }
    public var transcript: String { turn?.transcript ?? "" }
    public var selection: String { turn?.selection ?? "" }
    public var preContext: String { turn?.preContext ?? "" }
    public var liveDictationStatus: LiveDictationStatus { turn?.liveStatus ?? .off }
    /// The failed turn still holds its speech, so `retry` needs no new recording.
    public var canRetry: Bool { phase == .failed && turn?.canBeRetried == true }
    @Published public private(set) var previewText = ""
    @Published public private(set) var processingTitle = ""
    /// Set while the fallback provider is producing this turn's text, for the capture bar.
    @Published public private(set) var fallbackProvider: String?
    @Published public private(set) var result: TextResult?
    @Published public private(set) var resultWasEdited = false
    @Published public private(set) var error: String?
    /// The connection was lost, but recording goes on. The finished turn says so and offers another attempt.
    @Published public private(set) var liveTextStopped = false
    /// What the transcript may lack.
    @Published public private(set) var speechNote: String?
    @Published public private(set) var level: Float = 0
    public var busy: Bool { [.preparing, .listening, .processing].contains(phase) }
    public var didFinish: ((VoiceMode, TextResult) -> Void)?
    /// Bounds the model call once the transcript is final. A slow or silent provider
    /// fails the turn so the captured speech stays visible instead of an endless spinner.
    /// Ask gets longer because web search can run before any text arrives.
    public var processingTimeout: (VoiceMode) -> Duration = { $0 == .ask ? .seconds(120) : .seconds(45) }
    /// A recording this long ends by itself and is processed.
    public var recordingLimit: Duration = .seconds(300)
    /// When the current recording began to listen.
    public private(set) var listeningSince: Date?
    /// The attempt that may change this object. Every other attempt is over.
    private var generation: UUID?
    private var session: (any SpeechSession)?
    private var work: Task<Void, Never>?
    private var finishPress = SpeechEvent()
    /// In seconds of system uptime.
    private var finishPressedAt: TimeInterval?
    private var liveSession: LiveDictationSession?
    private var liveUpdate: Task<Void, Never>?
    private var previewUpdate: Task<Void, Never>?
    private var pendingPreview = ""
    public init() {}

    /// Records one turn. `onListening` runs once the microphone is on. Until then, a failed turn keeps its recording.
    public func start(mode: VoiceMode, selection: String, preContext: String = "", settings: Settings, session: any SpeechSession,
                      liveTarget: (any LiveDictationTarget)? = nil, onListening: @escaping () -> Void = {},
                      process: @escaping TextStep) {
        guard !busy else { return }
        var next = Turn(mode: mode, selection: mode == .dictate ? "" : selection, preContext: preContext, recording: session.recording)
        if let problem = Self.problem(with: next) { reject(problem); return }
        // Speaker matching happens only after capture finishes. Never let a
        // previously enabled live-typing preference bypass that boundary.
        liveSession = nil
        if mode == .dictate && settings.autoInsert && settings.liveDictation && !settings.onlyMyVoice {
            liveSession = liveTarget.flatMap { LiveDictationSession(target: $0) }
            next.liveStatus = liveSession?.status ?? .unavailable
        }
        kept = canRetry ? turn : nil
        turn = next
        result = nil; resultWasEdited = false; liveTextStopped = false
        finishPress = SpeechEvent(); finishPressedAt = nil
        if settings.onlyMyVoice {
            processingTitle = settings.adaptiveVoiceMatching ? "Checking for background sound…" : "Matching your voice…"
        } else {
            processingTitle = "Finishing your transcript…"
        }
        attempt(.preparing, session) { [self] id in
            try await session.start(onText: { [weak self] text in
                guard let self, generation == id else { return }
                turn?.transcript = text
                scheduleLiveUpdate(id: id)
            }, onLevel: { [weak self] level in
                guard let self, generation == id else { return }
                self.level = level
            }, onFailure: { [weak self] error in self?.fail(error, id: id) })
            // A cancelled start can still have turned the microphone on.
            guard generation == id else { return session.cancel() }
            onListening()
            kept?.recording.discard(); kept = nil
            listeningSince = Date(); phase = .listening
            try? await finishPress.wait(timeout: recordingLimit, message: "The recording reached its limit.")
            try check(id)
            let end = finishPressedAt ?? ProcessInfo.processInfo.systemUptime
            finishPressedAt = end
            // The turn listens until the microphone is off. Nothing here waits for the network.
            let complete = await session.stopMicrophone(at: end)
            try check(id)
            turn?.recordingIsComplete = complete
            if !complete, var turn { stopTyping(&turn); self.turn = turn }
            level = 0; phase = .processing
            try await finishAttempt(id, session, settings, process)
        }
    }

    /// Ends the recording. A press that arrives while the microphone starts ends the turn as soon as it can.
    public func finish() {
        guard phase == .preparing || phase == .listening, finishPressedAt == nil else { return }
        finishPressedAt = ProcessInfo.processInfo.systemUptime
        finishPress.resolve(.success(()))
    }

    /// Transcribes the recording of the failed turn again and processes it. The settings, the session and `process`
    /// are those of this moment, so a key, permission or voice sample that changed since then applies.
    /// The provider bills it again, so call this only for a click.
    public func retry(settings: Settings, session makeSession: (PCMRecording) throws -> any SpeechSession,
                      process: @escaping TextStep) {
        guard canRetry, let turn else { return }
        let session: any SpeechSession
        do {
            if let problem = Self.problem(with: turn) { throw SpeakWayError.message(problem) }
            session = try makeSession(turn.recording)
        } catch { self.error = error.localizedDescription; return }
        processingTitle = "Trying again…"
        attempt(.processing, session) { [self] id in try await finishAttempt(id, session, settings, process) }
    }

    /// Changes what the failed turn refers to, so another attempt sends what the panel shows.
    public func replaceContext(selection: String) {
        guard canRetry else { return }
        turn?.selection = mode == .dictate ? "" : selection
        turn?.preContext = ""
    }

    /// Runs `steps` as the only attempt. They get its id and must check it after each wait.
    private func attempt(_ phase: Phase, _ session: any SpeechSession, _ steps: @escaping (UUID) async throws -> Void) {
        let id = UUID(); generation = id
        self.session = session
        error = nil; speechNote = nil
        self.phase = phase
        work = Task { [weak self] in
            do {
                try self?.check(id)
                try await steps(id)
            } catch { self?.fail(error, id: id) }
        }
    }

    /// Stops an attempt that is over before it reads or changes anything that belongs to the next one.
    private func check(_ id: UUID) throws {
        guard generation == id else { throw CancellationError() }
    }

    private func finishAttempt(_ id: UUID, _ session: any SpeechSession, _ settings: Settings, _ process: TextStep) async throws {
        let transcript = try await session.finish { [weak self] title in
            guard let self, generation == id else { return }
            processingTitle = title
        }
        try check(id)
        guard var turn else { return }
        turn.transcript = transcript
        let notes = [turn.recordingIsComplete ? nil : "The recording ended early, so your last words may be missing.", session.note].compactMap { $0 }
        if !notes.isEmpty {
            speechNote = notes.joined(separator: " ")
            // Text that may lack words waits for the user, so nothing more is typed.
            stopTyping(&turn)
        }
        self.turn = turn
        scheduleLiveUpdate(id: id)
        let request = TextRequest(mode: turn.mode, transcript: transcript, selection: turn.selection, preContext: turn.preContext,
                                  targetLanguage: settings.targetLanguage, webSearch: settings.webSearch, keywords: settings.keywords)
        try request.validate()
        let activity = Self.activity(for: turn.mode)
        processingTitle = turn.mode == .dictate ? "Polishing your words…" : activity + "…"
        let timeout = Task { [weak self, limit = processingTimeout(turn.mode)] in
            do { try await Task.sleep(for: limit) } catch { return }
            self?.fail(SpeakWayError.message("\(activity) took too long. Your transcript is still available; try again."), id: id)
        }
        defer { timeout.cancel() }
        var output = try await process(request) { [weak self] update in
            guard let self, generation == id else { return }
            switch update {
            case .preview(let text): updatePreview(text, id: id)
            case .fallback(let provider):
                // OpenAI's partial text is abandoned; the capture bar shows the switch instead.
                clearPreview(); fallbackProvider = provider
                processingTitle = "Switching to \(provider)…"
            }
        }
        try check(id)
        guard !output.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SpeakWayError.message("The model returned no text. Your transcript is still available.")
        }
        if let speechNote { output.note = [speechNote, output.note].compactMap { $0 }.joined(separator: " ") }
        turn.recording.discard()
        result = output; phase = .ready
        self.session = nil
        endAttempt()
        didFinish?(turn.mode, output)
    }

    /// Ends the turn and lets go of its recording. A recording that has not started gives way to the turn it was to replace.
    public func cancel() {
        endAttempt()
        liveSession?.cancel(); liveSession = nil
        if restoreKeptTurn(because: nil) { return }
        turn?.recording.discard(); turn = nil
        result = nil; error = nil; speechNote = nil; phase = .idle
    }

    /// Says why no recording starts. A failed turn keeps its recording.
    public func reject(_ message: String) {
        guard !busy else { return }
        if canRetry { kept = turn }
        if restoreKeptTurn(because: message) { return }
        liveSession = nil; turn = nil
        result = nil; error = message; phase = .failed
    }

    /// Stops a turn whose recording has ended, for example before sleep, and keeps its speech for `retry`.
    /// Returns false when there is no such turn.
    @discardableResult public func interrupt(_ reason: String) -> Bool {
        guard phase == .processing || (phase == .listening && finishPressedAt != nil), let id = generation else { return false }
        fail(SpeakWayError.message(reason), id: id)
        return true
    }

    private static func activity(for mode: VoiceMode) -> String {
        switch mode {
        case .dictate: return "Polishing"
        case .translate: return "Translating"
        case .ask: return "Finding an answer"
        }
    }

    /// Why the text step cannot run with what the turn refers to.
    private static func problem(with turn: Turn) -> String? {
        if turn.mode == .translate, (turn.selection + turn.preContext).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Select text in another app first. If the app does not expose its selection, copy it and use ‘Use clipboard’."
        }
        if turn.selection.count > 24_000 { return "Select a shorter passage (up to 24,000 characters)." }
        if turn.preContext.count > 24_000 { return "Use a shorter transcription as context (up to 24,000 characters)." }
        return nil
    }

    /// Nothing of an attempt outlives it: no microphone, connection, request, or key.
    private func endAttempt() {
        generation = nil
        work?.cancel(); work = nil
        session?.cancel(); session = nil
        liveUpdate?.cancel(); liveUpdate = nil
        clearPreview(); fallbackProvider = nil; level = 0
    }

    private func stopTyping(_ turn: inout Turn) {
        guard let liveSession else { return }
        liveSession.stop(); turn.liveStatus = liveSession.status
    }

    private func restoreKeptTurn(because reason: String?) -> Bool {
        guard let kept else { return false }
        turn = kept; self.kept = nil; liveSession = nil
        error = [reason, "Your last \(kept.mode.title) recording is still here, so you can try it again."].compactMap { $0 }.joined(separator: " ")
        phase = .failed
        return true
    }

    private func fail(_ error: Error, id: UUID) {
        guard generation == id, var turn else { return }
        let endedByItself = phase == .listening && finishPressedAt == nil
        endAttempt()
        if restoreKeptTurn(because: error.localizedDescription) { return }
        stopTyping(&turn)
        if !turn.canBeRetried { turn.recording.discard() }
        self.turn = turn
        // Set the message before the phase, because observers of the phase store it.
        let hint = turn.canBeRetried && endedByItself ? "Choose Try again to use what you said so far." : nil
        self.error = [error.localizedDescription, speechNote, hint].compactMap { $0 }.joined(separator: " ")
        phase = .failed
    }

    public func liveTextDidStop() {
        if phase == .preparing || phase == .listening { liveTextStopped = true }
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
        turn?.liveStatus = liveSession.status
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
            if let liveSession { turn?.liveStatus = liveSession.status }
        }
    }
}
