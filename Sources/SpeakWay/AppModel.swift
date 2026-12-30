import AppKit
import Combine
import SpeakWayCore

@MainActor final class AppModel: ObservableObject {
    let voice = VoiceController()
    let textAccess = TextAccess()
    let shortcuts = FnKeyMonitor()
    let usage: UsageStore
    @Published var mode: VoiceMode = .dictate
    @Published var settings: Settings
    @Published var showingSettings = false
    @Published var showingHistory = false
    @Published var showingUsage = false
    @Published var selectedText = ""
    @Published var selectionApp = ""
    @Published var delivery = ""
    @Published var shortcutReady = false
    @Published var systemFnActionSuppressed = false
    @Published var accessibilityReady = false
    @Published var savedKeys: Set<CredentialProvider> = []
    @Published var historyStatus = ""
    @Published var historyRevision = 0
    @Published private(set) var voiceSamples = VoiceSamples()
    @Published private(set) var voiceSampleError = ""
    @Published private(set) var voiceEnrollmentBusy = false
    @Published private(set) var voiceEnrollmentListening = false
    @Published private(set) var voiceEnrollmentLevel: Float = 0
    @Published private(set) var voiceEnrollmentKind: VoiceSampleKind?
    @Published private(set) var voiceSamplesUnreadable = false
    @Published private(set) var voiceMatcherStatus: VoiceMatcherModelStatus = .notDownloaded
    var localVoiceMatcherReady: Bool {
        readyLocalEngine != nil && !voiceSamples.isEmpty && cachedVoiceprints?.sourceSamples == voiceSamples
    }
    @Published private(set) var terminalDeliveryPending = false
    @Published private(set) var resultPresentation: ResultPresentation = .expanded
    var popoverLayout: PopoverLayout {
        PopoverLayout(phase: voice.phase, mode: voice.mode, completion: settings.dictationCompletion,
                      hasPreview: !voice.previewText.isEmpty, presentation: resultPresentation,
                      choosingContinuation: choosingContinuation)
    }
    @Published var editingResult = false
    @Published var resultDraft = ""
    @Published var editError = ""
    var focusResultEditor: (() -> Void)?
    var showWindow: (() -> Void)?
    var showOverlay: (() -> Void)?
    var hideOverlay: (() -> Void)?
    var prepareForCapture: (() -> Void)?
    let historyPlayer = HistoryPlayer()
    private var target: TextAccess.Target?
    private var recordingArchive: RecordingArchive?
    private var historyFolder: RecordingFolder?
    private var deliveryTask: Task<Void, Never>?
    private var turnID = UUID()
    @Published private(set) var pendingContext = PendingContext()
    /// The choice that the next attempt of the failed turn sends, and so uses up.
    private var failedTurnChoice: PendingContext.ID?
    private var listeningObserver: AnyCancellable?
    var keys: [CredentialProvider: String] = [:]
    private var permissionTimer: Timer?
    private var notificationTokens: [NSObjectProtocol] = []
    private var voiceProfileStore: VoiceProfileStore?
    private let speechHTTPClient = SpeechHTTPClient()
    private let voiceReferenceCache = VoiceReferenceCache()
    private let voiceMatcherStore = VoiceMatcherModelStore()
    private var readyLocalEngine: WeSpeakerEngine?
    private var cachedVoiceprints: EnrolledVoiceprints?
    private var voiceMatcherTask: Task<Void, Never>?
    private var voiceEnrollment: VoiceEnrollment?
    private var voiceEnrollmentTask: Task<Void, Never>?
    private var voiceEnrollmentGeneration = UUID()

    var microphoneUnavailableInPreview: Bool {
        #if DEBUG
        return OverlayPreview.isEnabled
        #else
        return false
        #endif
    }

    init() {
        #if DEBUG
        usage = UsageStore(directory: OverlayPreview.isEnabled ? nil : UsageStore.directory)
        #else
        usage = UsageStore()
        #endif
        if let data = UserDefaults.standard.data(forKey: "settings"), let stored = try? JSONDecoder().decode(Settings.self, from: data) { settings = stored }
        else { settings = Settings() }
        listeningObserver = voice.$phase.sink { [weak self] phase in
            guard let self else { return }
            // The controller still holds the phase it is leaving.
            let previous = voice.phase
            if phase == .failed {
                if voice.liveDictationStatus != .off { delivery = liveDelivery }
                // A recording that did not start has nothing to save.
                if previous == .listening || previous == .processing { archiveCurrentTurn(result: nil, error: voice.error) }
            }
            switch (previous, phase) {
            case (_, .listening): signal("Listening", sound: "Tink")
            case (.listening, .processing): signal("Recording ended", sound: "Pop")
            case (_, .failed): signal("\(mode.title) couldn’t finish. \(voice.error ?? "")", sound: "Basso")
            case (.preparing, .idle), (.listening, .idle), (.processing, .idle): signal("Cancelled")
            default: break
            }
        }
        voice.didFinish = { [weak self] mode, output in self?.finishTurn(mode: mode, output: output) }
        #if DEBUG
        // Native UI previews use synthetic speech and never load keys, start an
        // event tap, write preferences, or request microphone access.
        if OverlayPreview.isEnabled { return }
        #endif
        let profileStore = VoiceProfileStore()
        voiceProfileStore = profileStore
        do {
            voiceSamples = try profileStore.load()
            if settings.onlyMyVoice, voiceSamples.isEmpty {
                voiceSampleError = "Only my voice is on, but no sample is saved. Record a new sample in Settings before recording."
            }
        } catch {
            // Keep the protected setting enabled and fail closed when the profile
            // is missing or damaged. A replacement can be recorded in Settings.
            voiceSampleError = error.localizedDescription
            voiceSamplesUnreadable = true
        }
        if settings.onlyMyVoice && !voiceSamples.isEmpty {
            prepareLocalVoiceMatcher()
        }
        for provider in [CredentialProvider.openAI, .deepSeek] {
            let key = Keychain.read(provider)
            if !key.isEmpty { keys[provider] = key; savedKeys.insert(provider) }
        }
        saveSettings()
        shortcuts.isRecording = { [weak voice] in voice?.phase == .listening || voice?.phase == .preparing }
        shortcuts.isBusy = { [weak self] in self?.voice.busy == true || self?.voiceEnrollmentBusy == true }
        shortcuts.onAction = { [weak self] action in
            guard let self else { return }
            switch action {
            case .start(let mode):
                guard !voice.busy else { return }; self.mode = mode; start()
            case .finish: voice.finish()
            case .cancel: dismissPopover()
            }
        }
        refreshPermissions()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshPermissions() }
        }
        let stop: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.stopForSleepOrLock() }
        }
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            notificationTokens.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main, using: stop))
        }
        // The session stays active when only the screen locks, so the lock needs its own notification.
        notificationTokens.append(DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main, using: stop))
    }

    /// Stops the microphone. A turn that already has all of its speech is kept, and so is a finished result.
    private func stopForSleepOrLock() {
        guard voice.busy else { cancelVoiceEnrollment(); return }
        if !voice.interrupt("The Mac locked or went to sleep before this finished. Choose Try again to finish it.") { cancel() }
    }

    /// Tells someone who is not looking at the popover what happened: a sound when that setting is on,
    /// and spoken text for VoiceOver.
    private func signal(_ text: String, sound: String? = nil) {
        if let sound, settings.cueSounds, let cue = NSSound(named: sound) { cue.stop(); cue.play() }
        guard NSWorkspace.shared.isVoiceOverEnabled else { return }
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    private func finishTurn(mode: VoiceMode, output: TextResult) {
        let shouldInsert = mode == .dictate && settings.autoInsert
        var copies = settings.copyWhenNotInserted
        resultPresentation = ResultPresentation(mode: mode, completion: settings.dictationCompletion)
        let isLive = voice.liveDictationStatus != .off
        delivery = isLive ? liveDelivery : shouldInsert ? "Ready to insert" : mode == .dictate ? "Ready to copy" : "Only shown here · Copy when you need it"
        showOverlay?()
        // Publish the corrected result first. Delivery takes the next main-actor
        // turn; archival only enqueues background work and cannot gate it.
        let id = turnID
        // Built before the last look at the clipboard, because a long result takes a while.
        let document = RichTextDocument(output.text)
        deliveryTask = Task { [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled, turnID == id, voice.phase == .ready else { return }
            var delivered = false
            if isLive {
                voice.completeLiveDictation()
                delivered = voice.liveDictationStatus == .finished
                delivery = liveDelivery
            } else if shouldInsert && voice.speechNote != nil {
                // Text that is known to lack words waits for the user.
                delivery = "Not inserted, because some words may be missing. Review the text before you use it."
            } else if shouldInsert {
                // Without a target, no field could be read when the recording started.
                let outcome = target.map { self.textAccess.insert(document, into: $0) }
                    ?? .notInserted(TextAccess.trusted ? .noWritableField : .accessibilityOff)
                let appName = target?.app.localizedName ?? "your app"
                delivered = true
                switch outcome {
                case .inserted: delivery = "Inserted into \(appName)"
                case .pasteRequested: delivery = "Paste sent to \(appName). Copy if it didn’t appear."
                case .terminalSent: delivery = "Sent to cmux as one line. Copy keeps line breaks and formatting."
                case .notInserted(let reason):
                    delivered = false; delivery = reason.explanation
                    // The clipboard is taken, so only a click may put this result there.
                    if reason == .pasteWaiting || reason == .clipboardChanged { copies = false }
                }
            }
            // A paste that was sent still needs the clipboard, so only a result that went nowhere is copied.
            if !delivered && copies && textAccess.pasteIsWaiting {
                let reason = "Not copied, because an earlier dictation is still being pasted. Choose Copy when you need it."
                delivery = shouldInsert ? "\(delivery) \(reason)" : reason
            } else if !delivered && copies {
                TextAccess.copy(document, to: textAccess.pasteboard)
                delivery = isLive ? liveDelivery(copied: true)
                    : shouldInsert ? "\(delivery) It was copied instead: press ⌘V to paste it." : "Copied. Press ⌘V to paste it."
            }
            let announced = mode == .dictate ? delivery : "\(mode == .ask ? "Answer" : "Translation") ready. \(delivery)"
            signal([announced, voice.speechNote].compactMap { $0 }.joined(separator: " "))
            // A result that was not delivered opens in full, with the note about missing speech.
            resultPresentation.completeDelivery(succeeded: delivered)
            showOverlay?()
        }
        archiveCurrentTurn(result: output)
    }

    func expandResult() {
        resultPresentation = .expanded
        showOverlay?()
    }

    #if DEBUG
    func prepareDictationPreview(target: TextAccess.Target?, completion: DictationCompletion) {
        cancel()
        self.target = target
        mode = .dictate
        settings.dictationCompletion = completion
        settings.liveDictation = false
        voice.didFinish = { [weak self] mode, output in self?.finishTurn(mode: mode, output: output) }
    }
    #endif

    func saveSettings() {
        #if DEBUG
        if OverlayPreview.isEnabled { return }
        #endif
        if let data = try? JSONEncoder().encode(settings) { UserDefaults.standard.set(data, forKey: "settings") }
        if settings.onlyMyVoice && !voiceSamples.isEmpty && (readyLocalEngine == nil || cachedVoiceprints?.sourceSamples != voiceSamples) {
            prepareLocalVoiceMatcher()
        }
    }
    func saveKey(_ value: String, for provider: CredentialProvider) throws {
        try Keychain.save(value, for: provider)
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        keys[provider] = key
        if key.isEmpty { savedKeys.remove(provider) } else { savedKeys.insert(provider) }
    }
    func refreshPermissions() {
        accessibilityReady = TextAccess.trusted
        if accessibilityReady { shortcuts.start() }
        else { shortcuts.stop() }
        shortcutReady = shortcuts.connected
        systemFnActionSuppressed = shortcuts.suppressesSystemAction
    }

    func shutDown() {
        // The wait for the paste ends with this process, and the user's clipboard would be lost with it.
        textAccess.restoreClipboard()
        #if DEBUG
        if OverlayPreview.isEnabled { cancel(); return }
        #endif
        voiceMatcherTask?.cancel()
        voiceMatcherTask = nil
        permissionTimer?.invalidate()
        permissionTimer = nil
        shortcuts.stop()
        cancel()
    }
    func requestPermissions() {
        TextAccess.requestPermission()
        if !CGPreflightListenEventAccess() { CGRequestListenEventAccess() }
        refreshPermissions()
    }
    func toggle() {
        if voiceEnrollmentBusy {
            delivery = "Cancel voice sample recording before starting a dictation."
            return
        }
        if voice.phase == .listening || voice.phase == .preparing { voice.finish() }
        else if !voice.busy { start() }
    }
    func start() {
        guard !voice.busy else { return }
        guard !voiceEnrollmentBusy else {
            delivery = "Cancel voice sample recording before starting a dictation."
            return
        }
        guard !microphoneUnavailableInPreview else { return }
        historyPlayer.stop()
        resultPresentation = .expanded
        editingResult = false; editError = ""
        deliveryTask?.cancel()
        saveSettings(); delivery = ""
        let target = textAccess.capture()
        let sendsToTerminal = mode == .dictate && settings.autoInsert && target?.isCmuxTerminal == true
        let selection = mode == .dictate ? "" : pendingContext.resolve(externalSelection: target?.selection ?? "")
        let selectionApp = pendingContext.usesClipboard ? "Clipboard" : target?.app.localizedName ?? ""
        let archive = settings.saveHistory ? RecordingArchive() : nil
        let speech: any SpeechSession
        do { speech = try speechSession(mode: mode, archive: archive) }
        catch {
            voice.reject(error.localizedDescription)
            showOverlay?(); return
        }
        prepareForCapture?()
        let liveTarget = mode == .dictate && settings.autoInsert && settings.liveDictation
            ? target.flatMap { textAccess.liveTarget(for: $0) } : nil
        var captureSettings = settings
        if sendsToTerminal { captureSettings.liveDictation = false }
        voice.start(mode: mode, selection: selection, preContext: pendingContext.preContext, settings: captureSettings,
                    session: speech, liveTarget: liveTarget, onListening: { [weak self] in
            guard let self else { return }
            // Until now, everything here belonged to the last turn, which Try again may still need.
            turnID = UUID(); historyStatus = ""
            recordingArchive = archive
            historyFolder = archive?.folder
            self.target = target; terminalDeliveryPending = sendsToTerminal
            selectedText = selection; self.selectionApp = selectionApp
            if mode != .dictate || !voice.preContext.isEmpty { pendingContext.recordingBegan() }
            failedTurnChoice = nil
        }, process: textStep())
        showOverlay?()
    }

    /// False when another mode could not start and the last failed turn came back.
    private var failedTurnIsCurrentMode: Bool { voice.canRetry && voice.mode == mode }
    /// Names the mode when it is not the one that the panel is about.
    var tryAgainTitle: String { failedTurnIsCurrentMode ? "Try again" : "Try \(voice.mode.title) again" }

    /// Runs only from a click, because the provider bills the repeated request.
    func retry() {
        guard voice.canRetry, !voiceEnrollmentBusy else { return }
        deliveryTask?.cancel(); delivery = ""; historyStatus = ""
        voice.retry(settings: settings, session: { try speechSession(mode: voice.mode, recording: $0) }, process: textStep())
        if voice.busy {
            mode = voice.mode
            // The turn sends the choice that was made for it. A later choice, or one for another mode, still waits.
            if failedTurnChoice == pendingContext.id { pendingContext.recordingBegan() }
            failedTurnChoice = nil
        }
        showOverlay?()
    }

    /// The speech step of one attempt. The key, settings and voice samples are read here and used once, so
    /// nothing that was changed or deleted since an earlier attempt is sent.
    private func speechSession(mode: VoiceMode, recording: PCMRecording = PCMRecording(),
                               archive: RecordingArchive? = nil) throws -> any SpeechSession {
        guard let key = keys[.openAI], !key.isEmpty else {
            throw SpeakWayError.message("Add your OpenAI API key in Settings to start recording.")
        }
        var reference: CachedVoiceReference?
        if settings.onlyMyVoice {
            reference = try voiceReferenceCache.reference(for: voiceSamples, locale: settings.locale)
            guard reference != nil else {
                throw SpeakWayError.message(voiceSampleError.isEmpty
                    ? "Record a voice sample in Settings before using Only my voice."
                    : voiceSampleError)
            }
        }
        let uploader = SpeechUploader(key: key, settings: settings, mode: mode, usage: usage,
                                      client: speechHTTPClient, reference: reference)
        let stream = OpenAIRealtimeStream(key: key, settings: settings,
                                          usage: SpeechUsageMeter(store: usage, mode: mode, model: settings.transcriptionModel))
        let onLiveTextStopped: () -> Void = { [weak voice] in voice?.liveTextDidStop() }
        guard let reference else {
            return LiveSpeech(recording: recording, stream: stream, uploader: uploader, archive: archive, onLiveTextStopped: onLiveTextStopped)
        }
        return PersonalSpeech(profile: reference.profile, adaptive: settings.adaptiveVoiceMatching, recording: recording,
                              stream: stream, uploader: uploader, localEngine: readyLocalEngine,
                              voiceprints: cachedVoiceprints?.sourceSamples == voiceSamples ? cachedVoiceprints : nil,
                              archive: archive, onLiveTextStopped: onLiveTextStopped)
    }

    /// The text step of one attempt, with the keys and settings of now.
    private func textStep() -> VoiceController.TextStep {
        let settings = settings, key = keys[.openAI] ?? "", fallbackKey = keys[.deepSeek] ?? "", usage = usage
        return { request, update in
            try await TextProcessor.run(request, settings: settings, key: key, fallbackKey: fallbackKey, usage: usage,
                                        onPreview: { update(.preview($0)) }, onFallback: { update(.fallback(provider: $0)) })
        }
    }

    func recordVoiceSample(kind: VoiceSampleKind) {
        guard !voice.busy, !voiceEnrollmentBusy, !microphoneUnavailableInPreview,
              let profileStore = voiceProfileStore else { return }
        historyPlayer.stop()
        let id = UUID()
        let sampleKind = kind
        voiceEnrollmentGeneration = id
        let enrollment = VoiceEnrollment()
        voiceEnrollment = enrollment
        voiceEnrollmentBusy = true
        voiceEnrollmentListening = false
        voiceEnrollmentLevel = 0
        voiceEnrollmentKind = sampleKind
        voiceSampleError = ""
        voiceEnrollmentTask = Task { [weak self] in
            do {
                let profile = try await enrollment.record(onLevel: { [weak self] level in
                    Task { @MainActor [weak self] in
                        guard let self, voiceEnrollmentGeneration == id, voiceEnrollmentBusy else { return }
                        voiceEnrollmentListening = true
                        voiceEnrollmentLevel = level
                    }
                })
                guard let self, voiceEnrollmentGeneration == id, voiceEnrollmentBusy else { return }
                var updatedSamples = voiceSamples
                updatedSamples[sampleKind] = profile
                try profileStore.save(updatedSamples)
                voiceSamples = updatedSamples
                voiceReferenceCache.invalidate()
                cachedVoiceprints = nil
                voiceSamplesUnreadable = false
                settings.onlyMyVoice = true
                voiceSampleError = ""
                saveSettings()
                prepareLocalVoiceMatcher()
                completeVoiceEnrollment(id: id)
            } catch {
                guard let self, voiceEnrollmentGeneration == id else { return }
                if !(error is CancellationError) { voiceSampleError = error.localizedDescription }
                completeVoiceEnrollment(id: id)
            }
        }
    }

    func cancelVoiceEnrollment() {
        guard voiceEnrollmentBusy || voiceEnrollment != nil else { return }
        voiceEnrollmentGeneration = UUID()
        voiceEnrollmentTask?.cancel()
        voiceEnrollment?.cancel()
        voiceEnrollmentTask = nil
        voiceEnrollment = nil
        voiceEnrollmentBusy = false
        voiceEnrollmentListening = false
        voiceEnrollmentLevel = 0
        voiceEnrollmentKind = nil
    }

    func deleteVoiceSample(kind: VoiceSampleKind) {
        guard !voice.busy, !voiceEnrollmentBusy, let profileStore = voiceProfileStore else { return }
        do {
            var updatedSamples = voiceSamples
            updatedSamples[kind] = nil
            try profileStore.save(updatedSamples)
            voiceSamples = updatedSamples
            voiceReferenceCache.invalidate()
            cachedVoiceprints = nil
            voiceSamplesUnreadable = false
            voiceSampleError = ""
            if updatedSamples.isEmpty { settings.onlyMyVoice = false }
            saveSettings()
            if !updatedSamples.isEmpty && settings.onlyMyVoice { prepareLocalVoiceMatcher() }
        } catch {
            voiceSampleError = error.localizedDescription
        }
    }

    func deleteUnusableVoiceSamples() {
        guard !voice.busy, !voiceEnrollmentBusy, !microphoneUnavailableInPreview,
              let profileStore = voiceProfileStore, voiceSamplesUnreadable else { return }
        do {
            try profileStore.delete()
            voiceSamples = VoiceSamples()
            voiceReferenceCache.invalidate()
            cachedVoiceprints = nil
            voiceSamplesUnreadable = false
            voiceSampleError = ""
            settings.onlyMyVoice = false
            saveSettings()
        } catch {
            voiceSampleError = error.localizedDescription
        }
    }

    func prepareLocalVoiceMatcher() {
        #if DEBUG
        if OverlayPreview.isEnabled { return }
        #endif
        let samplesSnapshot = voiceSamples
        if readyLocalEngine != nil && (samplesSnapshot.isEmpty || cachedVoiceprints?.sourceSamples == samplesSnapshot) {
            voiceMatcherStatus = .ready
            return
        }
        voiceMatcherTask?.cancel()
        let store = voiceMatcherStore
        let existingEngine = readyLocalEngine
        let locale = settings.locale
        let refCache = voiceReferenceCache
        voiceMatcherTask = Task { [weak self] in
            do {
                let engine: WeSpeakerEngine
                if let existingEngine {
                    engine = existingEngine
                } else {
                    engine = try await store.prepare { [weak self] status in
                        Task { @MainActor [weak self] in
                            self?.voiceMatcherStatus = status
                        }
                    }
                }
                guard !Task.isCancelled else { return }
                let prints: EnrolledVoiceprints? = samplesSnapshot.isEmpty
                    ? nil
                    : try await EnrolledVoiceprints(samples: samplesSnapshot, engine: engine)
                if !samplesSnapshot.isEmpty {
                    // Warm the compressed fallback reference cache off the main thread too.
                    _ = try? await Task.detached(priority: .utility) {
                        try refCache.reference(for: samplesSnapshot, locale: locale)
                    }.value
                }
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.readyLocalEngine = engine
                    if self.voiceSamples == samplesSnapshot {
                        self.cachedVoiceprints = prints
                    }
                    self.voiceMatcherStatus = .ready
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    self?.voiceMatcherStatus = .failed(error.localizedDescription)
                }
            }
        }
    }

    private func completeVoiceEnrollment(id: UUID) {
        guard voiceEnrollmentGeneration == id else { return }
        voiceEnrollmentTask = nil
        voiceEnrollment = nil
        voiceEnrollmentBusy = false
        voiceEnrollmentListening = false
        voiceEnrollmentLevel = 0
        voiceEnrollmentKind = nil
    }
    func useClipboard(_ text: String = NSPasteboard.general.string(forType: .string) ?? "") {
        guard !voice.busy else { return }
        guard !textAccess.pasteIsWaiting else { delivery = "An earlier dictation is still being pasted. Choose Use clipboard again in a few seconds."; return }
        guard !text.isEmpty else { delivery = "The clipboard has no text."; return }
        guard text.count <= 24_000 else { delivery = "Copy a shorter passage (up to 24,000 characters)."; return }
        pendingContext.useClipboard(text); selectedText = text; selectionApp = "Clipboard"
        if failedTurnIsCurrentMode { giveToFailedTurn(text) }
        delivery = failedTurnIsCurrentMode && mode != .dictate
            ? "Clipboard text will be included when you try again or record again."
            : "Clipboard text will be included in your next question or translation."
    }
    var contextExcluded: Bool { pendingContext.excludesSelection }
    var choosingContinuation: Bool { !pendingContext.preContext.isEmpty && !voice.busy && voice.phase != .failed }
    func continueFromTranscription(useRaw: Bool = false) {
        guard voice.phase == .ready, voice.mode == .dictate, let result = voice.result else { return }
        do {
            try pendingContext.useTranscription(useRaw ? voice.transcript : result.text)
            selectedText = ""; selectionApp = ""; delivery = ""
            expandResult()
        } catch { delivery = error.localizedDescription }
    }
    func useSelection() {
        guard !voice.busy else { return }
        pendingContext = PendingContext()
        let selection = textAccess.capture()
        selectedText = selection?.selection ?? ""; selectionApp = selection?.app.localizedName ?? ""
        if failedTurnIsCurrentMode { giveToFailedTurn(selectedText) }
        delivery = selectedText.isEmpty ? "No selection is available. Select text in another app or use the clipboard." : ""
    }
    /// Try again sends what the panel shows. A dictation sends no selection, and an attempt in another mode is not
    /// what the choice was made for, so in both cases the choice also waits for the next question.
    private func giveToFailedTurn(_ selection: String) {
        voice.replaceContext(selection: selection)
        failedTurnChoice = failedTurnIsCurrentMode && mode != .dictate ? pendingContext.id : nil
    }
    func clearContext() {
        guard !voice.busy else { return }
        let hadTranscription = !pendingContext.preContext.isEmpty
        pendingContext.clear(); selectedText = ""; selectionApp = ""; delivery = ""
        // The panel offers Clear for the context of the failed turn, whichever mode that has.
        giveToFailedTurn("")
        if hadTranscription { showOverlay?() }
    }
    func openSettings() {
        guard !voice.busy else { return }
        showingUsage = false; showingHistory = false; showingSettings = true; showWindow?()
    }
    func openHistory() {
        guard !voice.busy else { return }
        showingUsage = false; showingSettings = false; showingHistory = true; showWindow?()
    }
    func openUsage() {
        guard !voice.busy else { return }
        showingHistory = false; showingSettings = false; showingUsage = true; showWindow?()
    }
    func dismissPopover() {
        if voiceEnrollmentBusy { cancelVoiceEnrollment(); return }
        if editingResult { cancelResultEditing(); return }
        if voice.busy { cancel() } else { resultPresentation = .dismissed; hideOverlay?() }
    }
    func cancel() {
        cancelVoiceEnrollment()
        resultPresentation = .expanded
        editingResult = false; editError = ""
        deliveryTask?.cancel(); delivery = ""
        voice.cancel()
        // The recording that was cancelled had not started, so the last one is still here.
        if voice.canRetry { showOverlay?(); return }
        turnID = UUID(); historyFolder = nil
        pendingContext = PendingContext(); selectedText = ""; selectionApp = ""
        recordingArchive?.discard(); recordingArchive = nil
        target = nil; historyStatus = ""; hideOverlay?()
        terminalDeliveryPending = false
    }
    func copyResult() {
        guard let result = voice.result else { return }
        TextAccess.copy(RichTextDocument(result.text), to: textAccess.pasteboard); delivery = "Copied"
    }

    func beginResultEditing() {
        guard voice.phase == .ready, voice.mode == .dictate, let result = voice.result else { return }
        deliveryTask?.cancel()
        resultDraft = result.text; editError = ""; editingResult = true
        resultPresentation = .expanded
        focusResultEditor?()
    }

    func cancelResultEditing() { editingResult = false; resultDraft = ""; editError = "" }

    func saveResultEdit() {
        guard editingResult, voice.editResult(resultDraft) else {
            editError = "Enter between 1 and 24,000 characters."; return
        }
        let text = resultDraft
        editingResult = false; editError = ""
        delivery = "Edited. Copy to use your changes in the original app."
        guard let folder = historyFolder else { return }
        let turn = turnID
        historyStatus = "Saving your edit…"
        Task { [weak self] in
            do {
                _ = try await RecordingHistory.saveEdit(in: folder, text: text)
                guard let self else { return }
                historyRevision += 1
                if turnID == turn { historyStatus = "Edit saved on this Mac" }
            } catch {
                guard let self, turnID == turn else { return }
                historyStatus = "Your edit is ready to copy, but history couldn’t be updated."
            }
        }
    }

    private var liveDelivery: String { liveDelivery(copied: false) }
    private func liveDelivery(copied: Bool) -> String {
        let result = copied ? "The corrected text was copied: press ⌘V to paste it." : "The result is available to copy."
        switch voice.liveDictationStatus {
        case .typing: return "Applying corrections to your live text…"
        case .finished: return "Updated dictation in \(target?.app.localizedName ?? "your app"). Copy for rich formatting."
        case .paused: return "Live typing stopped. Review your text in the original app. \(result)"
        case .unavailable: return "Live typing needs a supported text field with no selection. \(result)"
        case .off: return ""
        }
    }

    private func archiveCurrentTurn(result: TextResult?, error: String? = nil) {
        guard let archive = recordingArchive else {
            // The first failure already saved this turn, so another attempt updates that entry.
            if settings.saveHistory, let historyFolder { archiveRetry(in: historyFolder, result: result, error: error) }
            return
        }
        recordingArchive = nil
        let id = turnID
        historyStatus = "Saving history on this Mac…"
        archive.save(mode: mode, rawTranscript: voice.transcript, result: result, error: error) { [weak self] outcome in
            Task { @MainActor in
                guard let self else { return }
                // A previous turn can finish saving while another turn is active.
                // Refresh open history without replacing the current turn's status.
                if case .success(let entry) = outcome, entry != nil { self.historyRevision += 1 }
                guard self.turnID == id else { return }
                switch outcome {
                case .success(let entry):
                    self.historyStatus = entry == nil ? "" : entry?.audioError ?? "Saved on this Mac"
                case .failure:
                    self.historyStatus = "History couldn’t be saved. Your result is still available to copy."
                }
            }
        }
    }

    private func archiveRetry(in folder: RecordingFolder, result: TextResult?, error: String?) {
        let id = turnID
        let transcript = voice.transcript
        historyStatus = "Saving history on this Mac…"
        Task { [weak self] in
            let saved = (try? await RecordingHistory.saveRetry(in: folder, rawTranscript: transcript, result: result, error: error)) != nil
            guard let self else { return }
            if saved { historyRevision += 1 }
            if turnID == id { historyStatus = saved ? "Saved on this Mac" : "History couldn’t be saved. Your result is still available to copy." }
        }
    }
}
