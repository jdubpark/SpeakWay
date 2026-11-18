import AVFoundation
import SpeakWayCore

private final class CaptureFence: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true

    func performIfActive(_ action: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard active else { return }
        action()
    }

    func close() {
        lock.lock()
        active = false
        lock.unlock()
    }
}

@MainActor final class AudioCapture {
    private let engine = AVAudioEngine()
    private var tapped = false
    private var startID: UUID?
    private var callbackFence: CaptureFence?
    private var voiceProcessing = false

    func start(format: AVAudioFormat, voiceProcessing: Bool = false,
               onBuffer: @escaping (AVAudioPCMBuffer) -> Void,
               onLevel: @escaping (Float) -> Void, onFailure: @escaping (Error) -> Void) async throws {
        stop()
        guard !self.voiceProcessing else {
            throw SpeakWayError.message("The previous microphone voice isolation session did not shut down cleanly. Restart SpeakWay before recording again.")
        }
        let id = UUID(); startID = id
        let allowed = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            ? true : await AVCaptureDevice.requestAccess(for: .audio)
        try Task.checkCancellation()
        guard startID == id else { throw CancellationError() }
        guard allowed else { throw SpeakWayError.message("Allow microphone access in System Settings → Privacy & Security → Microphone, then try again.") }
        let node = engine.inputNode
        if voiceProcessing {
            do {
                try node.setVoiceProcessingEnabled(true)
                guard node.isVoiceProcessingEnabled else {
                    throw SpeakWayError.message("Microphone voice isolation could not be enabled. Check the selected microphone and try again.")
                }
                self.voiceProcessing = true
                node.voiceProcessingOtherAudioDuckingConfiguration = AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
                    enableAdvancedDucking: false, duckingLevel: .min)
            } catch {
                self.voiceProcessing = node.isVoiceProcessingEnabled
                stop()
                if error is SpeakWayError { throw error }
                throw SpeakWayError.message("Microphone voice isolation could not be enabled. Check the selected microphone and try again.")
            }
        }
        let input = node.outputFormat(forBus: 0)
        guard input.sampleRate > 0, input.channelCount > 0,
              let converter = MicrophoneAudio.converter(from: input, to: format) else {
            stop()
            throw SpeakWayError.message("No microphone is available. Connect or select one in System Settings → Sound.")
        }
        let fence = CaptureFence(); callbackFence = fence
        node.installTap(onBus: 0, bufferSize: 4096, format: input) { [weak self] buffer, _ in
            fence.performIfActive {
                let capacity = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / input.sampleRate) + 32
                guard let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
                    Task { @MainActor [weak self] in
                        guard self?.startID == id else { return }
                        onFailure(SpeakWayError.message("Audio capture ran out of memory. Stop and try again."))
                    }
                    return
                }
                var supplied = false
                var conversionError: NSError?
                let status = converter.convert(to: converted, error: &conversionError) { _, state in
                    if supplied { state.pointee = .noDataNow; return nil }
                    supplied = true; state.pointee = .haveData; return buffer
                }
                if let conversionError {
                    Task { @MainActor [weak self] in
                        guard self?.startID == id else { return }
                        onFailure(conversionError)
                    }
                    return
                }
                guard status != .error, converted.frameLength > 0 else { return }
                var sum: Float = 0
                if let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 {
                    for i in 0..<Int(buffer.frameLength) { sum += samples[i] * samples[i] }
                    sum = min(1, sqrt(sum / Float(buffer.frameLength)) * 7)
                }
                let level = sum
                onBuffer(converted)
                Task { @MainActor [weak self] in
                    guard self?.startID == id else { return }
                    onLevel(level)
                }
            }
        }
        tapped = true
        do { engine.prepare(); try engine.start() }
        catch { stop(); throw error }
    }

    func stop() {
        startID = nil
        let fence = callbackFence; callbackFence = nil
        fence?.close()
        engine.stop()
        if tapped { engine.inputNode.removeTap(onBus: 0); tapped = false }
        if voiceProcessing {
            try? engine.inputNode.setVoiceProcessingEnabled(false)
            self.voiceProcessing = engine.inputNode.isVoiceProcessingEnabled
        }
    }
}
