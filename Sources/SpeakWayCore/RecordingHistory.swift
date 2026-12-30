import Foundation

/// Where one recording is kept, and which folder that was when the recording was read or saved.
public final class RecordingFolder: @unchecked Sendable {
    public let url: URL
    /// The numbers of the disk and the folder. Nil until the first save, which sets it on the history queue.
    private var identity: [NSNumber?]?

    init(_ url: URL) { self.url = url }
    convenience init(existing url: URL) throws { self.init(url); try identify() }

    func identify() throws { identity = try Self.identity(of: url) }

    /// Throws when another folder, or none, is in this place now.
    public func check() throws {
        guard let identity, identity == (try? Self.identity(of: url)) else {
            throw SpeakWayError.message("The recording’s folder was moved or replaced.")
        }
    }

    private static func identity(of url: URL) throws -> [NSNumber?] {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return [attributes[.systemNumber] as? NSNumber, attributes[.systemFileNumber] as? NSNumber]
    }
}

public struct HistoryEntry: Codable, Identifiable, Sendable {
    /// Where this entry was read or saved. `read` and `RecordingArchive.save` set it, and the file does not hold it.
    public internal(set) var folder: RecordingFolder!
    public var id: URL { folder.url }
    /// Written for versions that need it. It finds no files, because a copied file holds the id of the original.
    let recordingID: UUID
    public let createdAt: Date
    public let mode: VoiceMode
    public internal(set) var rawTranscript: String
    public internal(set) var correctedText: String?
    public let audioFilename: String?
    public let audioError: String?
    public internal(set) var processingError: String?
    public internal(set) var sources: [SourceLink]
    /// What the result leaves out, or which provider replaced OpenAI. Entries from before this field have none.
    public internal(set) var note: String?
    public var editedText: String?
    public var editedAt: Date?
    public var displayText: String? { editedText ?? correctedText }

    private enum CodingKeys: String, CodingKey {
        case recordingID = "id", createdAt, mode, rawTranscript, correctedText, audioFilename, audioError, processingError
        case sources, note, editedText, editedAt
    }

    /// True when the edit, the corrected text or the raw transcript contains `query`. Case and accents are ignored.
    public func matches(_ query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        return [editedText, correctedText, rawTranscript].contains { $0?.localizedStandardContains(query) == true }
    }
}

public enum RecordingHistory {
    // An immediate edit follows its still-pending initial save on this queue.
    static let queue = DispatchQueue(label: "com.speakway.recording-history", qos: .utility)
    static let pendingSaves = DispatchGroup()
    public static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SpeakWay/History", isDirectory: true)
    }

    public static func load(from directory: URL = directory) throws -> [HistoryEntry] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let folders = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        return folders.compactMap { try? read(RecordingFolder(existing: $0)) }.sorted { $0.createdAt > $1.createdAt }
    }

    private static func read(_ folder: RecordingFolder) throws -> HistoryEntry {
        var entry = try JSONDecoder().decode(HistoryEntry.self, from: Data(contentsOf: folder.url.appendingPathComponent("transcript.json")))
        entry.folder = folder
        return entry
    }

    static func write(_ entry: HistoryEntry) throws {
        let url = entry.folder.url.appendingPathComponent("transcript.json")
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(entry).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// The size of every file in the history folder, or nil when any part of the folder cannot be read.
    public static func storedBytes(in directory: URL = directory) -> Int64? {
        guard FileManager.default.fileExists(atPath: directory.path) else { return 0 }
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        var complete = true
        guard let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: keys, errorHandler: { _, _ in
            complete = false; return false
        }) else { return nil }
        var total: Int64 = 0
        for case let file as URL in files {
            guard let values = try? file.resourceValues(forKeys: Set(keys)) else { return nil }
            guard values.isRegularFile == true else { continue }
            guard let size = values.fileSize else { return nil }
            total += Int64(size)
        }
        return complete ? total : nil
    }

    /// Runs `work` in a recording's folder if it is still the same folder. Every save and edit already queued
    /// comes first, so a late write cannot bring back a recording that `work` removes.
    public static func perform<T: Sendable>(in folder: RecordingFolder, _ work: @escaping @Sendable (URL) throws -> T) async throws -> T {
        pendingSaves.enter()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                defer { pendingSaves.leave() }
                continuation.resume(with: Result { try folder.check(); return try work(folder.url) })
            }
        }
    }

    /// Moves one recording, with its audio and transcript, to the Trash. Only a confirmed click calls it.
    public static func moveToTrash(_ folder: RecordingFolder) async throws {
        try await perform(in: folder) { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    }

    public static func saveEdit(in folder: RecordingFolder, text: String) async throws -> HistoryEntry {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.count <= 24_000 else {
            throw SpeakWayError.message("Enter between 1 and 24,000 characters.")
        }
        return try await update(folder) { $0.editedText = text; $0.editedAt = Date() }
    }

    /// Records the outcome of trying a failed turn again, in the entry that already holds its audio.
    public static func saveRetry(in folder: RecordingFolder, rawTranscript: String, result: TextResult?, error: String?) async throws -> HistoryEntry {
        try await update(folder) {
            if !rawTranscript.isEmpty { $0.rawTranscript = rawTranscript }
            if let result { $0.correctedText = result.text; $0.sources = result.sources; $0.note = result.note }
            $0.processingError = error
        }
    }

    private static func update(_ folder: RecordingFolder, _ change: @escaping @Sendable (inout HistoryEntry) -> Void) async throws -> HistoryEntry {
        try await perform(in: folder) { _ in
            var entry = try read(folder)
            change(&entry)
            try write(entry)
            return entry
        }
    }
}

/// Buffers the already-created PCM chunks without waiting for disk. Final WAV
/// assembly and atomic transcript writes run on a utility queue after delivery.
public final class RecordingArchive: @unchecked Sendable {
    /// Usable at once for an edit, which follows the save on the queue.
    public let folder: RecordingFolder
    private let id = UUID()
    private let createdAt = Date()
    private let queue = RecordingHistory.queue
    private var chunks: [Data] = []
    private var byteCount = 0
    private var closed = false
    private var audioError: String?
    // Capture is capped at five minutes; leave a little headroom for stopping.
    private static let maxBytes = 24_000 * 2 * 310

    public init(directory: URL = RecordingHistory.directory) {
        folder = RecordingFolder(directory.appendingPathComponent(id.uuidString, isDirectory: true))
    }

    public func append(_ pcm: Data) {
        queue.async { [self] in
            guard !closed, audioError == nil else { return }
            guard byteCount + pcm.count <= Self.maxBytes else {
                audioError = "Audio exceeded the recording limit and was not saved."
                chunks.removeAll(); byteCount = 0; return
            }
            chunks.append(pcm); byteCount += pcm.count
        }
    }

    public func discard() {
        queue.async { [self] in closed = true; chunks.removeAll(); byteCount = 0 }
    }

    public func save(mode: VoiceMode, rawTranscript: String, result: TextResult?, error: String? = nil,
                     completion: @escaping @Sendable (Result<HistoryEntry?, Error>) -> Void) {
        RecordingHistory.pendingSaves.enter()
        queue.async { [self] in
            defer { RecordingHistory.pendingSaves.leave(); chunks.removeAll(); byteCount = 0 }
            guard !closed else { completion(.success(nil)); return }
            closed = true
            guard byteCount > 0 || !rawTranscript.isEmpty || result != nil else { completion(.success(nil)); return }
            do {
                try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try folder.identify()
                var audioFilename: String?
                if byteCount > 0 {
                    do {
                        let audioURL = folder.url.appendingPathComponent("audio.wav")
                        try waveFile().write(to: audioURL, options: .atomic)
                        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: audioURL.path)
                        audioFilename = "audio.wav"
                    } catch { audioError = "Audio could not be saved: \(error.localizedDescription)" }
                }
                let entry = HistoryEntry(folder: folder, recordingID: id, createdAt: createdAt, mode: mode, rawTranscript: rawTranscript,
                                         correctedText: result?.text, audioFilename: audioFilename, audioError: audioError,
                                         processingError: error, sources: result?.sources ?? [], note: result?.note)
                try RecordingHistory.write(entry)
                completion(.success(entry))
            } catch { completion(.failure(error)) }
        }
    }

    /// Graceful termination waits asynchronously for writes already enqueued.
    public static func whenSaved(_ completion: @escaping @Sendable () -> Void) {
        RecordingHistory.pendingSaves.notify(queue: .main, execute: completion)
    }

    private func waveFile() -> Data {
        var data = Data()
        data.reserveCapacity(44 + byteCount)
        func text(_ value: String) { data.append(contentsOf: value.utf8) }
        func number<T: FixedWidthInteger>(_ value: T) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
        }
        text("RIFF"); number(UInt32(36 + byteCount)); text("WAVEfmt ")
        number(UInt32(16)); number(UInt16(1)); number(UInt16(1))
        number(UInt32(24_000)); number(UInt32(48_000)); number(UInt16(2)); number(UInt16(16))
        text("data"); number(UInt32(byteCount))
        for chunk in chunks { data.append(chunk) }
        return data
    }
}
