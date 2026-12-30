import AVFoundation
import SpeakWayCore

/// Decides which microphone audio belongs to the recording. Times are host time in seconds.
final class CaptureFence: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    private var delivered = 0
    private var end: Double?
    /// Some audio may be missing: it could not be converted, or the microphone did not say when it was captured.
    private var uncertain = false
    private var waiting: CheckedContinuation<Bool, Never>?

    /// Grows only when usable audio arrives. Silence counts, because a quiet microphone sends zeros in pauses.
    var deliveredFrames: Int { lock.withLock { delivered } }

    /// Calls `action` with the number of the buffer's frames to keep and whether it is the last buffer, and
    /// counts the frames it returns. Nil means that the buffer was lost. `start` is when the first frame was
    /// captured, or nil when the microphone does not say. The frames then end now at the latest.
    func deliver(frames: Int, sampleRate: Double, start: Double?, _ action: (_ kept: Int, _ last: Bool) -> Int?) {
        lock.lock()
        guard active else { lock.unlock(); return }
        var kept = frames
        if let end {
            let start = start ?? ProcessInfo.processInfo.systemUptime - Double(frames) / sampleRate
            kept = min(frames, max(0, Int(((end - start) * sampleRate).rounded())))
        }
        let last = kept < frames
        if let used = action(kept, last) { delivered += used } else { uncertain = true }
        if last, start == nil { uncertain = true }
        let complete = !uncertain
        lock.unlock()
        if last { close(complete: complete) }
    }

    /// Lets the audio captured before `end` through, then closes. The buffer that holds the last word arrives
    /// later, after up to half a second from a slow Bluetooth microphone. Returns false when it did not arrive
    /// or some audio was lost before it, so words may be missing.
    func close(at end: Double) async -> Bool {
        let timeout = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(1_500)) } catch { return }
            self?.close()
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { continuation in
            lock.lock()
            guard active, waiting == nil else { lock.unlock(); continuation.resume(returning: false); return }
            self.end = end; waiting = continuation
            lock.unlock()
        }
    }

    func close(complete: Bool = false) {
        lock.lock()
        active = false
        let waiting = waiting; self.waiting = nil
        lock.unlock()
        waiting?.resume(returning: complete)
    }
}

/// Not final, because tests replace the microphone.
@MainActor class AudioCapture {
    /// What the speech services take: mono 16-bit PCM at 24 kHz.
    nonisolated static let speechFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000, channels: 1, interleaved: true)!
    private let engine = AVAudioEngine()
    private var configurationObserver: NSObjectProtocol?
    private var watchdog: Task<Void, Never>?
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
        node.installTap(onBus: 0, bufferSize: 4096, format: input) { [weak self] buffer, time in
            let captured = time.isHostTimeValid ? AVAudioTime.seconds(forHostTime: time.hostTime) : nil
            fence.deliver(frames: Int(buffer.frameLength), sampleRate: input.sampleRate, start: captured) { kept, last in
                buffer.frameLength = AVAudioFrameCount(kept)
                let converted: AVAudioPCMBuffer
                do { converted = try MicrophoneAudio.convert(buffer, with: converter, last: last) }
                catch {
                    Task { @MainActor [weak self] in
                        guard self?.startID == id else { return }
                        onFailure(error)
                    }
                    return nil
                }
                guard converted.frameLength > 0 else { return 0 }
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
                return Int(converted.frameLength)
            }
        }
        tapped = true
        // The engine stops itself when the input device or its format changes, and reports nothing else.
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, startID == id, !engine.isRunning else { return }
                onFailure(SpeakWayError.message("The microphone changed, so recording stopped."))
            }
        }
        do { engine.prepare(); try engine.start() }
        catch { stop(); throw error }
        watchdog = Task { [weak self] in
            var seen = 0
            while !Task.isCancelled {
                // A Bluetooth microphone can take a few seconds to deliver its first audio.
                do { try await Task.sleep(for: seen == 0 ? .seconds(5) : .seconds(2)) } catch { return }
                guard let self, startID == id else { return }
                let count = fence.deliveredFrames
                if count == seen {
                    onFailure(SpeakWayError.message("The microphone sent no sound, so recording stopped. Check it in System Settings → Sound."))
                    return
                }
                seen = count
            }
        }
    }

    /// Keeps the audio captured up to `end`, in seconds of host time, then shuts the microphone down.
    /// Returns false when some of that audio may be missing.
    func finish(at end: TimeInterval) async -> Bool {
        guard let fence = callbackFence else { return false }
        startID = nil // From here on, the fence notices a lost microphone.
        watchdog?.cancel()
        // A sound reaches its time stamp late by the latency of the microphone.
        let complete = await fence.close(at: end + min(0.3, engine.inputNode.presentationLatency))
        stop()
        return complete
    }

    func stop() {
        startID = nil
        watchdog?.cancel(); watchdog = nil
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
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
