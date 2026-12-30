import Foundation
import Testing
@testable import SpeakWayCore

@MainActor final class ControlledSpeech: SpeechSession {
    let recording: PCMRecording
    init(recording: PCMRecording = PCMRecording()) { self.recording = recording }
    var starts = 0
    var finishes = 0
    var cancellations = 0
    var text = "Um, Tuesday, actually Wednesday."
    var onText: ((String) -> Void)?
    var startGate: CheckedContinuation<Void, Never>?
    var delayStart = false
    var startError: Error?
    var finishError: Error?
    var hearsSpeech = false
    var stopGate: CheckedContinuation<Void, Never>?
    var delayStop = false
    /// Whether all audio up to the finish press arrives.
    var capturesEverything = true
    /// Text that still arrives after the microphone is off.
    var lateText: String?
    var stoppedAt: TimeInterval?
    var note: String?
    var onFailure: ((Error) -> Void)?
    func start(onText: @escaping (String) -> Void, onLevel: @escaping (Float) -> Void, onFailure: @escaping (Error) -> Void) async throws {
        starts += 1; self.onText = onText; self.onFailure = onFailure
        if delayStart { await withCheckedContinuation { startGate = $0 } }
        if let startError { throw startError }
        if hearsSpeech { tone(200).withUnsafeBytes { _ = recording.append($0) } }
        onText(text)
    }
    func stopMicrophone(at end: TimeInterval) async -> Bool {
        stoppedAt = end
        if delayStop { await withCheckedContinuation { stopGate = $0 } }
        return capturesEverything
    }
    func finish(onStatus: @MainActor (String) -> Void) async throws -> String {
        finishes += 1
        if let lateText { onText?(lateText); try await Task.sleep(for: .milliseconds(300)) }
        if let finishError { throw finishError }
        return text
    }
    func cancel() { cancellations += 1 }
}

@MainActor func eventually(_ condition: () -> Bool) async throws {
    // The whole suite shares the main actor, which can be busy for seconds at the start.
    let deadline = ContinuousClock.now.advanced(by: .seconds(15))
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
    #expect(condition())
}

@Test @MainActor func oneCaptureProducesOneRequestAndOneDelivery() async throws {
    let controller = VoiceController(); let speech = ControlledSpeech()
    var requests: [TextRequest] = []; var deliveries = 0
    controller.didFinish = { _, _ in deliveries += 1 }
    controller.start(mode: .dictate, selection: "do not send this", settings: Settings(), session: speech) { request, _ in
        requests.append(request); return TextResult(text: "Wednesday.")
    }
    controller.start(mode: .ask, selection: "", settings: Settings(), session: speech) { _, _ in TextResult(text: "Incorrect") }
    try await eventually { controller.phase == .listening }
    controller.finish(); controller.finish()
    try await eventually { controller.phase == .ready }
    #expect(speech.starts == 1 && speech.finishes == 1)
    #expect(requests.count == 1 && requests[0].selection.isEmpty)
    #expect(controller.result?.text == "Wednesday.")
    #expect(deliveries == 1)
}

@Test @MainActor func aRecordingThatReachesItsLimitIsSentAndNotDropped() async throws {
    let controller = VoiceController(); let speech = ControlledSpeech()
    controller.recordingLimit = .milliseconds(40)
    let before = Date()
    controller.start(mode: .dictate, selection: "", settings: Settings(), session: speech) { request, _ in
        TextResult(text: request.transcript)
    }
    try await eventually { controller.phase == .listening }
    let since = try #require(controller.listeningSince)
    #expect(since >= before && since <= Date())
    try await eventually { controller.phase == .ready }
    #expect(speech.finishes == 1 && speech.cancellations == 0)
    #expect(controller.result?.text == speech.text)
}

@Test @MainActor func cancellationRejectsAnOldModelResponseAndLateSpeechEvents() async throws {
    let controller = VoiceController(); let oldSpeech = ControlledSpeech()
    var response: CheckedContinuation<TextResult, Never>?
    var deliveries = 0
    controller.didFinish = { _, _ in deliveries += 1 }
    controller.start(mode: .ask, selection: "", preContext: "Old transcription", settings: Settings(), session: oldSpeech) { _, _ in
        await withCheckedContinuation { response = $0 }
    }
    try await eventually { controller.phase == .listening }
    controller.finish(); try await eventually { response != nil }
    controller.cancel()
    let newSpeech = ControlledSpeech(); newSpeech.text = "New session"
    controller.start(mode: .dictate, selection: "", settings: Settings(), session: newSpeech) { request, _ in
        #expect(request.preContext.isEmpty)
        return TextResult(text: "New answer")
    }
    try await eventually { controller.phase == .listening }
    oldSpeech.onText?("Stale words")
    response?.resume(returning: TextResult(text: "Stale answer"))
    await Task.yield()
    #expect(controller.transcript == "New session")
    #expect(controller.result == nil && deliveries == 0)
    controller.finish(); try await eventually { controller.phase == .ready }
    #expect(controller.result?.text == "New answer" && deliveries == 1)
}

@Test @MainActor func cancellingPreparationCannotLaterTurnTheMicrophoneOn() async throws {
    let controller = VoiceController(); let speech = ControlledSpeech(); speech.delayStart = true
    controller.start(mode: .dictate, selection: "", settings: Settings(), session: speech) { _, _ in TextResult(text: "Unused") }
    try await eventually { speech.startGate != nil }
    controller.cancel(); speech.startGate?.resume()
    try await eventually { speech.cancellations >= 2 }
    #expect(controller.phase == .idle && controller.transcript.isEmpty)
}

@Test @MainActor func aFinishPressDuringPreparationEndsTheTurnWithoutASecondPress() async throws {
    let controller = VoiceController(); let speech = ControlledSpeech(); speech.delayStart = true
    controller.start(mode: .dictate, selection: "", settings: Settings(), session: speech) { _, _ in TextResult(text: "Wednesday.") }
    try await eventually { speech.startGate != nil }
    controller.finish(); speech.startGate?.resume()
    try await eventually { controller.phase == .ready }
    #expect(speech.finishes == 1)

    // The request belongs to one turn only.
    let next = ControlledSpeech()
    controller.start(mode: .dictate, selection: "", settings: Settings(), session: next) { _, _ in TextResult(text: "Unused") }
    try await eventually { controller.phase == .listening }
    try await Task.sleep(for: .milliseconds(20))
    #expect(controller.phase == .listening && next.finishes == 0)
}

@Test @MainActor func tryAgainStartsFromTheRecordingWithTheSettingsOfThatMomentAndDeliversOnce() async throws {
    let controller = VoiceController(); let speech = ControlledSpeech(); speech.hearsSpeech = true
    speech.note = "Some speech was left out."
    var requests: [TextRequest] = []; var deliveries = 0
    controller.didFinish = { _, _ in deliveries += 1 }
    var settings = Settings()
    settings.webSearch = true; settings.namesAndTerms = "Hanbit"; settings.targetLanguage = "Korean"
    controller.start(mode: .translate, selection: "Selected text", preContext: "Earlier words", settings: settings, session: speech) { request, _ in
        requests.append(request); throw SpeakWayError.providerUnavailable("HTTP 503")
    }
    try await eventually { controller.phase == .listening }
    controller.finish(); try await eventually { controller.phase == .failed }
    #expect(controller.canRetry && controller.transcript == speech.text)
    #expect(controller.error == "HTTP 503 Some speech was left out.")
    try await Task.sleep(for: .milliseconds(20))
    #expect(requests.count == 1) // Nothing is sent again until the user asks.
    // The second attempt may do only what the settings and keys of that moment allow. Only my voice may be on
    // by now, so the words of the first transcript need not be the user's.
    settings.webSearch = false; settings.namesAndTerms = ""; settings.targetLanguage = "Spanish"
    var sessions: [ControlledSpeech] = []
    for _ in 0..<2 {
        controller.retry(settings: settings, session: {
            let next = ControlledSpeech(recording: $0); next.text = "Only my words."; next.note = speech.note
            sessions.append(next); return next
        }) { request, _ in
            requests.append(request); return TextResult(text: "Translated", note: "DeepSeek wrote this.")
        }
    }
    try await eventually { controller.phase == .ready }
    #expect(sessions.count == 1 && sessions[0].recording === speech.recording && sessions[0].starts == 0 && sessions[0].finishes == 1)
    #expect(speech.finishes == 1 && deliveries == 1)
    try #require(requests.count == 2)
    #expect(requests[1].transcript == "Only my words." && controller.transcript == "Only my words.")
    #expect(requests[1].selection == "Selected text" && requests[1].preContext == "Earlier words")
    #expect(requests[0].webSearch && !requests[1].webSearch && requests[1].keywords.isEmpty && requests[1].targetLanguage == "Spanish")
    #expect(controller.result?.text == "Translated" && controller.error == nil && !controller.canRetry)
    #expect(controller.result?.note == "Some speech was left out. DeepSeek wrote this.")
}

@Test @MainActor func aFailedAttemptEndsCompletelyAndItsRecordingGoesToANewOne() async throws {
    for failsWhileListening in [true, false] {
        let controller = VoiceController(); let first = ControlledSpeech()
        first.hearsSpeech = true
        if !failsWhileListening { first.finishError = SpeakWayError.message("The connection was lost.") }
        controller.start(mode: .dictate, selection: "", settings: Settings(), session: first) { _, _ in TextResult(text: "Unused") }
        try await eventually { controller.phase == .listening }
        if failsWhileListening { first.onFailure?(SpeakWayError.message("The microphone changed.")) } else { controller.finish() }
        try await eventually { controller.phase == .failed }
        #expect(controller.canRetry && first.cancellations == 1 && first.recording.count == tone(200).count)

        // A session that cannot be made, for example without a voice sample, sends nothing and loses nothing.
        controller.retry(settings: Settings(), session: { _ in throw SpeakWayError.message("Record a sample first.") }) { _, _ in TextResult(text: "Unused") }
        #expect(controller.phase == .failed && controller.canRetry && controller.error == "Record a sample first.")

        var second: ControlledSpeech?
        controller.retry(settings: Settings(), session: { let next = ControlledSpeech(recording: $0); second = next; return next }) { _, _ in
            TextResult(text: "Wednesday.")
        }
        try await eventually { controller.phase == .ready }
        #expect(first.finishes == (failsWhileListening ? 0 : 1) && second?.starts == 0 && second?.finishes == 1)
        #expect(second?.recording === first.recording && first.recording.count == 0) // Released with the result.
    }
    // A turn that heard nothing offers no retry, and a new turn releases the audio an old one kept.
    let controller = VoiceController(); let empty = ControlledSpeech()
    empty.finishError = SpeakWayError.message("The recording was too short.")
    controller.start(mode: .dictate, selection: "", settings: Settings(), session: empty) { _, _ in TextResult(text: "Unused") }
    try await eventually { controller.phase == .listening }
    controller.finish(); try await eventually { controller.phase == .failed }
    #expect(!controller.canRetry && empty.cancellations == 1)
    let kept = ControlledSpeech(); kept.hearsSpeech = true; kept.finishError = SpeakWayError.message("Offline")
    controller.start(mode: .dictate, selection: "", settings: Settings(), session: kept) { _, _ in TextResult(text: "Unused") }
    try await eventually { controller.phase == .listening }
    controller.finish(); try await eventually { controller.phase == .failed }
    #expect(kept.recording.count > 0)
    controller.start(mode: .dictate, selection: "", settings: Settings(), session: ControlledSpeech()) { _, _ in TextResult(text: "New") }
    #expect(kept.recording.count > 0)
    try await eventually { controller.phase == .listening }
    #expect(kept.recording.count == 0)
}

@Test @MainActor func aRecordingThatDoesNotStartLeavesTheFailedOneReadyToTryAgain() async throws {
    let controller = VoiceController(); let speech = ControlledSpeech()
    speech.hearsSpeech = true; speech.finishError = SpeakWayError.message("Offline")
    var began = 0
    @MainActor func start(_ mode: VoiceMode, _ selection: String, _ session: ControlledSpeech) {
        controller.start(mode: mode, selection: selection, settings: Settings(), session: session, onListening: { began += 1 }) { _, _ in TextResult(text: "Unused") }
    }
    start(.ask, "Selected text", speech)
    try await eventually { controller.phase == .listening }
    controller.finish(); try await eventually { controller.phase == .failed }

    let unplugged = ControlledSpeech(), cancelled = ControlledSpeech()
    unplugged.startError = SpeakWayError.message("No microphone is available."); cancelled.delayStart = true
    for (reason, attempt) in [("Select text in another app first.", { start(.translate, "", ControlledSpeech()) }),
                              ("Add your key.", { controller.reject("Add your key.") }),
                              ("No microphone is available.", { start(.dictate, "", unplugged) }),
                              ("", { start(.dictate, "", cancelled) })] as [(String, @MainActor () -> Void)] {
        attempt()
        if reason.isEmpty { try await eventually { cancelled.startGate != nil }; controller.cancel(); cancelled.startGate?.resume() }
        try await eventually { controller.phase == .failed }
        #expect(controller.canRetry && controller.mode == .ask && controller.selection == "Selected text")
        #expect(controller.error?.hasPrefix(reason) == true && controller.error?.hasSuffix("Your last Ask recording is still here, so you can try it again.") == true)
    }
    #expect(began == 1 && speech.recording.count == tone(200).count)
    var sent: TextRequest?
    controller.retry(settings: Settings(), session: { ControlledSpeech(recording: $0) }) { request, _ in sent = request; return TextResult(text: "Answer") }
    try await eventually { controller.phase == .ready }
    #expect(sent?.mode == .ask && sent?.selection == "Selected text")
}

@Test @MainActor func anAttemptCancelledBeforeItRunsLeavesTheNextRecordingAlone() async throws {
    let controller = VoiceController(); let first = ControlledSpeech()
    first.hearsSpeech = true; first.finishError = SpeakWayError.message("Offline")
    controller.start(mode: .dictate, selection: "", settings: Settings(), session: first) { _, _ in TextResult(text: "Unused") }
    try await eventually { controller.phase == .listening }
    controller.finish(); try await eventually { controller.phase == .failed }
    let next = ControlledSpeech(), queued = ControlledSpeech(recording: first.recording)
    // None of these gives the queued attempt a chance to run.
    controller.retry(settings: Settings(), session: { _ in queued }) { _, _ in TextResult(text: "Unused") }
    controller.cancel()
    controller.start(mode: .dictate, selection: "", settings: Settings(), session: next) { _, _ in TextResult(text: "Unused") }
    try await eventually { controller.phase == .listening }
    try await Task.sleep(for: .milliseconds(20))
    #expect(controller.phase == .listening && queued.finishes == 0 && next.finishes == 0 && next.cancellations == 0)
}

@Test @MainActor func aRecordingThatMayLackItsLastWordsSaysSoInEveryAttempt() async throws {
    let note = "The recording ended early, so your last words may be missing."
    for loses in ["the last buffer", "the microphone", "nothing"] {
        let controller = VoiceController(); let speech = ControlledSpeech()
        speech.hearsSpeech = true; speech.capturesEverything = loses == "nothing"
        controller.start(mode: .dictate, selection: "", settings: Settings(), session: speech) { request, _ in TextResult(text: request.transcript) }
        try await eventually { controller.phase == .listening }
        if loses == "the microphone" {
            speech.onFailure?(SpeakWayError.message("The microphone changed."))
            controller.retry(settings: Settings(), session: { ControlledSpeech(recording: $0) }) { request, _ in TextResult(text: request.transcript) }
        } else {
            let before = ProcessInfo.processInfo.systemUptime
            controller.finish()
            let after = ProcessInfo.processInfo.systemUptime
            // A busy app stops the microphone later than the key press.
            Thread.sleep(forTimeInterval: 0.03)
            try await eventually { speech.stoppedAt != nil }
            #expect((before...after).contains(speech.stoppedAt ?? 0))
        }
        try await eventually { controller.phase == .ready }
        #expect(controller.speechNote == (loses == "nothing" ? nil : note) && controller.result?.note == controller.speechNote)
    }
}

@Test @MainActor func theTurnListensUntilTheMicrophoneIsOffAndAFinishPressSurvivesALock() async throws {
    let controller = VoiceController(); let speech = ControlledSpeech()
    speech.hearsSpeech = true; speech.delayStop = true
    controller.start(mode: .dictate, selection: "", settings: Settings(), session: speech) { _, _ in TextResult(text: "Wednesday.") }
    try await eventually { controller.phase == .listening }
    #expect(!controller.interrupt("Asleep")) // Nothing is complete yet, so the caller cancels.
    controller.finish(); controller.finish()
    try await eventually { speech.stopGate != nil }
    #expect(controller.phase == .listening && speech.finishes == 0)
    #expect(controller.interrupt("Asleep"))
    speech.stopGate?.resume()
    try await Task.sleep(for: .milliseconds(20))
    #expect(controller.phase == .failed && controller.error == "Asleep" && controller.canRetry && speech.finishes == 0)
}

@Test @MainActor func anInterruptedTurnKeepsItsTranscriptAndDropsTheLateAnswer() async throws {
    let controller = VoiceController(); let speech = ControlledSpeech(); speech.hearsSpeech = true
    var response: CheckedContinuation<TextResult, Never>?
    controller.start(mode: .dictate, selection: "", settings: Settings(), session: speech) { _, _ in
        await withCheckedContinuation { response = $0 }
    }
    try await eventually { controller.phase == .listening }
    controller.finish(); try await eventually { response != nil }
    controller.interrupt("Asleep")
    response?.resume(returning: TextResult(text: "Late"))
    try await Task.sleep(for: .milliseconds(20))
    #expect(controller.phase == .failed && controller.error == "Asleep" && controller.result == nil)
    #expect(controller.transcript == speech.text && controller.canRetry)
}

@Test @MainActor func emptySpeechAndMissingSelectionNeverCallTheModel() async throws {
    let controller = VoiceController(); let speech = ControlledSpeech(); speech.text = " \n "
    var requests = 0
    controller.start(mode: .translate, selection: "", settings: Settings(), session: speech) { _, _ in requests += 1; return TextResult(text: "Unused") }
    #expect(controller.phase == .failed && speech.starts == 0)
    controller.start(mode: .ask, selection: "", preContext: String(repeating: "x", count: 24_001), settings: Settings(), session: speech) { _, _ in requests += 1; return TextResult(text: "Unused") }
    #expect(controller.phase == .failed && speech.starts == 0)
    controller.start(mode: .dictate, selection: "", settings: Settings(), session: speech) { _, _ in requests += 1; return TextResult(text: "Unused") }
    try await eventually { controller.phase == .listening }
    controller.finish(); try await eventually { controller.phase == .failed }
    #expect(requests == 0 && controller.result == nil)
}

@Test @MainActor func editingCompletedDictationPreservesRawSpeechAndNeverRedelivers() async throws {
    let controller = VoiceController(); let speech = ControlledSpeech()
    var deliveries = 0
    controller.didFinish = { _, _ in deliveries += 1 }
    #expect(!controller.editResult("No result yet"))
    controller.start(mode: .dictate, selection: "", settings: Settings(), session: speech) { _, _ in TextResult(text: "Wednesday.", note: "Fallback wrote this") }
    try await eventually { controller.phase == .listening }
    #expect(!controller.editResult("Still recording"))
    controller.finish(); try await eventually { controller.phase == .ready }
    #expect(!controller.editResult("  \n") && !controller.editResult(String(repeating: "x", count: 24_001)))
    #expect(controller.editResult("Thursday.\n\n1. Bring notes"))
    #expect(controller.result?.text == "Thursday.\n\n1. Bring notes" && controller.result?.note == "Fallback wrote this")
    #expect(controller.transcript == speech.text && controller.resultWasEdited && deliveries == 1)
    controller.start(mode: .ask, selection: "", settings: Settings(), session: ControlledSpeech()) { _, _ in TextResult(text: "Answer") }
    try await eventually { controller.phase == .listening }
    #expect(!controller.resultWasEdited)
    controller.finish(); try await eventually { controller.phase == .ready }
    #expect(!controller.editResult("Cannot edit answer as dictation"))
}

@Test @MainActor func completedTranscriptionCanProvideContextToOneFollowUpInEveryMode() async throws {
    for mode in VoiceMode.allCases {
        let controller = VoiceController()
        controller.start(mode: .dictate, selection: "", settings: Settings(), session: ControlledSpeech()) { _, _ in
            TextResult(text: "Meet Wednesday at two.")
        }
        try await eventually { controller.phase == .listening }
        controller.finish(); try await eventually { controller.phase == .ready }
        let previous = try #require(controller.result?.text)
        let followUp = ControlledSpeech(); followUp.text = "Bring notes."
        var requests: [TextRequest] = []
        controller.start(mode: mode, selection: "", preContext: previous, settings: Settings(), session: followUp) { request, _ in
            requests.append(request); return TextResult(text: "Follow-up result")
        }
        try await eventually { controller.phase == .listening }
        controller.finish(); try await eventually { controller.phase == .ready }
        let request = try #require(requests.first)
        #expect(request.mode == mode && request.preContext == "Meet Wednesday at two.")
        #expect(request.transcript == "Bring notes." && request.selection.isEmpty)
        #expect(requests.count == 1)

        controller.start(mode: .ask, selection: "", settings: Settings(), session: ControlledSpeech()) { request, _ in
            #expect(request.preContext.isEmpty)
            return TextResult(text: "Independent result")
        }
        try await eventually { controller.phase == .listening }
        controller.finish(); try await eventually { controller.phase == .ready }
        controller.cancel()
        #expect(controller.preContext.isEmpty)
    }
}

@Test @MainActor func previewsNeverDeliverAndAreClearedOnFailureCancellationAndNewTurns() async throws {
    let controller = VoiceController()
    var deliveries = 0
    controller.didFinish = { _, _ in deliveries += 1 }
    var preview: (@MainActor (ProcessingUpdate) -> Void)?
    var response: CheckedContinuation<TextResult, Error>?
    for outcome in ["failure", "cancel", "success"] {
        controller.start(mode: .dictate, selection: "", settings: Settings(), session: ControlledSpeech()) { _, onPreview in
            preview = onPreview
            onPreview(.preview("Incomplete draft"))
            return try await withCheckedThrowingContinuation { response = $0 }
        }
        try await eventually { controller.phase == .listening }
        controller.finish()
        try await eventually { response != nil }
        #expect(controller.previewText == "Incomplete draft")
        #expect(controller.result == nil && deliveries == 0)
        preview?(.preview("Coalesced draft"))
        if outcome == "failure" {
            response?.resume(throwing: SpeakWayError.message("Connection lost"))
            try await eventually { controller.phase == .failed }
        } else if outcome == "cancel" {
            controller.cancel()
            response?.resume(returning: TextResult(text: "Cancelled result"))
            await Task.yield()
        } else {
            response?.resume(returning: TextResult(text: "Complete final text"))
            try await eventually { controller.phase == .ready }
            #expect(controller.result?.text == "Complete final text" && deliveries == 1)
        }
        #expect(controller.previewText.isEmpty)
        let oldPreview = preview
        preview = nil; response = nil
        if outcome != "success" {
            controller.start(mode: .ask, selection: "", settings: Settings(), session: ControlledSpeech()) { _, _ in TextResult(text: "Unused") }
            try await eventually { controller.phase == .listening }
            oldPreview?(.preview("Stale preview"))
            try await Task.sleep(for: .milliseconds(120))
            #expect(controller.previewText.isEmpty && controller.result == nil && deliveries == 0)
            controller.cancel()
        }
    }
}

@Test @MainActor func slowModelResponseTimesOutAndKeepsTheTranscriptAvailable() async throws {
    let controller = VoiceController(); let speech = ControlledSpeech()
    controller.processingTimeout = { _ in .milliseconds(50) }
    var deliveries = 0; var modelCancelled = false
    controller.didFinish = { _, _ in deliveries += 1 }
    controller.start(mode: .dictate, selection: "", settings: Settings(), session: speech) { _, onPreview in
        onPreview(.preview("Partial polish"))
        do { try await Task.sleep(for: .seconds(5)) } catch { modelCancelled = true; throw error }
        return TextResult(text: "Too late")
    }
    try await eventually { controller.phase == .listening }
    controller.finish()
    try await eventually { controller.phase == .failed }
    #expect(controller.transcript == speech.text)
    #expect(controller.result == nil && deliveries == 0 && controller.previewText.isEmpty)
    #expect(controller.error?.localizedCaseInsensitiveContains("too long") == true)
    try await eventually { modelCancelled }

    // The next turn is unaffected by the abandoned request.
    controller.start(mode: .dictate, selection: "", settings: Settings(), session: ControlledSpeech()) { _, _ in TextResult(text: "Fresh result") }
    try await eventually { controller.phase == .listening }
    controller.finish(); try await eventually { controller.phase == .ready }
    #expect(controller.result?.text == "Fresh result" && deliveries == 1)
}

@Test @MainActor func processingTimeoutGivesAskMoreTimeThanDictationAndTranslation() {
    let controller = VoiceController()
    #expect(controller.processingTimeout(.ask) > controller.processingTimeout(.dictate))
    #expect(controller.processingTimeout(.dictate) == controller.processingTimeout(.translate))
    #expect(controller.processingTimeout(.dictate) >= .seconds(30) && controller.processingTimeout(.ask) <= .seconds(180))
}

@Test @MainActor func switchingToTheFallbackShowsItsProviderAndDropsThePartialPreview() async throws {
    let controller = VoiceController()
    var update: (@MainActor (ProcessingUpdate) -> Void)?
    var response: CheckedContinuation<TextResult, Error>?
    controller.start(mode: .dictate, selection: "", settings: Settings(), session: ControlledSpeech()) { _, onUpdate in
        update = onUpdate
        onUpdate(.preview("OpenAI partial"))
        onUpdate(.fallback(provider: "DeepSeek V4.1 Flash"))
        return try await withCheckedThrowingContinuation { response = $0 }
    }
    try await eventually { controller.phase == .listening }
    #expect(controller.fallbackProvider == nil)
    controller.finish(); try await eventually { response != nil }
    #expect(controller.fallbackProvider == "DeepSeek V4.1 Flash" && controller.previewText.isEmpty)
    update?(.preview("DeepSeek partial"))
    #expect(controller.previewText == "DeepSeek partial")
    response?.resume(returning: TextResult(text: "Final", note: "n"))
    try await eventually { controller.phase == .ready }
    #expect(controller.result?.text == "Final")

    let stale = update
    controller.start(mode: .ask, selection: "", settings: Settings(), session: ControlledSpeech()) { _, _ in TextResult(text: "Unused") }
    #expect(controller.fallbackProvider == nil)
    try await eventually { controller.phase == .listening }
    stale?(.fallback(provider: "Stale"))
    #expect(controller.fallbackProvider == nil)
    controller.cancel()
    #expect(controller.fallbackProvider == nil)
}
