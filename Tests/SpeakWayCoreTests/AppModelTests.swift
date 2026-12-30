import SwiftUI
import Testing
@testable import SpeakWay
@testable import SpeakWayCore

/// The app model in its preview mode: no Keychain, microphone, event tap or saved preferences.
@MainActor private func previewModel() -> AppModel {
    if !OverlayPreview.isEnabled { CommandLine.arguments.append("--preview-overlay") }
    let model = AppModel()
    model.prepareDictationPreview(target: nil, completion: .directPaste)
    return model
}

@Test @MainActor func aResultThatLacksWordsWaitsForReviewInsteadOfBeingInserted() async throws {
    let model = previewModel(), speech = ControlledSpeech()
    speech.note = "Some speech was left out."
    model.voice.start(mode: .dictate, selection: "", settings: model.settings, session: speech) { _, _ in TextResult(text: "Send 500.") }
    try await eventually { model.voice.phase == .listening }
    model.voice.finish()
    try await eventually { model.voice.phase == .ready && model.delivery != "Ready to insert" }
    // An attempted insertion would explain why this process has no target field.
    #expect(model.delivery.hasPrefix("Not inserted, because some words may be missing."))
    #expect(model.resultPresentation == .expanded && model.voice.result?.note == speech.note)
}

/// The popover and the workspace both show a result through this view.
@Test @MainActor func theSharedResultViewShowsWhatTheResultLeavesOut() {
    func height(note: String?) -> CGFloat {
        let view = ResultContentView(result: TextResult(text: "Send 500.", note: note), mode: .dictate)
        return NSHostingView(rootView: view.frame(width: 300)).fittingSize.height
    }
    #expect(height(note: "Some speech could not be matched and was left out.") > height(note: nil))
}

/// Uses a private pasteboard, so the user's clipboard is never read or changed.
@Test @MainActor func anAutomaticCopyLeavesTheClipboardToAnEarlierPasteUntilTheUserClicksCopy() async throws {
    let model = previewModel(), pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    model.textAccess.pasteboard = pasteboard
    model.settings.copyWhenNotInserted = true
    #expect(model.textAccess.borrowClipboard(for: RichTextDocument("An earlier dictation"), since: 0) { true } == nil)
    model.voice.start(mode: .ask, selection: "", settings: model.settings, session: ControlledSpeech()) { _, _ in TextResult(text: "The answer.") }
    try await eventually { model.voice.phase == .listening }
    model.voice.finish()
    try await eventually { model.delivery.hasPrefix("Not copied, because an earlier dictation is still being pasted.") }
    #expect(pasteboard.string(forType: .string) == "An earlier dictation" && model.resultPresentation == .expanded)
    // The clipboard holds that dictation now, not what the user copied.
    model.useClipboard("An earlier dictation")
    #expect(model.selectedText.isEmpty)
    model.copyResult()
    model.textAccess.restoreClipboard()
    #expect(pasteboard.string(forType: .string) == "The answer.")
}

@Test @MainActor func tryAgainWithoutAKeySendsNothingAndKeepsTheRecording() async throws {
    let model = previewModel(), speech = ControlledSpeech()
    speech.hearsSpeech = true; speech.finishError = SpeakWayError.message("The connection was lost.")
    model.voice.start(mode: .dictate, selection: "", settings: model.settings, session: speech) { _, _ in TextResult(text: "Unused") }
    try await eventually { model.voice.phase == .listening }
    model.voice.finish()
    try await eventually { model.voice.phase == .failed }
    // The key was removed after the recording. The first session still knew it.
    model.retry()
    #expect(model.voice.phase == .failed && model.voice.canRetry && speech.finishes == 1)
    #expect(model.voice.error == "Add your OpenAI API key in Settings to start recording.")
}

@Test @MainActor func tryAgainLeavesAContextChosenForAnotherModeAlone() async throws {
    let model = previewModel()
    // Every attempt below is cancelled before it runs, so nothing uses this key.
    model.keys = [.openAI: "Unused"]
    @MainActor func fail(_ mode: VoiceMode, _ selection: String = "", preContext: String = "") async throws {
        let speech = ControlledSpeech()
        speech.hearsSpeech = true; speech.finishError = SpeakWayError.message("The connection was lost.")
        model.mode = mode
        model.voice.start(mode: mode, selection: selection, preContext: preContext, settings: model.settings, session: speech) { _, _ in TextResult(text: "Unused") }
        try await eventually { model.voice.phase == .listening }
        model.voice.finish()
        try await eventually { model.voice.phase == .failed }
    }
    // The next question may not send the selection, and a dictation in between does not change that.
    model.clearContext()
    try await fail(.dictate)
    model.retry()
    #expect(model.voice.busy && model.pendingContext.excludesSelection)
    model.voice.cancel()

    // A choice made for the question itself is used up.
    try await fail(.ask, "Confidential passage")
    model.clearContext(); model.retry()
    #expect(model.voice.busy && !model.pendingContext.excludesSelection)
    model.voice.cancel()

    // A dictation has no selection to leave out, so Clear is about the next question.
    try await fail(.dictate, preContext: "Earlier words")
    model.mode = .ask
    model.useClipboard("Confidential clipboard"); model.clearContext()
    #expect(model.voice.preContext.isEmpty)
    model.retry()
    #expect(model.voice.busy && model.pendingContext.excludesSelection)
    model.voice.cancel()
    try await fail(.dictate)
    model.clearContext(); model.retry()
    #expect(model.voice.busy && model.pendingContext.excludesSelection)
    model.voice.cancel()

    // A choice is also used up when a dictation could not start and the question came back.
    try await fail(.ask, "Another passage")
    model.useClipboard("Confidential clipboard")
    model.mode = .dictate
    model.voice.reject("No microphone is available.")
    #expect(model.tryAgainTitle == "Try Ask again")
    model.retry()
    #expect(model.voice.busy && model.voice.selection == "Confidential clipboard" && !model.pendingContext.usesClipboard)
    model.voice.cancel()

    // A later choice for another mode replaces it, so Try again leaves that one alone.
    try await fail(.translate, "A passage")
    model.useClipboard("Text to translate")
    model.mode = .ask
    model.useClipboard("Text to ask about")
    model.retry()
    #expect(model.voice.selection == "Text to translate" && model.pendingContext.resolve(externalSelection: "Selected") == "Text to ask about")
    model.voice.cancel()

    // A translation cannot start, so the dictation comes back. The panel is about the translation.
    try await fail(.dictate, preContext: "Earlier words")
    #expect(model.tryAgainTitle == "Try again")
    model.mode = .translate
    model.voice.reject("Select text in another app first.")
    #expect(model.voice.canRetry && model.tryAgainTitle == "Try Dictate again")
    model.useClipboard("A passage to translate")
    #expect(model.voice.preContext == "Earlier words")
    model.retry()
    #expect(model.voice.busy && model.mode == .dictate && model.pendingContext.usesClipboard)
    model.voice.cancel()
}

@Test @MainActor func clearAndUseClipboardChangeWhatTryAgainSends() async throws {
    let model = previewModel(), speech = ControlledSpeech()
    speech.hearsSpeech = true; speech.finishError = SpeakWayError.message("The connection was lost.")
    model.mode = .ask
    model.voice.start(mode: .ask, selection: "Confidential passage", preContext: "Earlier words", settings: model.settings, session: speech) { _, _ in TextResult(text: "Unused") }
    try await eventually { model.voice.phase == .listening }
    model.voice.finish()
    var sent: [String] = []
    for (choose, selection) in [({ model.useClipboard("Another passage") }, "Another passage"), ({ model.clearContext() }, "")] as [(@MainActor () -> Void, String)] {
        try await eventually { model.voice.phase == .failed }
        choose()
        #expect(model.voice.selection == selection && model.voice.preContext.isEmpty && model.selectedText == selection)
        model.voice.retry(settings: model.settings, session: { ControlledSpeech(recording: $0) }) { request, _ in
            sent.append(request.selection + request.preContext); throw SpeakWayError.message("HTTP 503")
        }
    }
    try await eventually { model.voice.phase == .failed && sent.count == 2 }
    #expect(sent == ["Another passage", ""])
}
