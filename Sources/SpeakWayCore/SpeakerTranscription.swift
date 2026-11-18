import CoreFoundation
import Foundation

/// Builds a diarized request and accepts only explicitly reference-matched speech.
public enum SpeakerTranscription {
    /// OpenAI documents this deprecated model for retirement on 2027-02-26.
    /// Never fall back to unfiltered transcription if it becomes unavailable.
    public static let model = "gpt-4o-transcribe-diarize"
    public static let retirementDateISO8601 = "2027-02-26"
    public static let speakerName = "me"
    public static let endpoint = URL(string: "https://api.openai.com/v1/audio/transcriptions")!
    private static let maxPCMBytes = 24_000 * 2 * 310
    private static let maxFileBytes = 25_000_000

    public struct Result: Equatable, Sendable {
        public let text: String
        public let audioSeconds: Double?
    }

    public static func makeRequest(pcm: Data, profile: VoiceProfile, key: String, locale: String) throws -> URLRequest {
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { throw SpeakWayError.message("Add your OpenAI API key in Settings.") }
        guard !pcm.isEmpty, pcm.count.isMultiple(of: 2), pcm.count <= maxPCMBytes else {
            throw SpeakWayError.message("Recording must be non-empty 24 kHz mono audio and no longer than 310 seconds.")
        }
        let wav = try PCM24KMonoWAV.data(from: pcm)
        guard wav.count <= maxFileBytes else { throw SpeakWayError.message("This recording exceeds OpenAI’s 25 MB file limit.") }

        let boundary = "SpeakWay-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8)
        }
        field("model", model)
        field("response_format", "diarized_json")
        field("chunking_strategy", "auto")
        field("known_speaker_names[]", speakerName)
        field("known_speaker_references[]", "data:audio/wav;base64,\(profile.wavData.base64EncodedString())")
        if let language = languageCode(for: locale) { field("language", language) }
        body.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"recording.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8)
        body.append(wav)
        body.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    public static func decodeResponse(_ data: Data) throws -> Result {
        guard let object = try? JSONSerialization.jsonObject(with: data), let root = object as? [String: Any],
              let rawSegments = root["segments"] as? [[String: Any]] else {
            throw malformedResponse()
        }
        let duration: Double?
        if let rawDuration = root["duration"] {
            guard let parsed = number(rawDuration), parsed.isFinite, parsed > 0 else { throw malformedResponse() }
            duration = parsed
        } else { duration = nil }

        var segments: [Segment] = []
        var lastStart = -Double.infinity
        for raw in rawSegments {
            guard let speaker = raw["speaker"] as? String, !speaker.isEmpty,
                  let text = raw["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let start = number(raw["start"]), let end = number(raw["end"]),
                  start.isFinite, end.isFinite, start >= 0, end > start, start >= lastStart else {
                throw malformedResponse()
            }
            if let duration, end > duration + 0.5 { throw malformedResponse() }
            lastStart = start
            segments.append(Segment(speaker: speaker, text: text.trimmingCharacters(in: .whitespacesAndNewlines), start: start, end: end))
        }
        let matched = segments.filter { segment in
            segment.speaker == speakerName && !segments.contains { other in
                other.speaker != speakerName && segment.start < other.end && other.start < segment.end
            }
        }
        let text = matched.map(\.text).joined(separator: " ")
        guard !text.isEmpty else {
            let hasTarget = segments.contains { $0.speaker == speakerName }
            throw SpeakWayError.message(hasTarget
                ? "Your words overlapped another voice too closely to separate. Try again with less overlap."
                : "No words were confidently matched to your voice. Check the sample or try speaking more clearly.")
        }
        return Result(text: text, audioSeconds: duration)
    }

    private struct Segment {
        let speaker: String
        let text: String
        let start: Double
        let end: Double
    }

    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue
    }

    private static func languageCode(for locale: String) -> String? {
        let languages = ["en-US": "en", "ko-KR": "ko", "es-ES": "es", "ja-JP": "ja", "fr-FR": "fr",
                         "de-DE": "de", "zh-CN": "zh", "pt-BR": "pt"]
        return languages[locale]
    }

    private static func malformedResponse() -> SpeakWayError {
        .message("OpenAI returned malformed speaker labels. Your recording was not transcribed; try again.")
    }
}
