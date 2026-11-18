import Foundation

/// A recording's one-shot readiness/completion event. Resolving before waiting
/// is valid; failure, cancellation, and timeout each resume a waiter only once.
@MainActor public final class SpeechEvent {
    private var result: Result<Void, Error>?
    private var waiter: CheckedContinuation<Void, Error>?
    public init() {}

    public func resolve(_ result: Result<Void, Error>) {
        guard self.result == nil else { return }
        self.result = result
        let waiter = waiter; self.waiter = nil
        waiter?.resume(with: result)
    }

    public func wait(timeout: Duration, message: String) async throws {
        try Task.checkCancellation()
        if let result { return try result.get() }
        let timer = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            resolve(.failure(SpeakWayError.message(message)))
        }
        defer { timer.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else if let result { continuation.resume(with: result) }
                else { precondition(waiter == nil); waiter = continuation }
            }
        } onCancel: {
            Task { @MainActor in self.resolve(.failure(CancellationError())) }
        }
    }
}
