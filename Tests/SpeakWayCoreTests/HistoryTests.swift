import Foundation
import AVFoundation
import Testing
@testable import SpeakWay
@testable import SpeakWayCore

private func save(_ archive: RecordingArchive, text: String, result: TextResult?) async throws -> HistoryEntry? {
    try await withCheckedThrowingContinuation { continuation in
        archive.save(mode: .dictate, rawTranscript: text, result: result) { outcome in
            #expect(!Thread.isMainThread)
            continuation.resume(with: outcome)
        }
    }
}

@Test func historyRetainsRawAndCorrectedTextWithPlayableOrderedAudio() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let archive = RecordingArchive(directory: root)
    archive.append(Data([0x00, 0x00, 0xff, 0x7f]))
    archive.append(Data([0x00, 0x80, 0x01, 0x00]))
    let raw = "Tuesday, oh wait, that’s incorrect. I meant Wednesday."
    let entry = try #require(try await save(archive, text: raw, result: TextResult(text: "**Wednesday.**")))
    let saved = try #require(RecordingHistory.load(from: root).first)
    #expect(saved.folder.url.lastPathComponent == entry.folder.url.lastPathComponent && saved.rawTranscript == raw)
    #expect(saved.correctedText == "**Wednesday.**" && saved.audioError == nil)
    let url = entry.folder.url.appendingPathComponent(try #require(entry.audioFilename))
    let audio = try AVAudioFile(forReading: url)
    #expect(audio.length == 4 && audio.fileFormat.sampleRate == 24_000 && audio.fileFormat.channelCount == 1)
    let data = try Data(contentsOf: url)
    #expect(Array(data.suffix(8)) == [0x00, 0x00, 0xff, 0x7f, 0x00, 0x80, 0x01, 0x00])
    let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    #expect(permissions == 0o600)
}

@Test func discardedAudioAndLateChunksCannotLeakIntoTheNextRecording() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cancelled = RecordingArchive(directory: root)
    cancelled.append(Data([1, 0])); cancelled.discard(); cancelled.append(Data([2, 0]))
    #expect(try await save(cancelled, text: "Cancelled", result: nil) == nil)
    let next = RecordingArchive(directory: root)
    next.append(Data([3, 0]))
    let entry = try #require(try await save(next, text: "Next turn", result: TextResult(text: "Next turn.")))
    next.append(Data([4, 0]))
    #expect(try await save(next, text: "Duplicate", result: nil) == nil)
    let entries = try RecordingHistory.load(from: root)
    #expect(entries.count == 1 && entries[0].rawTranscript == "Next turn")
    let data = try Data(contentsOf: entry.folder.url.appendingPathComponent("audio.wav"))
    #expect(data.count == 46 && Array(data.suffix(2)) == [3, 0])
}

@Test func archiveWriteFailureIsReportedWithoutOverwritingExistingFiles() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data("A file cannot contain a history folder".utf8).write(to: root)
    defer { try? FileManager.default.removeItem(at: root) }
    let result = TextResult(text: "Wednesday.")
    let archive = RecordingArchive(directory: root)
    do {
        _ = try await save(archive, text: "Tuesday, I mean Wednesday", result: result)
        Issue.record("An unwritable history location must report its failure")
    } catch {
        #expect(try String(contentsOf: root, encoding: .utf8) == "A file cannot contain a history folder")
    }
}

@Test func aSuccessfulRetryCompletesTheFailedEntryAndKeepsItsAudio() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let archive = RecordingArchive(directory: root)
    archive.append(Data([1, 0, 2, 0]))
    archive.save(mode: .dictate, rawTranscript: "", result: nil, error: "The connection was lost.") { _ in }
    _ = try await RecordingHistory.saveRetry(in: archive.folder, rawTranscript: "Tuesday, no, Wednesday", result: TextResult(text: "Wednesday."),
                                             error: nil)
    let entries = try RecordingHistory.load(from: root)
    let saved = try #require(entries.first)
    #expect(entries.count == 1 && saved.rawTranscript == "Tuesday, no, Wednesday" && saved.correctedText == "Wednesday.")
    #expect(saved.processingError == nil && saved.editedText == nil && saved.audioFilename == "audio.wav")
}

@Test func theNoteAboutMissingSpeechIsSavedAndEntriesFromBeforeItStillLoad() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    // The fields that were saved before notes.
    let old = UUID()
    let folder = root.appendingPathComponent(old.uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data("""
    {"audioFilename":"audio.wav","correctedText":"Wednesday.","createdAt":756864000,"id":"\(old.uuidString)","mode":"dictate","rawTranscript":"Wednesday","sources":[]}
    """.utf8).write(to: folder.appendingPathComponent("transcript.json"))
    let entry = try #require(RecordingHistory.load(from: root).first)
    #expect(entry.folder.url.lastPathComponent == old.uuidString && entry.correctedText == "Wednesday." && entry.note == nil)

    let archive = RecordingArchive(directory: root)
    archive.append(Data([1, 0, 2, 0]))
    let partial = TextResult(text: "Send 500.", note: "Some speech was left out.")
    let saved = try #require(try await save(archive, text: "Send 500", result: partial))
    #expect(try RecordingHistory.load(from: root).first { $0.rawTranscript == "Send 500" }?.note == partial.note)
    // A complete second attempt removes the note.
    _ = try await RecordingHistory.saveRetry(in: saved.folder, rawTranscript: "Send 500 on Friday", result: TextResult(text: "Send 500 on Friday."), error: nil)
    #expect(try #require(RecordingHistory.load(from: root).first { $0.rawTranscript == "Send 500 on Friday" }).note == nil)
}

@Test func editingHistoryImmediatelyAfterSavePreservesOriginalsAndAudio() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let archive = RecordingArchive(directory: root)
    archive.append(Data([1, 0, 2, 0]))
    archive.save(mode: .dictate, rawTranscript: "Tuesday, actually Wednesday", result: TextResult(text: "Wednesday.")) { result in
        if case .failure(let error) = result { Issue.record("Initial save failed: \(error)") }
    }
    let firstEdit = try await RecordingHistory.saveEdit(in: archive.folder, text: "Thursday.\n\n- Bring notes")
    let secondEdit = try await RecordingHistory.saveEdit(in: archive.folder, text: "Friday.")
    #expect(firstEdit.correctedText == "Wednesday." && secondEdit.correctedText == "Wednesday.")
    let saved = try #require(RecordingHistory.load(from: root).first)
    #expect(saved.rawTranscript == "Tuesday, actually Wednesday" && saved.displayText == "Friday.")
    #expect(saved.editedAt != nil && saved.createdAt == firstEdit.createdAt && saved.audioFilename == "audio.wav")
    let audioURL = archive.folder.url.appendingPathComponent("audio.wav")
    #expect(Array(try Data(contentsOf: audioURL).suffix(4)) == [1, 0, 2, 0])
    do { _ = try await RecordingHistory.saveEdit(in: archive.folder, text: " \n"); Issue.record("Empty edit must fail") } catch {}
    #expect(try RecordingHistory.load(from: root).first?.displayText == "Friday.")
}

@Test func movingARecordingToTheTrashTakesOnlyThatRecordingEvenRightAfterItsSave() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let trash = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: trash) }
    let kept = RecordingArchive(directory: root)
    kept.append(Data([1, 0, 2, 0]))
    let keptEntry = try #require(try await save(kept, text: "Keep this one", result: TextResult(text: "Keep this one.")))
    let keptBytes = try #require(RecordingHistory.storedBytes(in: root))

    let removed = RecordingArchive(directory: root)
    removed.append(Data(repeating: 7, count: 4_800))
    // The save is still queued. A removal that ran first would let the save write the recording back.
    removed.save(mode: .ask, rawTranscript: "A private question", result: TextResult(text: "A private answer.")) { _ in }
    try await RecordingHistory.perform(in: removed.folder) { folder in
        try FileManager.default.moveItem(at: folder, to: trash.appendingPathComponent(folder.lastPathComponent))
    }

    #expect(try RecordingHistory.load(from: root).map(\.rawTranscript) == [keptEntry.rawTranscript])
    #expect(RecordingHistory.storedBytes(in: root) == keptBytes)
    // The recording moved whole. Nothing was erased.
    let moved = trash.appendingPathComponent(removed.folder.url.lastPathComponent)
    #expect(try Data(contentsOf: moved.appendingPathComponent("audio.wav")).count == 44 + 4_800)
    #expect(try RecordingHistory.load(from: trash).first?.rawTranscript == "A private question")
    // A recording that is already gone reports an error and leaves the others alone.
    do {
        try await RecordingHistory.perform(in: removed.folder) { try FileManager.default.removeItem(at: $0) }
        Issue.record("A missing recording must report its failure")
    } catch {}
    #expect(try RecordingHistory.load(from: root).count == 1)
}

@Test func historySearchReadsEditsCorrectionsAndRawSpeechInBothLanguages() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let archive = RecordingArchive(directory: root)
    var entry = try #require(try await save(archive, text: "um, 내일 meeting은 세 시, 아니 두 시예요",
                                            result: TextResult(text: "내일 meeting은 두 시예요. Bring the **résumé**.")))
    #expect(entry.matches("MEETING") && entry.matches("두 시예요") && entry.matches("resume"))
    #expect(entry.matches("아니") && entry.matches("  "))
    #expect(!entry.matches("Thursday"))
    entry = try await RecordingHistory.saveEdit(in: entry.folder, text: "Moved to Thursday.")
    #expect(entry.matches("thursday") && entry.matches("résumé"))
}

/// Recordings that were copied, restored or edited by hand.
@Test func anActionReachesOnlyTheFolderThatItsEntryWasReadFrom() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let trash = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: trash) }
    func record(_ text: String) async throws -> URL {
        let archive = RecordingArchive(directory: root)
        archive.append(Data([1, 0, 2, 0]))
        return try #require(try await save(archive, text: text, result: TextResult(text: text))).folder.url
    }
    func transcript(_ folder: URL) throws -> Data { try Data(contentsOf: folder.appendingPathComponent("transcript.json")) }
    func listed(_ text: String) throws -> HistoryEntry { try #require(RecordingHistory.load(from: root).first { $0.rawTranscript == text }) }
    let first = try await record("First"), other = try await record("Other")
    let otherBytes = try transcript(other)
    // The first recording's file carries the other one's id, and so does a copy that was made in Finder.
    let copy = root.appendingPathComponent("\(other.lastPathComponent) copy")
    try FileManager.default.copyItem(at: other, to: copy)
    for (folder, text) in [(first, "First"), (copy, "Copy")] {
        try String(decoding: otherBytes, as: UTF8.self).replacingOccurrences(of: "Other", with: text)
            .write(to: folder.appendingPathComponent("transcript.json"), atomically: true, encoding: .utf8)
    }
    #expect(try Set(RecordingHistory.load(from: root).map(\.id)).count == 3)
    for text in ["First", "Copy"] {
        let edited = try await RecordingHistory.saveEdit(in: try listed(text).folder, text: "\(text), edited")
        #expect(edited.rawTranscript == text && edited.displayText == "\(text), edited")
        try await RecordingHistory.perform(in: edited.folder) {
            try FileManager.default.moveItem(at: $0, to: trash.appendingPathComponent($0.lastPathComponent))
        }
    }
    #expect(try Set(FileManager.default.contentsOfDirectory(atPath: trash.path)) == [first.lastPathComponent, copy.lastPathComponent])
    #expect(try transcript(other) == otherBytes)

    // Another recording takes the place of the one on screen before the user confirms.
    let onScreen = try listed("Other")
    try FileManager.default.moveItem(at: other, to: trash.appendingPathComponent("Moved in Finder"))
    try FileManager.default.copyItem(at: trash.appendingPathComponent(first.lastPathComponent), to: other)
    let replacement = try transcript(other)
    await #expect(throws: SpeakWayError.self) {
        try await RecordingHistory.perform(in: onScreen.folder) { try FileManager.default.removeItem(at: $0) }
    }
    await #expect(throws: SpeakWayError.self) { try await RecordingHistory.saveEdit(in: onScreen.folder, text: "Changed") }
    #expect(try transcript(other) == replacement)
}

@Test func aHistoryFolderThatCannotBeReadHasAnUnknownSize() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    #expect(RecordingHistory.storedBytes(in: root) == 0)
    var folders: [String] = []
    for text in ["First", "Second"] {
        let entry = try #require(try await save(RecordingArchive(directory: root), text: text, result: nil))
        folders.append(entry.folder.url.path)
    }
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folders[0])
        try? FileManager.default.removeItem(at: root)
    }
    #expect(try #require(RecordingHistory.storedBytes(in: root)) > 0)
    // The first mode hides the file names. The second shows them without their sizes.
    for mode in [0o000, 0o400] {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: folders[0])
        #expect(RecordingHistory.storedBytes(in: root) == nil, "\(String(mode, radix: 8))")
    }
}

private func entry(_ text: String) -> HistoryEntry {
    HistoryEntry(folder: RecordingFolder(URL(filePath: "/" + UUID().uuidString)), recordingID: UUID(), createdAt: Date(), mode: .dictate, rawTranscript: text, correctedText: text, audioFilename: nil,
                 audioError: nil, processingError: nil, sources: [])
}

@Test func aFinishedRemovalLeavesTheRecordingChosenMeanwhileSelected() {
    let first = entry("First"), second = entry("Second"), third = entry("Third"), fourth = entry("Fourth")
    var list = HistoryList()
    list.replace(with: [first, second, third, fourth])
    #expect(list.selection == first.id)
    // The first one is on its way to the Trash while the user opens the third one to edit it.
    list.selection = third.id
    list.remove(first.id)
    #expect(list.selected?.id == third.id && list.shown.map(\.id) == [second.id, third.id, fourth.id])
    list.remove(third.id)
    #expect(list.selection == fourth.id)
    list.remove(fourth.id)
    #expect(list.selection == second.id)
    list.remove(second.id)
    #expect(list.selection == nil && list.shown.isEmpty)
}

@Test func anEditThatNoLongerMatchesTheSearchLeavesTheListWithAValidSelection() {
    let kept = entry("Meet on Tuesday"), other = entry("Buy coffee")
    var edited = entry("Call Bob on Tuesday")
    var list = HistoryList()
    list.replace(with: [edited, other, kept])
    list.search = "tuesday"
    #expect(list.shown.map(\.id) == [edited.id, kept.id] && list.selection == edited.id)
    edited.rawTranscript = "Call Bob"; edited.correctedText = "Call Bob"
    list.update(edited)
    #expect(list.shown.map(\.id) == [kept.id] && list.selected?.id == kept.id)
    list.search = ""
    #expect(list.shown.map(\.rawTranscript) == ["Call Bob", "Buy coffee", "Meet on Tuesday"])
}

@Test func anOpenDraftKeepsItsEntryUntilItIsSavedOrCancelled() {
    let other = entry("Buy coffee"), opened = entry("Call Bob on Tuesday")
    var list = HistoryList()
    list.replace(with: [other, opened])
    list.search = "tuesday"
    list.edited = list.selected
    func keepsTheDraft() -> Bool { list.selected?.id == opened.id && list.selected?.displayText == "Call Bob on Tuesday" }
    // The result editor saves the same recording without the word that the search looks for.
    var changed = opened
    changed.rawTranscript = "Call Bob"; changed.correctedText = "Call Bob"
    list.replace(with: [other, changed])
    #expect(keepsTheDraft())
    // A removal that was already confirmed finishes, or Finder moves the only folder that is left.
    list.remove(opened.id)
    #expect(keepsTheDraft())
    list.replace(with: [])
    #expect(keepsTheDraft())

    list.edited = nil
    list.replace(with: [other, changed])
    #expect(list.selected == nil && list.shown.isEmpty && list.entries.count == 2)
}
