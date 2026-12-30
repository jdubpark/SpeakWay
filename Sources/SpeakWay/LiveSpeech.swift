import AVFoundation
import SpeakWayCore

/// Transcribes everything the microphone hears, live while the turn records. An attempt that gets the
/// recording of an earlier one uploads it instead.
@MainActor final class LiveSpeech: SpeechSession {
    let recording: PCMRecording
    private let stream: OpenAIRealtimeStream
    private let uploader: SpeechUploader
    private let archive: RecordingArchive?
    private let capture: AudioCapture
    private let onLiveTextStopped: () -> Void

    init(recording: PCMRecording = PCMRecording(), stream: OpenAIRealtimeStream, uploader: SpeechUploader,
         archive: RecordingArchive? = nil, capture: AudioCapture? = nil, onLiveTextStopped: @escaping () -> Void = {}) {
        self.recording = recording; self.stream = stream; self.uploader = uploader
        self.archive = archive; self.capture = capture ?? AudioCapture(); self.onLiveTextStopped = onLiveTextStopped
    }

    func start(onText: @escaping (String) -> Void, onLevel: @escaping (Float) -> Void,
               onFailure: @escaping (Error) -> Void) async throws {
        stream.start(onText: onText, onKeyRejected: onFailure, onStopped: onLiveTextStopped)
        try await capture.start(format: AudioCapture.speechFormat, onBuffer: { [recording, archive, stream] buffer in
            let pcm = buffer.pcm16
            recording.append(pcm)
            archive?.append(pcm)
            stream.append(pcm)
        }, onLevel: onLevel, onFailure: onFailure)
    }

    func stopMicrophone(at end: TimeInterval) async -> Bool { await capture.finish(at: end) }

    func finish(onStatus: @MainActor (String) -> Void) async throws -> String {
        defer { cancel() }
        let pcm = try recording.speech()
        // The live connection already has the audio. When it stopped, only a click sends the audio again.
        if stream.started { return try await stream.finish() }
        return try await uploader.transcribe(pcm: pcm).text
    }

    func cancel() {
        capture.stop()
        stream.cancel()
        uploader.cancel()
    }
}

extension AVAudioPCMBuffer {
    /// The samples of a buffer in `AudioCapture.speechFormat`.
    var pcm16: Data { int16ChannelData.map { Data(bytes: $0[0], count: Int(frameLength) * 2) } ?? Data() }
}

extension PCMRecording {
    @discardableResult func append(_ pcm: Data) -> PCMAppendResult { pcm.withUnsafeBytes { append($0) } }

    /// Everything recorded, when it is enough to transcribe.
    func speech() throws -> Data {
        let pcm = try snapshot()
        guard pcm.count >= ProtectedSpeechRouting.minimumVerifiedBytes else {
            throw SpeakWayError.message("The recording was too short. Speak for at least a moment, then press Fn again.")
        }
        return pcm
    }
}
