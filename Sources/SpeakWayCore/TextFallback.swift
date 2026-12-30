import Foundation

/// Retries a failed OpenAI text request with DeepSeek V4.1 Flash when OpenAI is unavailable.
/// Only transient failures retry: capacity and server errors, transport failures, broken
/// streams, or no accepted request within the start budget. Key, model, and content errors
/// surface unchanged so the user can fix them instead of silently using another provider.
public enum TextFallback {
    /// DeepSeek's alias for its current Flash model (V4.1 Flash). Chosen over Muse Spark 1.3
    /// for a first token near one second instead of tens of seconds.
    public static let model = "deepseek-flash"
    public static let title = "DeepSeek V4.1 Flash"
    public static let url = URL(string: "https://api.deepseek.com/chat/completions")!
    public static let defaultStartBudget: Duration = .seconds(5)

    public static func shouldRetry(after error: Error) -> Bool {
        if error is CancellationError { return false }
        if case SpeakWayError.providerUnavailable = error { return true }
        if let urlError = error as? URLError { return urlError.code != .cancelled }
        return false
    }

    /// Runs `primary`; on a retryable failure runs `fallback` and labels its result with the
    /// primary failure followed by `note`, so a quota or outage message is never hidden.
    @MainActor public static func run(startBudget: Duration = defaultStartBudget, provider: String = "OpenAI", note: String,
                                      onFallback: @escaping @MainActor () -> Void = {},
                                      primary: @escaping @MainActor (_ started: @escaping @MainActor () -> Void) async throws -> TextResult,
                                      fallback: (@MainActor () async throws -> TextResult)?) async throws -> TextResult {
        // Nothing can replace OpenAI without a fallback, so only the turn's own time limit applies.
        guard let fallback else { return try await primary({}) }
        let failure: Error
        do { return try await withStartBudget(startBudget, provider: provider, operation: primary) }
        catch { failure = error }
        guard shouldRetry(after: failure) else { throw failure }
        try Task.checkCancellation()
        onFallback()
        do {
            var result = try await fallback()
            result.note = "\(failure.localizedDescription) \(note)"
            return result
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw SpeakWayError.message("\(failure.localizedDescription) \(title) also failed: \(error.localizedDescription)")
        }
    }

    /// Cancels `operation` unless it reports `started()` within `budget`. A started request
    /// may take as long as the turn allows; only a provider that never answers is replaced.
    @MainActor static func withStartBudget<T: Sendable>(_ budget: Duration, provider: String,
                                                         operation: @escaping @MainActor (_ started: @escaping @MainActor () -> Void) async throws -> T) async throws -> T {
        let state = StartState()
        let work = Task { @MainActor in try await operation { state.started = true } }
        let timer = Task { @MainActor in
            try? await Task.sleep(for: budget)
            guard !Task.isCancelled, !state.started else { return }
            state.stalled = true; work.cancel()
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            do { return try await work.value }
            catch {
                if state.stalled, !Task.isCancelled {
                    throw SpeakWayError.providerUnavailable("\(provider) did not accept the request within \(Int(budget.components.seconds)) seconds.")
                }
                throw error
            }
        } onCancel: { work.cancel() }
    }
}

@MainActor private final class StartState { var started = false; var stalled = false }
