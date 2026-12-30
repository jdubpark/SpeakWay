import Foundation

public enum PCMAppendResult: Equatable {
    case appended
    case limitReached
    case overflow
    case closed
}

/// The captured audio of one turn, on this Mac only. No network object owns it, so it survives any failed attempt.
/// It allocates its storage before capture starts. Appends copy the small audio callback
/// payload into that storage without growing Data.
public final class PCMRecording: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Data
    private var byteCount = 0
    private var closed = false
    private var overflowed = false
    private var mayHoldPlayback = true

    let maxBytes: Int

    /// The default holds the longest turn, with ten seconds to spare.
    public init(maxBytes: Int = VoiceProfile.sampleRate * 2 * 310) {
        precondition(maxBytes > 0 && maxBytes.isMultiple(of: 2))
        self.maxBytes = maxBytes
        storage = Data(count: maxBytes)
    }

    /// Speaker playback may have reached the microphone. True until a check of the output says otherwise.
    public var playbackMayLeak: Bool {
        get { lock.withLock { mayHoldPlayback } }
        set { lock.withLock { mayHoldPlayback = newValue } }
    }

    @discardableResult
    public func append(_ bytes: UnsafeRawBufferPointer, truncateAtLimit: Bool = false) -> PCMAppendResult {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return .closed }
        guard !overflowed else { return .overflow }
        guard !bytes.isEmpty else { return .appended }

        let remaining = maxBytes - byteCount
        if bytes.count > remaining && !truncateAtLimit {
            overflowed = true
            return .overflow
        }
        let count = min(bytes.count, remaining)
        guard count > 0 else { return .limitReached }
        storage.withUnsafeMutableBytes { destination in
            guard let destinationBase = destination.baseAddress, let sourceBase = bytes.baseAddress else { return }
            destinationBase.advanced(by: byteCount).copyMemory(from: sourceBase, byteCount: count)
        }
        byteCount += count
        if byteCount == maxBytes { return .limitReached }
        return .appended
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return byteCount
    }

    public func snapshot() throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { throw CancellationError() }
        guard !overflowed else {
            throw SpeakWayError.message("Recording exceeded the 310-second audio limit. Try a shorter recording.")
        }
        guard byteCount > 0 else { throw SpeakWayError.message("No microphone audio was captured. Check your microphone and try again.") }
        return Data(storage.prefix(byteCount))
    }

    public func discard() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        storage.resetBytes(in: 0..<byteCount)
        storage = Data()
        byteCount = 0
        overflowed = false
    }
}
