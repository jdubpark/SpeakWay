import Foundation

/// One ephemeral session retains connection pooling across turns without disk caches.
public final class TextHTTPClient {
    private let session: URLSession
    public init(session: URLSession = URLSession(configuration: .ephemeral)) { self.session = session }
    deinit { session.invalidateAndCancel() }

    public func post(url: URL, body: [String: Any], provider: String, headers: [String: String] = [:],
                     streaming: Bool = false,
                     onStart: @escaping @MainActor () -> Void = {},
                     onRejected: @escaping @MainActor () -> Void = {},
                     onPreview: @escaping @MainActor (String) -> Void = { _ in },
                     onResponse: @escaping @MainActor (Data) -> Void = { _ in }) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"; request.timeoutInterval = 90
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if streaming { request.setValue("text/event-stream", forHTTPHeaderField: "Accept") }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        if !streaming {
            let (data, response) = try await session.data(for: request)
            await onResponse(data)
            if Self.rejected(response) { await onRejected() }
            try Task.checkCancellation()
            try validate(response, provider: provider)
            await onStart()
            return data
        }
        let (bytes, response) = try await session.bytes(for: request)
        // Cancel only this request, including when returning before the SSE socket closes.
        defer { bytes.task.cancel() }
        if Self.rejected(response) { await onRejected() }
        try validate(response, provider: provider)
        guard response.mimeType?.lowercased() == "text/event-stream" else {
            throw SpeakWayError.providerUnavailable("OpenAI did not return a response stream. Your transcript is still available.")
        }
        await onStart()
        return try await withTaskCancellationHandler {
            var stream = ResponseStream()
            for try await byte in bytes {
                try Task.checkCancellation()
                guard let event = try stream.consume(byte) else { continue }
                switch event {
                case .preview(let text): await onPreview(text)
                case .response(let data):
                    // Even failed/incomplete responses may be billed. Save their receipt
                    // before cancellation and final-output validation fence delivery.
                    await onResponse(data)
                    try Task.checkCancellation()
                    return data
                }
            }
            throw SpeakWayError.providerUnavailable("OpenAI disconnected before finishing. Your transcript is still available; try again.")
        } onCancel: {
            bytes.task.cancel()
        }
    }

    /// An HTTP 4xx answer means the provider did no work. A 5xx or a lost connection leaves that unknown.
    private static func rejected(_ response: URLResponse) -> Bool {
        (response as? HTTPURLResponse).map { (400..<500).contains($0.statusCode) } ?? false
    }

    private func validate(_ response: URLResponse, provider: String) throws {
        guard let response = response as? HTTPURLResponse else { throw SpeakWayError.message("The AI service returned an invalid response.") }
        let code = response.statusCode
        guard (200..<300).contains(code) else {
            let recovery: String
            switch code {
            case 401, 403: recovery = "Check your API key and model access in Settings."
            case 402: recovery = "Check the account balance or billing."
            case 404: recovery = "Check the model name in Settings and whether it is available."
            case 429: recovery = "Your rate limit or API quota was reached. Check billing or try later."
            default: recovery = "Try again after checking the service and connection."
            }
            let text = "\(provider) returned HTTP \(code). \(recovery)"
            // Capacity, conflict, and server errors may clear on another provider; key and model errors will not.
            if [408, 409, 425, 429].contains(code) || code >= 500 { throw SpeakWayError.providerUnavailable(text) }
            throw SpeakWayError.message(text)
        }
    }
}
