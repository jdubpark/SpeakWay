import Foundation

/// Frames SSE bytes before decoding JSON, including split UTF-8 and CRLF lines.
/// Partial text is only a preview; the terminal response owns text, citations and usage.
public struct ResponseStream {
    public enum Event { case preview(String), response(Data) }
    private var line = Data()
    private var dataLines: [String] = []
    private var eventBytes = 0
    private var skipLF = false
    private var parts: [Int: [Int: String]] = [:]
    private var textBytes = 0
    private let limit = 2 * 1024 * 1024
    public init() {}

    public mutating func consume(_ byte: UInt8) throws -> Event? {
        if skipLF { skipLF = false; if byte == 10 { return nil } }
        if byte == 13 || byte == 10 {
            skipLF = byte == 13
            guard let value = String(data: line, encoding: .utf8) else { throw unreadable }
            line.removeAll(keepingCapacity: true)
            if value.isEmpty {
                let payload = dataLines.joined(separator: "\n")
                dataLines.removeAll(keepingCapacity: true); eventBytes = 0
                return try decode(payload)
            }
            if value.hasPrefix("data:") {
                var value = String(value.dropFirst(5))
                if value.first == " " { value.removeFirst() }
                eventBytes += value.utf8.count
                guard eventBytes <= limit else { throw unreadable }
                dataLines.append(value)
            }
            return nil
        }
        guard line.count < limit else { throw unreadable }
        line.append(byte)
        return nil
    }

    private var unreadable: SpeakWayError { .providerUnavailable("OpenAI returned an unreadable response stream. Your transcript is still available.") }

    private mutating func decode(_ payload: String) throws -> Event? {
        guard !payload.isEmpty, payload != "[DONE]" else { return nil }
        guard let object = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
              let type = object["type"] as? String else { throw unreadable }
        switch type {
        case "response.completed", "response.incomplete", "response.failed":
            guard let response = object["response"] as? [String: Any] else { throw unreadable }
            return .response(try JSONSerialization.data(withJSONObject: response))
        case "error":
            // Provider errors can echo user content. Keep the UI error generic; only the code is shown.
            throw ProviderWire.openAIFailure(code: object["code"] as? String, context: "OpenAI interrupted the response.")
        case "response.output_text.delta", "response.output_text.done":
            guard let output = object["output_index"] as? Int, output >= 0,
                  let content = object["content_index"] as? Int, content >= 0,
                  let text = object[type.hasSuffix(".delta") ? "delta" : "text"] as? String else { throw unreadable }
            let old = parts[output]?[content] ?? ""
            let next = type.hasSuffix(".delta") ? old + text : text
            textBytes += next.utf8.count - old.utf8.count
            guard textBytes <= limit else { throw unreadable }
            parts[output, default: [:]][content] = next
            let preview = parts.keys.sorted().flatMap { output in
                parts[output]!.keys.sorted().map { parts[output]![$0]! }
            }.joined(separator: "\n\n")
            return .preview(preview)
        default: return nil // Tool events, reasoning, and refusals are never preview text.
        }
    }
}
