import Foundation
import Network
import Testing
@testable import SpeakWayCore

/// A real loopback HTTP/1.1 peer: tests exercise URLSession buffering, cancellation,
/// connection reuse, and request bodies instead of emulating the client transport.
@MainActor final class HTTPFixture {
    let listener: NWListener
    var connections: [NWConnection] = []
    var requests: [String] = []
    var handler: ((NWConnection, String) -> Void)?
    private let queue = DispatchQueue(label: "SpeakWay.http-fixture")
    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }
    func start() async throws -> URL {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    switch state {
                    case .ready: self?.listener.stateUpdateHandler = nil; continuation.resume()
                    case .failed(let error): self?.listener.stateUpdateHandler = nil; continuation.resume(throwing: error)
                    default: break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in
                    guard let self else { connection.cancel(); return }
                    self.connections.append(connection)
                    connection.start(queue: self.queue)
                    self.receive(connection, accumulated: Data())
                }
            }
            listener.start(queue: queue)
        }
        return URL(string: "http://127.0.0.1:\(listener.port!.rawValue)/responses")!
    }
    func stop() { listener.cancel(); connections.forEach { $0.cancel() } }
    private func receive(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            Task { @MainActor in
                guard let self else { return }
                var buffer = accumulated
                if let data { buffer.append(data) }
                if let boundary = buffer.range(of: Data("\r\n\r\n".utf8)) {
                    let header = String(decoding: buffer[..<boundary.upperBound], as: UTF8.self)
                    let length = header.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                        .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
                    let end = boundary.upperBound + length
                    if buffer.count >= end {
                        let request = String(decoding: buffer.prefix(end), as: UTF8.self)
                        self.requests.append(request); self.handler?(connection, request)
                        buffer = Data(buffer.dropFirst(end))
                    }
                }
                if !complete && error == nil { self.receive(connection, accumulated: buffer) }
            }
        }
    }
    static func send(_ data: String, on connection: NWConnection) {
        connection.send(content: Data(data.utf8), completion: .contentProcessed { _ in })
    }
    static func headers(length: Int, mime: String = "text/event-stream", status: Int = 200) -> String {
        "HTTP/1.1 \(status) OK\r\nContent-Type: \(mime)\r\nContent-Length: \(length)\r\nConnection: keep-alive\r\n\r\n"
    }
}

@Test @MainActor func streamingHTTPShowsTextBeforeCompletionAndReusesTheConnection() async throws {
    let server = try HTTPFixture(); let url = try await server.start(); defer { server.stop() }
    let client = TextHTTPClient()
    let delta = "data: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"content_index\":0,\"delta\":\"수요일\"}\n\n"
    let completed = "data: {\"type\":\"response.completed\",\"response\":{\"model\":\"gpt-6-luna\",\"status\":\"completed\",\"usage\":{\"input_tokens\":100,\"output_tokens\":10},\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"수요일.\"}]}]}}\n\n"
    var peer: NWConnection?
    server.handler = { connection, _ in
        peer = connection
        HTTPFixture.send(HTTPFixture.headers(length: delta.utf8.count + completed.utf8.count) + delta, on: connection)
    }
    for n in 1...2 {
        var receipt = UsageRecord(mode: .dictate, kind: .text, model: "gpt-6-luna")
        var previews: [String] = []
        let data = try await client.post(url: url, body: ["stream": true, "turn": n], provider: "OpenAI",
                                        headers: ["Authorization": "Bearer fixture-\(n)"], streaming: true,
                                        onPreview: { text in
            #expect(receipt.state == .pending)
            previews.append(text)
            if let peer { HTTPFixture.send(completed, on: peer) }
        }, onResponse: { receipt.receiveResponse($0) })
        #expect(previews == ["수요일"])
        #expect(try ProviderWire.decodeResponse(data).text == "수요일.")
        #expect(receipt.state == .completed && receipt.tokens?.output == 10)
    }
    #expect(server.requests.count == 2)
    #expect(server.connections.count == 1)
    #expect(server.requests[0].contains("Bearer fixture-1"))
    #expect(server.requests[1].contains("Bearer fixture-2") && !server.requests[1].contains("Bearer fixture-1"))
}

@Test @MainActor func incompleteStreamsKeepUsageButDisconnectsAndErrorsNeverReturnFinalText() async throws {
    let server = try HTTPFixture(); let url = try await server.start(); defer { server.stop() }
    let client = TextHTTPClient()
    for status in ["incomplete", "failed", "disconnect", "error", "http-error"] {
        let event: String
        if status == "disconnect" { event = "data: [DONE]\n\n" }
        else if status == "error" { event = "data: {\"type\":\"error\",\"message\":\"PRIVATE CONTENT\"}\n\n" }
        else if status == "http-error" { event = "PRIVATE CONTENT" }
        else { event = "data: {\"type\":\"response.\(status)\",\"response\":{\"model\":\"gpt-6-luna\",\"status\":\"\(status)\",\"usage\":{\"input_tokens\":100,\"output_tokens\":10},\"output\":[]}}\n\n" }
        server.handler = { connection, _ in
            HTTPFixture.send(HTTPFixture.headers(length: event.utf8.count, status: status == "http-error" ? 429 : 200) + event, on: connection)
        }
        var receipt = UsageRecord(mode: .dictate, kind: .text, model: "gpt-6-luna")
        do {
            let data = try await client.post(url: url, body: ["stream": true], provider: "OpenAI", streaming: true,
                                            onResponse: { receipt.receiveResponse($0) })
            #expect(status == "incomplete" || status == "failed")
            #expect(receipt.state == .interrupted && receipt.tokens?.output == 10)
            #expect(throws: (any Error).self) { try ProviderWire.decodeResponse(data) }
        } catch {
            #expect(["disconnect", "error", "http-error"].contains(status))
            #expect(!error.localizedDescription.contains("PRIVATE CONTENT"))
            #expect(receipt.tokens == nil)
        }
    }
}

@Test @MainActor func cancellingAStalledStreamDoesNotInvalidateTheSharedClient() async throws {
    let server = try HTTPFixture(); let url = try await server.start(); defer { server.stop() }
    let client = TextHTTPClient()
    let delta = "data: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"content_index\":0,\"delta\":\"Draft\"}\n\n"
    server.handler = { connection, _ in HTTPFixture.send(HTTPFixture.headers(length: 10000) + delta, on: connection) }
    var preview = false
    let task = Task { try await client.post(url: url, body: ["stream": true], provider: "OpenAI", streaming: true, onPreview: { _ in preview = true }) }
    try await eventually { preview }
    task.cancel()
    do { _ = try await task.value; Issue.record("Cancelled stream returned a final response") } catch {}
    server.handler = { connection, _ in HTTPFixture.send(HTTPFixture.headers(length: 2, mime: "application/json") + "{}", on: connection) }
    let data = try await client.post(url: url, body: [:], provider: "OpenAI")
    #expect(data == Data("{}".utf8))
}

@Test @MainActor func capacityAndServerErrorsAreRetryableButConfigurationErrorsAreNot() async throws {
    let server = try HTTPFixture(); let url = try await server.start(); defer { server.stop() }
    let client = TextHTTPClient()
    for status in [429, 503, 401, 404] {
        server.handler = { connection, _ in
            HTTPFixture.send(HTTPFixture.headers(length: 2, mime: "application/json", status: status) + "{}", on: connection)
        }
        var started = false
        var receipt = UsageRecord(mode: .dictate, kind: .text, model: "gpt-6-luna")
        do {
            _ = try await client.post(url: url, body: [:], provider: "OpenAI", streaming: status != 401, onStart: { started = true },
                                      onRejected: { receipt.rejected() })
            Issue.record("HTTP \(status) returned data")
        } catch {
            #expect(TextFallback.shouldRetry(after: error) == (status == 429 || status == 503), "HTTP \(status)")
            #expect(error.localizedDescription.contains("HTTP \(status)"))
        }
        #expect(!started)
        // A refused request is free. A server error may have been billed, so its cost stays unknown.
        #expect(receipt.hasUnknownCost == (status == 503), "HTTP \(status)")
    }
    server.handler = { connection, _ in HTTPFixture.send(HTTPFixture.headers(length: 2, mime: "application/json") + "{}", on: connection) }
    var started = false
    _ = try await client.post(url: url, body: [:], provider: "OpenAI", onStart: { started = true })
    #expect(started)
}

@Test @MainActor func stalledOpenAIConnectionFallsBackToDeepSeekOverTheRealTransport() async throws {
    let server = try HTTPFixture(); let url = try await server.start(); defer { server.stop() }
    let client = TextHTTPClient()
    let answer = "{\"model\":\"deepseek-flash\",\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":\"Wednesday.\"}}],\"usage\":{\"prompt_tokens\":50,\"completion_tokens\":5}}"
    var stalled: NWConnection?
    server.handler = { connection, request in
        // OpenAI accepts the connection but never answers; DeepSeek answers at once.
        if request.contains("Bearer openai-key") { stalled = connection; return }
        HTTPFixture.send(HTTPFixture.headers(length: answer.utf8.count, mime: "application/json") + answer, on: connection)
    }
    var previews = 0
    var openAIReceipt = UsageRecord(mode: .dictate, kind: .text, model: "gpt-6-luna")
    var deepSeekReceipt = UsageRecord(mode: .dictate, kind: .text, model: TextFallback.model)
    let result = try await TextFallback.run(startBudget: .milliseconds(100), note: "DeepSeek instead.", primary: { started in
        defer { openAIReceipt.interrupt() }
        let data = try await client.post(url: url, body: ["stream": true], provider: "OpenAI", headers: ["Authorization": "Bearer openai-key"],
                                         streaming: true, onStart: started, onPreview: { _ in previews += 1 }, onResponse: { openAIReceipt.receiveResponse($0) })
        return try ProviderWire.decodeResponse(data)
    }, fallback: {
        let data = try await client.post(url: url, body: ["stream": false], provider: "DeepSeek", headers: ["Authorization": "Bearer deepseek-key"],
                                         onResponse: { deepSeekReceipt.receiveResponse($0) })
        return try ProviderWire.decodeDeepSeek(data)
    })
    #expect(result.text == "Wednesday." && result.note?.hasSuffix("DeepSeek instead.") == true && previews == 0)
    #expect(openAIReceipt.state == .interrupted && openAIReceipt.tokens == nil)
    #expect(deepSeekReceipt.state == .completed && deepSeekReceipt.tokens?.output == 5)
    #expect(server.requests.count == 2 && !server.requests[1].contains("openai-key"))
    #expect(stalled != nil)
}
