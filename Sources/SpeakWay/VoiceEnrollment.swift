import AVFoundation
import SpeakWayCore

@MainActor final class VoiceEnrollment {
    private let capture = AudioCapture()
    private var recording: PCMRecording?
    private var completion: SpeechEvent?
    private var activeID: UUID?
    private var cancelled = false

    func record(onLevel: @escaping (Float) -> Void) async throws -> VoiceProfile {
        try Task.checkCancellation()
        guard !cancelled, activeID == nil else {
            throw SpeakWayError.message("A voice sample is already being recorded or this enrollment was cancelled.")
        }
        let id = UUID()
        let event = SpeechEvent()
        let sampleBytes = VoiceProfile.sampleRate * 2 * VoiceProfile.enrollmentTargetSeconds
        let recording = PCMRecording(maxBytes: sampleBytes)
        activeID = id
        completion = event
        self.recording = recording
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000, channels: 1, interleaved: true)!

        do {
            try await capture.start(format: format, voiceProcessing: true, onBuffer: { [weak self] buffer in
                guard let samples = buffer.int16ChannelData?[0], buffer.frameLength > 0 else { return }
                let bytes = UnsafeRawBufferPointer(start: samples, count: Int(buffer.frameLength) * 2)
                let result = recording.append(bytes, truncateAtLimit: true)
                if result == .limitReached {
                    Task { @MainActor [weak self] in self?.complete(id: id) }
                }
            }, onLevel: onLevel, onFailure: { [weak self] error in
                self?.fail(id: id, error: error)
            })
            guard activeID == id, !cancelled, !Task.isCancelled else { throw CancellationError() }
            try await event.wait(timeout: .seconds(30), message: "Microphone capture did not return audio. Check your microphone and try again.")
            guard activeID == id, !cancelled, !Task.isCancelled else { throw CancellationError() }
            let pcm = try recording.snapshot()
            let profile = try VoiceProfile(pcm: pcm)
            recording.discard()
            self.recording = nil
            self.completion = nil
            activeID = nil
            return profile
        } catch {
            if activeID == id {
                activeID = nil
                recording.discard()
                self.recording = nil
                self.completion = nil
                capture.stop()
            }
            throw error
        }
    }

    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        activeID = nil
        capture.stop()
        recording?.discard()
        recording = nil
        completion?.resolve(.failure(CancellationError()))
        completion = nil
    }

    private func complete(id: UUID) {
        guard activeID == id, !cancelled else { return }
        capture.stop()
        completion?.resolve(.success(()))
    }

    private func fail(id: UUID, error: Error) {
        guard activeID == id, !cancelled else { return }
        capture.stop()
        completion?.resolve(.failure(error))
    }
}
