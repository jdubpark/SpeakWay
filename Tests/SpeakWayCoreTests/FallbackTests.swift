import Foundation
import Testing
@testable import SpeakWayCore

@Test func onlyTransientProviderFailuresJustifyTheFallback() {
    #expect(TextFallback.shouldRetry(after: SpeakWayError.providerUnavailable("OpenAI returned HTTP 429.")))
    #expect(TextFallback.shouldRetry(after: URLError(.cannotConnectToHost)))
    #expect(TextFallback.shouldRetry(after: URLError(.timedOut)))
    #expect(!TextFallback.shouldRetry(after: URLError(.cancelled)))
    #expect(!TextFallback.shouldRetry(after: SpeakWayError.message("OpenAI returned HTTP 401.")))
    #expect(!TextFallback.shouldRetry(after: CancellationError()))
}

@Test @MainActor func unavailableOpenAIFallsBackToDeepSeekAndLabelsTheResult() async throws {
    #expect(TextFallback.defaultStartBudget == .seconds(5))
    var fallbacks = 0; var switches = 0
    let result = try await TextFallback.run(note: "Fallback note", onFallback: { switches += 1; #expect(fallbacks == 0) }, primary: { started in
        started(); throw SpeakWayError.providerUnavailable("OpenAI returned HTTP 503.")
    }, fallback: { fallbacks += 1; return TextResult(text: "From DeepSeek") })
    #expect(result.text == "From DeepSeek" && fallbacks == 1 && switches == 1)
    #expect(result.note == "OpenAI returned HTTP 503. Fallback note")

    // Key and model configuration errors are the user's to fix; the fallback must not hide them.
    do {
        _ = try await TextFallback.run(note: "n", onFallback: { switches += 1 }, primary: { _ in throw SpeakWayError.message("OpenAI returned HTTP 401.") },
                                       fallback: { fallbacks += 1; return TextResult(text: "Unused") })
        Issue.record("Authentication failure was swallowed")
    } catch { #expect(error.localizedDescription == "OpenAI returned HTTP 401.") }
    #expect(fallbacks == 1 && switches == 1)

    // Without a DeepSeek key the original error is reported unchanged.
    do {
        _ = try await TextFallback.run(note: "n", primary: { _ in throw SpeakWayError.providerUnavailable("OpenAI returned HTTP 429.") }, fallback: nil)
        Issue.record("Missing fallback returned a result")
    } catch { #expect(error.localizedDescription == "OpenAI returned HTTP 429.") }

    // When both fail, the message names both so the user knows what to check.
    do {
        _ = try await TextFallback.run(note: "n", primary: { _ in throw SpeakWayError.providerUnavailable("OpenAI returned HTTP 429.") },
                                       fallback: { throw SpeakWayError.message("DeepSeek returned HTTP 402.") })
        Issue.record("Double failure returned a result")
    } catch {
        #expect(error.localizedDescription.contains("HTTP 429") && error.localizedDescription.contains("HTTP 402"))
    }
}

@Test @MainActor func openAIThatNeverStartsIsReplacedButAStartedRequestFinishes() async throws {
    var primaryCancelled = false
    let replaced = try await TextFallback.run(startBudget: .milliseconds(50), note: "n", primary: { _ in
        do { try await Task.sleep(for: .seconds(5)) } catch { primaryCancelled = true; throw error }
        return TextResult(text: "Too late")
    }, fallback: { TextResult(text: "Fallback") })
    #expect(replaced.text == "Fallback" && primaryCancelled)
    #expect(replaced.note?.hasPrefix("OpenAI did not accept the request within 0 seconds.") == true && replaced.note?.hasSuffix(" n") == true)

    let slowButStarted = try await TextFallback.run(startBudget: .milliseconds(50), note: "n", primary: { started in
        started(); try await Task.sleep(for: .milliseconds(150)); return TextResult(text: "OpenAI finished")
    }, fallback: { TextResult(text: "Unused") })
    #expect(slowButStarted.text == "OpenAI finished" && slowButStarted.note == nil)

    // Without a fallback there is nothing to switch to, so a slow start is allowed to finish.
    let slowWithoutFallback = try await TextFallback.run(startBudget: .milliseconds(50), note: "n", primary: { started in
        try await Task.sleep(for: .milliseconds(150)); started(); return TextResult(text: "OpenAI answered late")
    }, fallback: nil)
    #expect(slowWithoutFallback.text == "OpenAI answered late")

    // Cancelling the turn cancels the attempt and never reaches the fallback.
    var fallbacks = 0
    let task = Task { @MainActor in
        try await TextFallback.run(startBudget: .seconds(5), note: "n", primary: { _ in
            try await Task.sleep(for: .seconds(5)); return TextResult(text: "x")
        }, fallback: { fallbacks += 1; return TextResult(text: "y") })
    }
    try await Task.sleep(for: .milliseconds(20)); task.cancel()
    do { _ = try await task.value; Issue.record("Cancelled run returned a result") } catch {}
    #expect(fallbacks == 0)
}
