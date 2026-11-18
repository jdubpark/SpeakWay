import AVFoundation
import CoreFoundation
import Foundation
import SpeakWayCore

@MainActor final class PersonalSpeech: SpeechSession {
    private let key: String
    private let settings: Settings
    private let archive: RecordingArchive?
    private let usage: SpeechUsageMeter?
    private let capture = AudioCapture()
    private var profile: VoiceProfile?
    private var recording: PCMRecording?
    private var networkSession: URLSession?
    private var cancelled = false
    private var started = false
    private var finishing = false
    private var captureError: Error?

    init(key: String, settings: Settings, profile: VoiceProfile,
         archive: RecordingArchive? = nil, usage: SpeechUsageMeter? = nil) {
        self.key = key
        self.settings = settings
        self.profile = profile
        self.archive = archive
        self.usage = usage
    }

    func start(onText: @escaping (String) -> Void, onLevel: @escaping (Float) -> Void,
               onFailure: @escaping (Error) -> Void) async throws {
        _ = onText // Personal mode never publishes an unfiltered interim transcript.
        try Task.checkCancellation()
        guard !cancelled else { throw CancellationError() }
        guard !started else { throw SpeakWayError.message("This recording has already started.") }
        started = true
        captureError = nil

        let maxBytes = VoiceProfile.sampleRate * 2 * 310
        let recording = PCMRecording(maxBytes: maxBytes)
        self.recording = recording
        let archive = archive
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000, channels: 1, interleaved: true)!
        do {
            try await capture.start(format: format, voiceProcessing: true, onBuffer: { buffer in
                guard let samples = buffer.int16ChannelData?[0], buffer.frameLength > 0 else { return }
                let bytes = UnsafeRawBufferPointer(start: samples, count: Int(buffer.frameLength) * 2)
                let result = recording.append(bytes)
                if result == .overflow {
                    // The bounded sink rejects the entire callback once its hard limit is reached.
                    return
                }
                if let archive, !bytes.isEmpty, let baseAddress = bytes.baseAddress {
                    archive.append(Data(bytes: baseAddress, count: bytes.count))
                }
            }, onLevel: onLevel, onFailure: { [weak self] error in
                guard let self, !self.cancelled else { return }
                self.captureError = error
                onFailure(error)
            })
            guard !cancelled, !Task.isCancelled else { throw CancellationError() }
        } catch {
            capture.stop()
            recording.discard()
            self.recording = nil
            started = false
            throw error
        }
    }

    func finish() async throws -> String {
        defer { cancel() }
        try Task.checkCancellation()
        guard !cancelled else { throw CancellationError() }
        guard started, !finishing, let recording, let profile else {
            throw SpeakWayError.message("There is no active recording to finish.")
        }
        finishing = true
        capture.stop()
        if let captureError { throw captureError }
        let pcm = try recording.snapshot()
        guard !cancelled else { throw CancellationError() }
        guard pcm.count >= 4_800 else {
            throw SpeakWayError.message("The recording was too short. Speak for at least a moment, then press Fn again.")
        }

        let request = try SpeakerTranscription.makeRequest(pcm: pcm, profile: profile, key: key, locale: settings.locale)
        try Task.checkCancellation()
        guard !cancelled else { throw CancellationError() }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 120
        configuration.waitsForConnectivity = false
        let network = URLSession(configuration: configuration)
        networkSession = network
        try Task.checkCancellation()
        guard !cancelled else { throw CancellationError() }
        usage?.willSendAudio()
        var receivedSuccessfulResponse = false
        do {
            let (data, response) = try await withTaskCancellationHandler {
                try await network.data(for: request)
            } onCancel: {
                network.invalidateAndCancel()
            }
            guard let http = response as? HTTPURLResponse else {
                throw SpeakWayError.message("OpenAI returned an unreadable transcription response. Check your connection and try again.")
            }
            let successfulResponse = (200..<300).contains(http.statusCode)
            if successfulResponse {
                // A completed response means the provider analyzed the audio, even when
                // reference matching later rejects every word.
                usage?.didSendAudio(bytes: pcm.count + profile.pcm.count)
                usage?.finish(providerSeconds: Self.providerDuration(in: data), completed: true)
                receivedSuccessfulResponse = true
            }
            try Task.checkCancellation()
            guard !cancelled else { throw CancellationError() }
            guard successfulResponse else { throw Self.httpError(http.statusCode) }
            let result = try SpeakerTranscription.decodeResponse(data)
            try Task.checkCancellation()
            guard !cancelled else { throw CancellationError() }
            return result.text
        } catch {
            if !receivedSuccessfulResponse { usage?.finish(providerSeconds: nil, completed: false) }
            throw error
        }
    }

    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        capture.stop()
        recording?.discard()
        recording = nil
        profile = nil
        networkSession?.invalidateAndCancel()
        networkSession = nil
        usage?.finish(providerSeconds: nil, completed: false)
    }

    private static func httpError(_ status: Int) -> SpeakWayError {
        switch status {
        case 401, 403:
            return .message("OpenAI rejected this request. Check your API key and access to the speaker transcription model in Settings.")
        case 413:
            return .message("OpenAI rejected the audio as too large. Record a shorter turn and try again.")
        case 429:
            return .message("OpenAI is rate limiting transcription requests. Wait a moment, then try again.")
        case 400:
            return .message("OpenAI could not accept the speaker transcription request. Check model access and try again; unfiltered transcription is not used as a fallback.")
        default:
            return .message("OpenAI speaker transcription failed with HTTP \(status). Check your connection and model access, then try again.")
        }
    }

    private static func providerDuration(in data: Data) -> Double? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = root["duration"] as? NSNumber,
              CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
        let seconds = value.doubleValue
        return seconds.isFinite && seconds > 0 && seconds <= 310 ? seconds : nil
    }
}
