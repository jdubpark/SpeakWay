import AVFAudio
import CoreMedia
import Foundation
import os
import SoundAnalysis

private let sampleRate = 24_000
private let hopFrames = sampleRate / 2
private let levelFrames = 480 // 20 ms
private let framesPerMillisecond = sampleRate / 1_000
private let tailFrames = 150 * framesPerMillisecond
private let maxFrames = 310 * sampleRate

public enum AcousticVerdict: Equatable, Sendable {
    case clean
    case vocalInterference(reason: String)
    case insufficientEvidence
}

/// Best-effort acoustic routing for Adaptive mode. A clean voice can belong to anyone.
public enum QuietRoomAnalysis {
    @concurrent public static func allowsUnmatchedTranscription(pcm: Data) async -> Bool {
        await analyze(pcm: pcm) == .clean
    }

    @concurrent public static func analyze(pcm: Data, trimTailMilliseconds: Int = 150) async -> AcousticVerdict {
        guard !Task.isCancelled else { return .insufficientEvidence }
        let monitor = AcousticMonitor()
        monitor.append(pcm24k: pcm)
        return await monitor.finish(trimTailMilliseconds: trimTailMilliseconds)
    }
}

/// One recording of 24 kHz mono Int16 PCM. Only the serial queue touches the stream
/// and audio. SoundAnalysis can deliver its observations on another thread.
public final class AcousticMonitor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.speakway.acoustic-monitor", qos: .userInitiated)
    private let observer = SoundObserver()
    private var stream: (format: AVAudioFormat, request: SNClassifySoundRequest, analyzer: SNAudioStreamAnalyzer)?
    private var audio = Data()
    private var totalFrames = 0
    private var submittedFrames = 0
    private var verdict: AcousticVerdict?

    public init() {
        queue.async { self.start() }
    }

    private func start() {
        guard !observer.cancelled,
              let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(sampleRate),
                                         channels: 1, interleaved: false),
              let request = try? SNClassifySoundRequest(classifierIdentifier: .version1) else { return }
        request.windowDuration = CMTime(value: 1, timescale: 1)
        request.overlapFactor = 0.5
        let analyzer = SNAudioStreamAnalyzer(format: format)
        do { try analyzer.add(request, withObserver: observer) } catch { return }
        stream = (format, request, analyzer)
    }

    public var hasLiveInterference: Bool { liveInterferenceReason != nil }
    public var liveInterferenceReason: String? { observer.liveReason }

    public func append(pcm24k: Data) {
        guard !pcm24k.isEmpty, pcm24k.count.isMultiple(of: 2) else { return }
        queue.async { self.consume(pcm24k) }
    }

    private func consume(_ pcm: Data) {
        guard stream != nil, !observer.cancelled else { return }
        let remaining = maxFrames - totalFrames
        totalFrames += pcm.count / 2
        guard remaining > 0 else { return }
        // A caller can choose a longer trim after capture. Keep the source for
        // that boundary window, capped at the maximum valid duration.
        audio.append(pcm.prefix(remaining * 2))

        // Keep the key-up interval out of live classifications. Each completed hop
        // leaves at most one partial hop to classify at the default trim.
        while totalFrames - submittedFrames >= hopFrames + tailFrames,
              submittedFrames < maxFrames, !observer.cancelled {
            guard submit(frames: hopFrames) else { stop(); return }
        }
    }

    private func submit(frames: Int) -> Bool {
        guard let stream,
              let buffer = AVAudioPCMBuffer(pcmFormat: stream.format, frameCapacity: AVAudioFrameCount(hopFrames)),
              let samples = buffer.int16ChannelData?[0] else { return false }
        buffer.frameLength = AVAudioFrameCount(hopFrames)
        let start = submittedFrames * 2
        audio.copyBytes(to: UnsafeMutableRawBufferPointer(start: samples, count: frames * 2),
                        from: start..<(start + frames * 2))
        if frames < hopFrames {
            samples.advanced(by: frames).update(repeating: 0, count: hopFrames - frames)
        }

        // Measure only real samples. A half-second hop contains exactly 25 levels,
        // so arbitrary capture chunk boundaries never split an RMS measurement.
        let levels = stride(from: 0, to: frames, by: levelFrames).map { start in
            let end = min(start + levelFrames, frames)
            var energy = 0.0
            for i in start..<end {
                let value = Double(samples[i])
                energy += value * value
            }
            return sqrt(energy / Double(end - start))
        }
        observer.append(levels: levels)
        stream.analyzer.analyze(buffer, atAudioFramePosition: AVAudioFramePosition(submittedFrames))
        submittedFrames += frames
        return true
    }

    public func finish(trimTailMilliseconds: Int = 150) async -> AcousticVerdict {
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async {
                    let result = self.verdict ?? self.finishOnQueue(trimTailMilliseconds)
                    self.verdict = result
                    continuation.resume(returning: result)
                }
            }
        } onCancel: {
            self.cancel()
        }
        return Task.isCancelled || observer.cancelled ? .insufficientEvidence : result
    }

    private func finishOnQueue(_ milliseconds: Int) -> AcousticVerdict {
        defer { stop() }
        let trim = min(max(0, milliseconds), totalFrames / framesPerMillisecond)
        let frames = totalFrames > sampleRate ? totalFrames - trim * framesPerMillisecond : totalFrames
        guard var stream, !observer.cancelled, (sampleRate...maxFrames).contains(frames) else {
            return .insufficientEvidence
        }
        if frames < submittedFrames, !frames.isMultiple(of: hopFrames) {
            // A longer custom trim crossed a window already seen by the classifier.
            // Reuse the loaded request on just that window with zeroes past the cut.
            stream.analyzer.completeAnalysis()
            stream.analyzer.removeAllRequests()
            stream.analyzer = SNAudioStreamAnalyzer(format: stream.format)
            let boundary = frames - frames % hopFrames
            submittedFrames = boundary - hopFrames
            observer.rewind(to: boundary)
            do { try stream.analyzer.add(stream.request, withObserver: observer) } catch { return .insufficientEvidence }
            self.stream = stream
        }
        while submittedFrames < frames {
            guard submit(frames: min(hopFrames, frames - submittedFrames)) else { return .insufficientEvidence }
        }
        stream.analyzer.completeAnalysis()
        return observer.verdict(through: frames)
    }

    public func cancel() {
        observer.cancel()
        queue.async { self.stop() }
    }

    private func stop() {
        stream?.analyzer.removeAllRequests()
        stream = nil
        audio = Data()
    }
}

private struct SoundWindow {
    enum Classification {
        case risk(String)
        case speech(confident: Bool)
        case harmless
        case other(String)
    }

    private static let risks: [(String, Double)] = [
        ("babble", 0.35), ("chatter", 0.35), ("crowd", 0.35),
        ("singing", 0.35), ("choir_singing", 0.35), ("music", 0.50),
        ("laughter", 0.45), ("baby_laughter", 0.45), ("shout", 0.45),
        ("screaming", 0.45), ("children_shouting", 0.45)
    ]
    private static let harmless: Set<String> = [
        "mechanical_fan", "typing", "typing_computer_keyboard", "click", "tap", "thump_thud",
        "breathing", "cough", "humming", "wind_noise_microphone", "traffic_noise", "car_passing_by",
        "water_tap_faucet"
    ]

    let startFrame: Int
    let endFrame: Int
    let classification: Classification

    init?(_ result: SNClassificationResult) {
        guard result.timeRange.isValid, result.timeRange.start.isNumeric, result.timeRange.end.isNumeric,
              let top = result.classifications.first else { return nil }
        startFrame = Int((result.timeRange.start.seconds * Double(sampleRate)).rounded())
        endFrame = Int((result.timeRange.end.seconds * Double(sampleRate)).rounded())
        guard startFrame >= 0, endFrame > startFrame else { return nil }
        for (label, threshold) in Self.risks {
            if let value = result.classification(forIdentifier: label), value.confidence >= threshold {
                classification = .risk(label)
                return
            }
        }
        let music = result.classification(forIdentifier: "music")?.confidence ?? 0
        if top.identifier == "speech", top.confidence >= 0.60, music < 0.40 {
            classification = .speech(confident: top.confidence >= 0.85)
        } else if Self.harmless.contains(top.identifier) {
            classification = .harmless
        } else {
            classification = .other(top.identifier)
        }
    }

    func peak(in levels: ArraySlice<Double>) -> Double {
        let start = min(startFrame / levelFrames, levels.endIndex)
        let end = min(endFrame / levelFrames, levels.endIndex)
        return levels[start..<end].max() ?? 0
    }

    func interference(peak: Double, noiseFloor: @autoclosure () -> Double) -> String? {
        switch classification {
        case .risk(let label): return label
        case .other(let label) where label != "speech" && peak >= 500 && peak >= noiseFloor() * 3:
            return label
        default: return nil
        }
    }
}

private final class SoundObserver: NSObject, SNResultsObserving {
    private struct State {
        var levels: [Double] = []
        var windows: [SoundWindow] = []
        var completed = false
        var failed = false
        var cancelled = false
        var liveReason: String?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    var cancelled: Bool { state.withLock { $0.cancelled } }
    var liveReason: String? { state.withLock { $0.liveReason } }
    func cancel() { state.withLock { $0.cancelled = true } }
    func append(levels: [Double]) { state.withLock { $0.levels.append(contentsOf: levels) } }

    func rewind(to boundary: Int) {
        state.withLock {
            $0.windows.removeAll { $0.endFrame > boundary }
            $0.levels.removeSubrange(((boundary - hopFrames) / levelFrames)...)
            $0.completed = false
        }
    }

    func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let result = result as? SNClassificationResult, let window = SoundWindow(result) else {
            state.withLock { $0.failed = true }
            return
        }
        let snapshot = state.withLock { state -> [Double]? in
            let covered = state.windows.last?.endFrame ?? 0
            guard window.startFrame <= covered, window.endFrame > covered else {
                state.failed = true
                return nil
            }
            state.windows.append(window)
            guard !state.cancelled, state.liveReason == nil else { return nil }
            return state.levels
        }
        // Compute the running floor outside the lock, only for loud unknown events.
        guard let levels = snapshot, !levels.isEmpty else { return }
        if let reason = window.interference(peak: window.peak(in: levels[...]),
                                            noiseFloor: levels.sorted()[levels.count / 10]) {
            state.withLock { if !$0.cancelled, $0.liveReason == nil { $0.liveReason = reason } }
        }
    }

    func request(_ request: SNRequest, didFailWithError error: Error) { state.withLock { $0.failed = true } }
    func requestDidComplete(_ request: SNRequest) { state.withLock { $0.completed = true } }

    func verdict(through frames: Int) -> AcousticVerdict {
        let evidence = state.withLock { $0 }
        guard evidence.completed, !evidence.failed, !evidence.cancelled,
              let last = evidence.windows.last, last.endFrame >= frames else { return .insufficientEvidence }

        // Only the final padded window may extend beyond the retained samples.
        let levels = evidence.levels.prefix((frames + levelFrames - 1) / levelFrames)
        let ordered = levels.sorted()
        let speechLevel = ordered[ordered.count * 9 / 10]
        guard speechLevel >= 250 else { return .insufficientEvidence }
        let noiseFloor = ordered[ordered.count / 20]
        guard noiseFloor <= min(900, speechLevel * 0.25),
              !hasElevatedBackground(levels, noiseFloor: noiseFloor, speechLevel: speechLevel) else {
            return .vocalInterference(reason: "elevated background noise")
        }

        var speechWindows = 0
        var confident = false
        var ambiguousWindows = 0
        var needsConfirmation = false
        for window in evidence.windows {
            let peak = window.peak(in: levels)
            if let reason = window.interference(peak: peak, noiseFloor: noiseFloor) {
                return .vocalInterference(reason: reason)
            }
            if peak >= max(noiseFloor * 2.2, 180) {
                switch window.classification {
                case .speech(let strong):
                    speechWindows += 1
                    confident = confident || strong
                    needsConfirmation = false
                case .other:
                    ambiguousWindows += 1
                    needsConfirmation = true
                case .risk, .harmless: break
                }
            }
            if window.endFrame >= frames { break }
        }
        return confident && !needsConfirmation && speechWindows >= 3 * ambiguousWindows
            ? .clean : .insufficientEvidence
    }

    private func hasElevatedBackground(_ levels: ArraySlice<Double>, noiseFloor: Double, speechLevel: Double) -> Bool {
        // Track active foreground vs. sustained elevated floor across sliding 3 s windows.
        // Checking the 5th percentile avoids false rejections during brisk continuous speech
        // while catching sustained loud background interference.
        let foreground = max(noiseFloor * 2, 250)
        let elevated = max(noiseFloor * 6.0, speechLevel * 0.45)
        let size = 150
        var active = 0
        var quiet = 0
        for i in levels.indices {
            if levels[i] >= foreground { active += 1 }
            if levels[i] <= elevated { quiet += 1 }
            if i >= size {
                if levels[i - size] >= foreground { active -= 1 }
                if levels[i - size] <= elevated { quiet -= 1 }
            }
            if i >= size - 1, active >= size / 10, quiet <= size / 20 { return true }
        }
        return false
    }
}
