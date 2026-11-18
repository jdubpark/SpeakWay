import Foundation

public enum ProviderWire {
    public static func inklingBody(request: TextRequest, model: String) -> [String: Any] {
        var body: [String: Any] = ["model": model, "system": request.instructions, "max_tokens": 4096,
            "messages": [["role": "user", "content": request.input]]]
        if request.mode == .ask { body["output_config"] = ["effort": "low"] }
        else { body["thinking"] = ["type": "disabled"] }
        return body
    }

    public static func decodeInkling(_ data: Data) throws -> TextResult {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let reason = object["stop_reason"] as? String, ["end_turn", "stop_sequence"].contains(reason) else {
            throw SpeakWayError.message("Inkling did not return a complete answer. Try a shorter request or another model.")
        }
        let text = (object["content"] as? [[String: Any]] ?? []).compactMap { block -> String? in
            block["type"] as? String == "text" ? block["text"] as? String : nil
        }.joined(separator: "\n\n")
        guard !text.isEmpty else { throw SpeakWayError.message("Inkling returned no answer text.") }
        return TextResult(text: text)
    }
    public static func responseBody(request: TextRequest, model: String) -> [String: Any] {
        var body: [String: Any] = ["model": model, "instructions": request.instructions,
                                  "input": request.input, "store": false, "max_output_tokens": 4096, "stream": true]
        // Luna defaults to medium reasoning, which delays routine dictation cleanup.
        // Scope this to supported models so editable model names remain compatible.
        if request.mode == .dictate,
           model == "gpt-6-luna" || model.range(of: #"^gpt-6-luna-\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil {
            body["reasoning"] = ["effort": "none"]
        }
        if request.mode == .ask && request.webSearch {
            body["tools"] = [["type": "web_search"]]
            body["tool_choice"] = "auto"
        }
        return body
    }

    public static func decodeResponse(_ data: Data) throws -> TextResult {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SpeakWayError.message("OpenAI returned an unreadable response.")
        }
        let status = object["status"] as? String
        if status == "failed" {
            throw openAIFailure(code: (object["error"] as? [String: Any])?["code"] as? String, context: "OpenAI could not finish this response.")
        }
        guard status == "completed" else {
            throw SpeakWayError.message("The model did not finish its response. Your transcript is still available; try a shorter request.")
        }
        var texts: [String] = []; var sources: [SourceLink] = []
        for item in object["output"] as? [[String: Any]] ?? [] {
            guard item["type"] as? String == "message" else { continue }
            for content in item["content"] as? [[String: Any]] ?? [] {
                if let refusal = content["refusal"] as? String { throw SpeakWayError.message(refusal) }
                guard content["type"] as? String == "output_text", let text = content["text"] as? String else { continue }
                texts.append(text)
                for annotation in content["annotations"] as? [[String: Any]] ?? [] {
                    guard annotation["type"] as? String == "url_citation", let raw = annotation["url"] as? String,
                          let url = URL(string: raw), RichTextDocument.isWebURL(url), !sources.contains(where: { $0.url == url }) else { continue }
                    sources.append(SourceLink(title: annotation["title"] as? String ?? url.host ?? raw, url: url))
                }
            }
        }
        guard !texts.isEmpty else { throw SpeakWayError.message("The model returned no text.") }
        return TextResult(text: texts.joined(separator: "\n\n"), sources: sources)
    }

    /// Error codes that describe this request or account rather than OpenAI's availability.
    /// They are reported to the user instead of being retried on the fallback provider.
    static let nonRetryableOpenAICodes: Set<String> = ["invalid_prompt", "invalid_request_error", "invalid_api_key", "model_not_found", "content_filter", "unsupported_value", "unsupported_parameter"]

    public static func openAIFailure(code: String?, context: String) -> SpeakWayError {
        if let code, nonRetryableOpenAICodes.contains(code) {
            return .message("\(context) OpenAI rejected the request (\(code)). Your transcript is still available.")
        }
        let detail = code.map { " (\($0))" } ?? ""
        return .providerUnavailable("\(context)\(detail) Your transcript is still available; try again.")
    }

    /// OpenAI-compatible chat completion for the DeepSeek fallback. Thinking is on by default
    /// there and would add seconds before the first token, so it is disabled explicitly.
    public static func deepSeekBody(request: TextRequest, model: String) -> [String: Any] {
        ["model": model, "stream": false, "max_tokens": 4096, "thinking": ["type": "disabled"],
         "messages": [["role": "system", "content": request.instructions], ["role": "user", "content": request.input]]]
    }

    public static func decodeDeepSeek(_ data: Data) throws -> TextResult {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choice = (object["choices"] as? [[String: Any]])?.first else {
            throw SpeakWayError.providerUnavailable("DeepSeek returned an unreadable response.")
        }
        guard choice["finish_reason"] as? String == "stop" else {
            throw SpeakWayError.message("DeepSeek did not finish its response. Try a shorter request.")
        }
        guard let message = choice["message"] as? [String: Any], let text = message["content"] as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SpeakWayError.message("DeepSeek returned no text.")
        }
        return TextResult(text: text)
    }

    public static func transcriptionConfiguration(model: String, locale: String) -> [String: Any] {
        var transcription: [String: Any] = ["model": model]
        let languages = locale == "ko-en" ? ["ko", "en"] : locale == "auto" ? [] : [String(locale.prefix(2))]
        if model == "gpt-live-transcribe" || model == "gpt-transcribe" {
            if !languages.isEmpty { transcription["languages"] = languages }
        } else if languages.count == 1 {
            transcription["language"] = languages[0]
        } // Older speech models auto-detect when more than one language is expected.
        if model == "gpt-live-transcribe" {
            transcription["delay"] = "low"
        }
        return ["type": "session.update", "session": ["type": "transcription", "audio": ["input": [
            "format": ["type": "audio/pcm", "rate": 24000], "transcription": transcription, "turn_detection": NSNull()
        ]]]]
    }
}

public struct CartesiaTranscript {
    public private(set) var text = ""
    public private(set) var completed = false
    private var committedText = ""
    public init() {}
    public mutating func consume(_ event: [String: Any]) throws {
        switch event["type"] as? String {
        case "error": throw SpeakWayError.message("Cartesia could not transcribe this recording. Check your API key, model and language in Settings.")
        case "transcript":
            let chunk = event["text"] as? String ?? ""
            if event["is_final"] as? Bool == true { committedText += chunk; text = committedText }
            else { text = committedText + chunk }
        case "flush_done": completed = true; text = committedText
        default: break
        }
    }
}

/// One manually committed turn per connection. Finals replace deltas, never append to them.
public struct RealtimeTranscript {
    public private(set) var text = ""
    public private(set) var committedID: String?
    public private(set) var completed = false
    public private(set) var audioSeconds: Double?
    private var finals: [String: String] = [:]
    private var durations: [String: Double] = [:]
    private var deltas: [String: String] = [:]
    public init() {}
    public mutating func consume(_ event: [String: Any]) throws {
        let type = event["type"] as? String ?? ""
        if type == "error" || type == "conversation.item.input_audio_transcription.failed" {
            let error = event["error"] as? [String: Any]
            throw SpeakWayError.message(error?["message"] as? String ?? "Live transcription failed. Try recording again.")
        }
        if type == "input_audio_buffer.committed" { committedID = event["item_id"] as? String }
        if let id = event["item_id"] as? String {
            if type == "conversation.item.input_audio_transcription.delta" {
                deltas[id, default: ""] += event["delta"] as? String ?? ""
                if committedID == nil || committedID == id { text = deltas[id] ?? "" }
            } else if type == "conversation.item.input_audio_transcription.completed" {
                finals[id] = event["transcript"] as? String ?? ""
                if let usage = event["usage"] as? [String: Any], usage["type"] as? String == "duration",
                   let seconds = usage["seconds"] as? Double, seconds.isFinite, seconds >= 0 {
                    durations[id] = seconds
                }
            }
        }
        if let id = committedID, let final = finals[id] {
            text = final; completed = true; audioSeconds = durations[id]
        }
    }
}
