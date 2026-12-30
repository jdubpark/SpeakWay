import Foundation
import Combine

/// Billing metadata is independent of optional audio/transcript history.
@MainActor public final class UsageStore: ObservableObject {
    @Published public private(set) var records: [UsageRecord] = []
    @Published public private(set) var error: String?
    private let directory: URL?
    private let queue = DispatchQueue(label: "com.speakway.api-usage", qos: .utility)
    private let pendingWrites = DispatchGroup()
    public nonisolated static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SpeakWay/Usage", isDirectory: true)
    }

    /// A nil directory provides an in-memory ledger for native previews.
    public init(directory: URL? = UsageStore.directory) {
        self.directory = directory
        guard let directory, FileManager.default.fileExists(atPath: directory.path) else { return }
        do {
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            for file in files where file.pathExtension == "json" {
                do {
                    var record = try JSONDecoder().decode(UsageRecord.self, from: Data(contentsOf: file))
                    guard file.lastPathComponent == record.id.uuidString + ".json" else { throw CocoaError(.fileReadCorruptFile) }
                    record.interrupt() // A process exit may leave a request without its receipt.
                    records.append(record)
                } catch { self.error = "Some saved usage could not be read. Totals are incomplete; existing files were preserved." }
            }
            records.sort { $0.createdAt > $1.createdAt }
        } catch { self.error = "Saved usage could not be read. Totals are incomplete; existing files were preserved." }
    }

    public func record(_ record: UsageRecord) {
        if let index = records.firstIndex(where: { $0.id == record.id }) { records[index] = record }
        else { records.insert(record, at: 0) }
        guard let directory else { return }
        let group = pendingWrites
        group.enter()
        queue.async { [weak self] in
            defer { group.leave() }
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let url = directory.appendingPathComponent(record.id.uuidString + ".json")
                try JSONEncoder().encode(record).write(to: url, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            } catch {
                Task { @MainActor [weak self] in self?.error = "Usage could not be saved. The current totals may be lost after quitting." }
            }
        }
    }

    public func whenSaved(_ completion: @escaping @Sendable () -> Void) {
        pendingWrites.notify(queue: .main, execute: completion)
    }

    public func flush() async {
        await withCheckedContinuation { continuation in whenSaved { continuation.resume() } }
    }
}

/// Owns one speech receipt even when finalization, failure, and cancel overlap.
@MainActor public final class SpeechUsageMeter {
    private let store: UsageStore
    private var record: UsageRecord
    private var sentBytes = 0
    private var started = false
    private var finished = false
    public init(store: UsageStore, mode: VoiceMode, model: String) {
        self.store = store; record = UsageRecord(mode: mode, kind: .speech, model: model)
    }
    public func willSendAudio() {
        // Persist an unknown receipt before the first network send. A failed or
        // cancelled send can still reach the provider without an acknowledgement.
        guard !started else { return }
        started = true
        store.record(record)
    }
    public func didSendAudio(bytes: Int) {
        sentBytes += max(0, bytes)
        if finished { finish(providerSeconds: nil, completed: false) }
    }
    /// OpenAI refused the audio, so the request costs nothing.
    public func reject() {
        guard started, !finished else { return }
        finished = true
        record.rejected()
        store.record(record)
    }
    public func finish(providerSeconds: Double?, completed: Bool) {
        guard started else { return }
        if record.state == .completed { return }
        finished = true
        record.finishSpeech(sentBytes: sentBytes, providerSeconds: providerSeconds, completed: completed)
        store.record(record)
    }
}
