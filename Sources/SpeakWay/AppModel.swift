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
    private var target: TextAccess.Target?
    private var recordingArchive: RecordingArchive?
    private var historyEntryID: UUID?
    private var deliveryTask: Task<Void, Never>?
    private var turnID = UUID()
    @Published private(set) var pendingContext = PendingContext()
    private var listeningObserver: AnyCancellable?
    private var keys: [CredentialProvider: String] = [:]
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
            if phase == .listening, voice.mode != .dictate || !voice.preContext.isEmpty {
                pendingContext.recordingBegan()
            }
            if phase == .failed {
                if voice.liveDictationStatus != .off { delivery = liveDelivery }
                archiveCurrentTurn(result: nil, error: voice.error)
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
        shortcuts.isRecording = { [weak voice] in voice?.phase == .listening }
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
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            notificationTokens.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancel() }
            })
        }
    }

    private func finishTurn(mode: VoiceMode, output: TextResult) {
        let shouldInsert = mode == .dictate && settings.autoInsert
        resultPresentation = ResultPresentation(mode: mode, completion: settings.dictationCompletion)
        let isLive = voice.liveDictationStatus != .off
        delivery = isLive ? liveDelivery : shouldInsert ? "Ready to insert" : mode == .dictate ? "Ready to copy" : "Only shown here · Copy when you need it"
        showOverlay?()
        // Publish the corrected result first. Delivery takes the next main-actor
        // turn; archival only enqueues background work and cannot gate it.
        let id = turnID
        deliveryTask = Task { [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled, turnID == id, voice.phase == .ready else { return }
            var delivered = false
            if isLive {
                voice.completeLiveDictation()
                delivered = voice.liveDictationStatus == .finished
                delivery = liveDelivery
            } else if shouldInsert {
                let outcome = target.map { self.textAccess.insert(RichTextDocument(output.text), into: $0) } ?? .unavailable
                delivered = outcome != .unavailable
                let appName = target?.app.localizedName ?? "your app"
                switch outcome {
                case .inserted: delivery = "Inserted into \(appName)"
                case .pasteRequested: delivery = "Paste sent to \(appName). Copy if it didn’t appear."
                case .terminalSent: delivery = "Sent to cmux as one line. Copy keeps line breaks and formatting."
                case .unavailable: delivery = "Not inserted. The original text field is unavailable or changed."
                }
            }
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
        if voice.phase == .listening { voice.finish() }
        else if !voice.busy { start() }
    }
    func start() {
        guard !voice.busy else { return }
        guard !voiceEnrollmentBusy else {
            delivery = "Cancel voice sample recording before starting a dictation."
            return
        }
        guard !microphoneUnavailableInPreview else { return }
        let snapshot = settings
        let personalReference: CachedVoiceReference?
        if snapshot.onlyMyVoice {
            do {
                guard let reference = try voiceReferenceCache.reference(for: voiceSamples, locale: snapshot.locale) else {
                    voice.reject(voiceSampleError.isEmpty
                        ? "Record a voice sample in Settings before using Only my voice."
                        : voiceSampleError)
                    showOverlay?(); return
                }
                personalReference = reference
            } catch {
                voice.reject(error.localizedDescription)
                showOverlay?(); return
            }
        } else {
            personalReference = nil
        }
        resultPresentation = .expanded
        editingResult = false; editError = ""; historyEntryID = nil
        deliveryTask?.cancel(); turnID = UUID()
        recordingArchive?.discard(); recordingArchive = nil
        saveSettings(); delivery = ""; historyStatus = ""
        target = textAccess.capture()
        terminalDeliveryPending = mode == .dictate && settings.autoInsert && target?.isCmuxTerminal == true
        selectedText = mode == .dictate ? "" : pendingContext.resolve(externalSelection: target?.selection ?? "")
        selectionApp = pendingContext.usesClipboard ? "Clipboard" : target?.app.localizedName ?? ""
        guard savedKeys.contains(.openAI) else {
            voice.reject("Add your OpenAI API key in Settings to start recording.")
            showOverlay?(); return
        }
        let key = keys[.openAI] ?? ""
        let fallbackKey = keys[.deepSeek] ?? ""
        if snapshot.onlyMyVoice && key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            voice.reject("Add your OpenAI API key in Settings to use Only my voice.")
            showOverlay?(); return
        }
        prepareForCapture?()
        recordingArchive = snapshot.saveHistory ? RecordingArchive() : nil
        historyEntryID = recordingArchive?.id
        let speech: any SpeechSession
        if snapshot.onlyMyVoice {
            guard let cachedRef = personalReference else {
                voice.reject("Record a voice sample in Settings before using Only my voice.")
                showOverlay?(); return
            }
            let activeVoiceprints = cachedVoiceprints?.sourceSamples == voiceSamples ? cachedVoiceprints : nil
            speech = PersonalSpeech(key: key, settings: snapshot, profile: cachedRef.profile,
                                    cachedReference: cachedRef, httpClient: speechHTTPClient,
                                    localEngine: readyLocalEngine, voiceprints: activeVoiceprints,
                                    archive: recordingArchive, mode: mode, usageStore: usage)
        } else {
            speech = LiveSpeech(key: key, settings: snapshot, archive: recordingArchive,
                                usage: SpeechUsageMeter(store: usage, mode: mode, model: snapshot.transcriptionModel))
        }
        let liveTarget = mode == .dictate && snapshot.autoInsert && snapshot.liveDictation
            ? target.flatMap { textAccess.liveTarget(for: $0) } : nil
        var captureSettings = snapshot
        if terminalDeliveryPending { captureSettings.liveDictation = false }
        let usage = usage
        voice.start(mode: mode, selection: selectedText, preContext: pendingContext.preContext, settings: captureSettings, session: speech, liveTarget: liveTarget) { request, update in
            try await TextProcessor.run(request, settings: snapshot, key: key, fallbackKey: fallbackKey, usage: usage,
                                        onPreview: { update(.preview($0)) }, onFallback: { update(.fallback(provider: $0)) })
        }
        showOverlay?()
    }

    func recordVoiceSample(kind: VoiceSampleKind) {
        guard !voice.busy, !voiceEnrollmentBusy, !microphoneUnavailableInPreview,
              let profileStore = voiceProfileStore else { return }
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
    func useClipboard() {
        guard !voice.busy else { return }
        let text = NSPasteboard.general.string(forType: .string) ?? ""
        guard !text.isEmpty else { delivery = "The clipboard has no text."; return }
        guard text.count <= 24_000 else { delivery = "Copy a shorter passage (up to 24,000 characters)."; return }
        pendingContext.useClipboard(text); selectedText = text; selectionApp = "Clipboard"
        delivery = "Clipboard text will be included in your next question or translation."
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
        delivery = selectedText.isEmpty ? "No selection is available. Select text in another app or use the clipboard." : ""
    }
    func clearContext() {
        guard !voice.busy else { return }
        let hadTranscription = !pendingContext.preContext.isEmpty
        pendingContext.clear(); selectedText = ""; selectionApp = ""; delivery = ""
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
        editingResult = false; editError = ""; historyEntryID = nil
        deliveryTask?.cancel(); turnID = UUID()
        voice.cancel(); pendingContext = PendingContext(); selectedText = ""; selectionApp = ""
        recordingArchive?.discard(); recordingArchive = nil
        target = nil; delivery = ""; historyStatus = ""; hideOverlay?()
        terminalDeliveryPending = false
    }
    func copyResult() {
        guard let result = voice.result else { return }
        TextAccess.copy(RichTextDocument(result.text)); delivery = "Copied"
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
        guard let entryID = historyEntryID else { return }
        let turn = turnID
        historyStatus = "Saving your edit…"
        Task { [weak self] in
            do {
                _ = try await RecordingHistory.saveEdit(id: entryID, text: text)
                guard let self else { return }
                historyRevision += 1
                if turnID == turn { historyStatus = "Edit saved on this Mac" }
            } catch {
                guard let self, turnID == turn else { return }
                historyStatus = "Your edit is ready to copy, but history couldn’t be updated."
            }
        }
    }

    private var liveDelivery: String {
        switch voice.liveDictationStatus {
        case .typing: return "Applying corrections to your live text…"
        case .finished: return "Updated dictation in \(target?.app.localizedName ?? "your app"). Copy for rich formatting."
        case .paused: return "Live typing stopped. Review your text in the original app; the result is available to copy."
        case .unavailable: return "Live typing needs a supported text field with no selection. Your result is available to copy."
        case .off: return ""
        }
    }

    private func archiveCurrentTurn(result: TextResult?, error: String? = nil) {
        guard let archive = recordingArchive else { return }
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
}
