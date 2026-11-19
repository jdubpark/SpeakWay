import CoreFoundation
import Foundation

/// Selects a single file transcription request before any audio leaves the Mac.
public enum SpeakerTranscription: Sendable {
    case match(VoiceProfile)
    case quietRoom

    /// OpenAI documents this deprecated model for retirement on 2027-02-26.
    /// Never fall back to unfiltered transcription if it becomes unavailable.
    public static let model = "gpt-4o-transcribe-diarize"
    public static let quietRoomModel = "gpt-transcribe"
    public static let retirementDateISO8601 = "2027-02-26"
    public static let speakerName = "me"
    public static let endpoint = URL(string: "https://api.openai.com/v1/audio/transcriptions")!
    private static let maxPCMBytes = 24_000 * 2 * 310
    private static let maxFileBytes = 25_000_000

    public struct Result: Equatable, Sendable {
        public let text: String
        public let audioSeconds: Double?
    }

    private var modelName: String {
        switch self {
        case .match: return Self.model
        case .quietRoom: return Self.quietRoomModel
        }
    }

    public struct Upload: Sendable {
        public let request: URLRequest
        public let sentPCMBytes: Int
        fileprivate let route: SpeakerTranscription

        public var modelName: String { route.modelName }

        public func transcript(from data: Data) throws -> String {
            switch route {
            case .match:
                return try SpeakerTranscription.decodeMatchedResponse(data).text
            case .quietRoom:
                guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      object["error"] == nil, object["segments"] == nil,
                      let text = (object["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !text.isEmpty else {
                    throw SpeakWayError.message("OpenAI returned no usable transcription. Try recording again.")
                }
                return text
            }
        }

        public func providerDuration(in data: Data) -> Double? {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            let usage = object["usage"] as? [String: Any]
            if usage?["type"] as? String == "duration",
               let seconds = SpeakerTranscription.number(usage?["seconds"]), seconds.isFinite, seconds > 0,
               seconds <= 310 + Double(VoiceProfile.maximumSeconds) {
                return seconds
            }
            guard let seconds = SpeakerTranscription.number(object["duration"]),
                  seconds.isFinite, seconds > 0, seconds <= 310 else { return nil }
            return seconds
        }
    }

    @concurrent public func prepare(pcm: Data, key: String, locale: String) async throws -> Upload {
        try Task.checkCancellation()
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { throw SpeakWayError.message("Add your OpenAI API key in Settings.") }
        guard !pcm.isEmpty, pcm.count.isMultiple(of: 2), pcm.count <= Self.maxPCMBytes else {
            throw SpeakWayError.message("Recording must be non-empty 24 kHz mono audio and no longer than 310 seconds.")
        }
        let recording = try LosslessUploadAudio(pcm: pcm)
        guard recording.data.count <= Self.maxFileBytes else { throw SpeakWayError.message("This recording exceeds OpenAI’s 25 MB file limit.") }

        let boundary = "SpeakWay-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8)
        }
        field("model", modelName)
        var sentPCMBytes = pcm.count
        switch self {
        case .match(let profile):
            let reference = try LosslessUploadAudio(pcm: profile.pcm)
            field("response_format", "diarized_json")
            // Short recordings fit in a single block without server-side voice activity detection.
            if pcm.count > 30 * VoiceProfile.sampleRate * MemoryLayout<Int16>.size {
                field("chunking_strategy", "auto")
            }
            field("known_speaker_names[]", Self.speakerName)
            field("known_speaker_references[]", "data:\(reference.mediaType);base64,\(reference.data.base64EncodedString())")
            sentPCMBytes += profile.pcm.count
        case .quietRoom:
            field("response_format", "json")
            if locale == "ko-en" {
                field("languages[]", "ko")
                field("languages[]", "en")
            }
        }
        if let language = Self.languageCode(for: locale) { field("language", language) }
        body.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"recording.\(recording.fileExtension)\"\r\nContent-Type: \(recording.mediaType)\r\n\r\n".utf8)
        body.append(recording.data)
        body.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)

        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return Upload(request: request, sentPCMBytes: sentPCMBytes, route: self)
    }

    static func decodeMatchedResponse(_ data: Data) throws -> Result {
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
