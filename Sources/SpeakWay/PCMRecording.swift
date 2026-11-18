import Foundation
import SpeakWayCore

enum PCMAppendResult: Equatable {
    case appended
    case limitReached
    case overflow
    case closed
}

/// A bounded PCM sink that allocates its storage before capture starts. Appends
/// copy the small audio callback payload into that storage without growing Data.
final class PCMRecording: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Data
    private var byteCount = 0
    private var closed = false
    private var overflowed = false

    let maxBytes: Int

    init(maxBytes: Int) {
        precondition(maxBytes > 0 && maxBytes.isMultiple(of: 2))
        self.maxBytes = maxBytes
        storage = Data(count: maxBytes)
    }

    @discardableResult
    func append(_ bytes: UnsafeRawBufferPointer, truncateAtLimit: Bool = false) -> PCMAppendResult {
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

    func snapshot() throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { throw CancellationError() }
        guard !overflowed else {
            throw SpeakWayError.message("Recording exceeded the 310-second audio limit. Try a shorter recording.")
        }
        guard byteCount > 0 else { throw SpeakWayError.message("No microphone audio was captured. Check your microphone and try again.") }
        return Data(storage.prefix(byteCount))
    }

    func discard() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        _ = storage.withUnsafeMutableBytes { bytes in
            bytes.initializeMemory(as: UInt8.self, repeating: 0)
        }
        byteCount = 0
        overflowed = false
    }
}
