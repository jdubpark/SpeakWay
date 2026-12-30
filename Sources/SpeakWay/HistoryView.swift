import SwiftUI
import AVFoundation
import SpeakWayCore

/// The saved recordings, the ones the search shows, and the selected one.
struct HistoryList {
    private(set) var entries: [HistoryEntry] = []
    /// Read on every redraw, so it is computed only when the query or the recordings change.
    private(set) var shown: [HistoryEntry] = []
    var search = "" { didSet { if search != oldValue { refresh() } } }
    var selection: HistoryEntry.ID?
    var selected: HistoryEntry? { shown.first { $0.id == selection } }
    /// The entry whose draft is open. The list keeps it as it was opened, whatever happens to the recording,
    /// until the draft is saved or cancelled.
    var edited: HistoryEntry?

    mutating func replace(with entries: [HistoryEntry]) {
        self.entries = entries
        if let edited {
            if let index = entries.firstIndex(where: { $0.id == edited.id }) { self.entries[index] = edited }
            else { self.entries.insert(edited, at: 0) }
        }
        refresh()
    }

    mutating func update(_ entry: HistoryEntry) {
        guard let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        entries[index] = entry; refresh()
    }

    /// Selects the neighbour of a removed recording. A recording chosen meanwhile stays selected.
    mutating func remove(_ id: HistoryEntry.ID) {
        guard edited?.id != id else { return }
        if selection == id, let index = shown.firstIndex(where: { $0.id == id }) {
            selection = shown.indices.contains(index + 1) ? shown[index + 1].id : index > 0 ? shown[index - 1].id : nil
        }
        entries.removeAll { $0.id == id }; refresh()
    }

    /// Keeps the selection on a recording that the list still shows.
    private mutating func refresh() {
        shown = entries.filter { $0.matches(search) }
        if selected == nil { selection = shown.first?.id }
    }
}

/// Plays one saved recording at a time. The app silences it before a microphone opens, because SpeakWay does not
/// count its own sound as playback that can reach the recording.
@MainActor final class HistoryPlayer: ObservableObject {
    @Published private var player: AVAudioPlayer?
    var canStop: Bool { player != nil }

    /// Starts within the click. A start that waited its turn could come after the microphone opened.
    func play(_ folder: RecordingFolder) throws {
        stop()
        try folder.check()
        // The app writes a single fixed filename; never follow paths from edited metadata.
        let player = try AVAudioPlayer(contentsOf: folder.url.appendingPathComponent("audio.wav"))
        if player.play() { self.player = player }
    }

    func stop() { player?.stop(); player = nil }
}

struct HistoryView: View {
    let revision: Int
    @ObservedObject var player: HistoryPlayer
    let canPlay: Bool
    var directory = RecordingHistory.directory
    @State private var list = HistoryList()
    /// Nil when the folder's size could not be read.
    @State private var storedBytes: Int64?
    @State private var loading = true
    /// Edits and removals made here. Each one reads the folder again for its count and size.
    @State private var changes = 0
    @State private var error: String?
    @State private var draft = ""
    @State private var saving = false
    @State private var trashCandidate: HistoryEntry?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                VStack(alignment: .leading, spacing: 6) {
                    Text("History").font(.system(size: 28, weight: .semibold))
                    Text(summary).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Open folder", systemImage: "folder") { openFolder() }
            }
            if loading { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            else if list.entries.isEmpty {
                ContentUnavailableView("No saved recordings", systemImage: "clock", description: Text("Completed recordings appear here when local history is enabled in Settings."))
            } else {
                HStack(alignment: .top, spacing: 20) {
                    VStack(alignment: .leading, spacing: 8) {
                        TextField("Search", text: $list.search, prompt: Text("Search text"))
                            .textFieldStyle(.roundedBorder).accessibilityIdentifier("historySearch")
                        if list.shown.isEmpty {
                            Text("No recording contains “\(list.search.trimmingCharacters(in: .whitespacesAndNewlines))”.")
                                .font(.callout).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        } else {
                            List(list.shown, selection: $list.selection) { entry in row(entry) }
                                .listStyle(.bordered).accessibilityLabel("Saved recordings")
                        }
                    }
                    // An open edit belongs to the selected recording.
                    .frame(width: 230).disabled(list.edited != nil)
                    if let entry = list.selected {
                        ScrollView { detail(entry).padding(.trailing, 8) }
                    } else { Spacer(minLength: 0) }
                }
            }
            if let error { Text(error).font(.callout).foregroundStyle(.red) }
        }
        .padding(30).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: [revision, changes]) {
            let directory = directory
            let result = await Task.detached(priority: .utility) {
                Result { (try RecordingHistory.load(from: directory), RecordingHistory.storedBytes(in: directory)) }
            }.value
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let (items, bytes)):
                list.replace(with: items); storedBytes = bytes; error = nil
            case .failure(let failure): error = failure.localizedDescription
            }
            loading = false
        }
        .onChange(of: list.selection) { _, _ in player.stop() }
        .onDisappear { player.stop() }
        .confirmationDialog("Move this recording to the Trash?", isPresented: Binding(get: { trashCandidate != nil }, set: { if !$0 { trashCandidate = nil } }),
                            presenting: trashCandidate) { entry in
            Button("Move to Trash", role: .destructive) { moveToTrash(entry) }
            Button("Cancel", role: .cancel) {}
        } message: { entry in
            Text("The audio and text from \(entry.createdAt.formatted(date: .abbreviated, time: .shortened)) leave History. They stay in the Trash until you empty it.")
        }
    }

    private var summary: String {
        guard !loading, !list.entries.isEmpty else { return "Corrected text, original speech, and recordings saved on this Mac." }
        let size = storedBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "size unknown"
        return "\(list.entries.count) \(list.entries.count == 1 ? "recording" : "recordings") on this Mac · \(size)"
    }

    private func row(_ entry: HistoryEntry) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(entry.createdAt.formatted(date: .abbreviated, time: .shortened)).font(.system(size: 12, weight: .medium))
                Spacer(minLength: 4)
                if entry.processingError != nil {
                    Image(systemName: "exclamationmark.circle").font(.system(size: 11)).accessibilityLabel("Did not finish")
                }
                Text(entry.mode.title).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Text(Self.firstLine(of: entry)).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
        }.padding(.vertical, 3)
    }

    /// The first words of what was kept, without Markdown marks.
    private static func firstLine(of entry: HistoryEntry) -> String {
        let text = entry.displayText ?? entry.rawTranscript
        let line = text.split(whereSeparator: \.isNewline).lazy
            .map { RichTextDocument(String($0)).plainText.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
        return line ?? "No transcript was captured."
    }

    private func detail(_ entry: HistoryEntry) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            if let text = entry.displayText {
                Text(entry.editedText != nil ? "Edited text" : entry.mode == .dictate ? "Corrected text" : entry.mode == .translate ? "Translation" : "Answer")
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                if list.edited?.id == entry.id {
                    TextEditor(text: $draft).font(.system(size: 15)).frame(minHeight: 180)
                        .accessibilityLabel("Saved transcription text").disabled(saving)
                    HStack {
                        Button(saving ? "Saving…" : "Save changes") { saveEdit(entry) }
                            .buttonStyle(.borderedProminent).tint(actionBlue).disabled(saving)
                        Button("Cancel") { list.edited = nil; error = nil; changes += 1 }.disabled(saving)
                    }
                } else {
                    FormattedText(document: RichTextDocument(text))
                    HStack {
                        Button("Copy text", systemImage: "doc.on.doc") { TextAccess.copy(RichTextDocument(text)) }
                        if entry.mode == .dictate {
                            Button("Edit", systemImage: "pencil") { draft = text; list.edited = entry; error = nil }
                        }
                    }
                }
                if entry.editedText != nil, let original = entry.correctedText {
                    DisclosureGroup("Original correction") { FormattedText(document: RichTextDocument(original)) }
                        .font(.caption)
                }
            }
            if let note = entry.note { Text(note).font(.callout).foregroundStyle(.secondary) }
            if let processingError = entry.processingError { Text(processingError).font(.callout).foregroundStyle(.secondary) }
            Divider()
            Text("Raw transcription").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
            Text(entry.rawTranscript.isEmpty ? "No transcript was captured." : entry.rawTranscript)
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            HStack {
                Button("Copy raw text") { TextAccess.copy(entry.rawTranscript) }.disabled(entry.rawTranscript.isEmpty)
                if entry.audioFilename != nil {
                    Button("Play audio", systemImage: "play.fill") { play(entry) }.disabled(!canPlay)
                    Button("Stop", systemImage: "stop.fill") { player.stop() }.disabled(!player.canStop)
                }
            }
            if let audioError = entry.audioError { Text(audioError).font(.caption).foregroundStyle(.secondary) }
            Divider()
            HStack {
                Button("Show files") { open(entry) { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: $0.path) } }
                Button("Move to Trash…", systemImage: "trash") { trashCandidate = entry }
                    .disabled(list.edited != nil).accessibilityIdentifier("trashRecording")
            }
        }.padding(.vertical, 8)
    }

    private func openFolder() {
        // Opening an empty history uses the parent without creating files on the UI thread.
        if FileManager.default.fileExists(atPath: directory.path) { NSWorkspace.shared.open(directory) }
        else { error = "The history folder is created after your first saved recording." }
    }
    private func saveEdit(_ entry: HistoryEntry) {
        saving = true
        let text = draft
        Task {
            do {
                list.update(try await RecordingHistory.saveEdit(in: entry.folder, text: text))
                list.edited = nil; error = nil; changes += 1
            } catch { self.error = "Your edit wasn’t saved. \(error.localizedDescription) You can still copy your text." }
            saving = false
        }
    }
    private func moveToTrash(_ entry: HistoryEntry) {
        player.stop()
        Task {
            do {
                try await RecordingHistory.moveToTrash(entry.folder)
                list.remove(entry.id)
                error = nil; changes += 1
            } catch { self.error = "This recording couldn’t be moved to the Trash: \(error.localizedDescription) Choose Open folder to move it in Finder." }
        }
    }
    private func play(_ entry: HistoryEntry) {
        do { try player.play(entry.folder); error = nil } catch { showOpenFailure(error) }
    }
    private func open(_ entry: HistoryEntry, _ action: @escaping (URL) -> Void) {
        Task {
            do { action(try await RecordingHistory.perform(in: entry.folder) { $0 }); error = nil }
            catch { showOpenFailure(error) }
        }
    }
    private func showOpenFailure(_ failure: Error) {
        error = "This recording couldn’t be opened: \(failure.localizedDescription) Choose Open folder to find it in Finder."
    }
}
