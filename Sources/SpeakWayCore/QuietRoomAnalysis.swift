import AVFAudio
import CoreMedia
import Foundation
import os
import SoundAnalysis

/// Best-effort acoustic routing for Adaptive mode. A clean voice can belong to anyone.
public enum QuietRoomAnalysis {
    private static let sampleRate = 24_000
    fileprivate static let levelFrames = 480 // 20 ms at 24 kHz

    @concurrent public static func allowsUnmatchedTranscription(pcm: Data) async -> Bool {
        let frames = pcm.count / 2
        guard !Task.isCancelled, pcm.count.isMultiple(of: 2),
              (sampleRate...310 * sampleRate).contains(frames) else { return false }

        let levels = pcm.withUnsafeBytes { bytes in
            stride(from: 0, to: frames, by: levelFrames).map { start in
                let end = min(start + levelFrames, frames)
                var energy = 0.0
                for i in start..<end {
                    let value = Double(bytes.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))
                    energy += value * value
                }
                return sqrt(energy / Double(end - start))
            }
        }

        // Require a low noise floor throughout the recording. Speech recognition alone
        // can label several simultaneous voices as "speech".
        let ordered = levels.sorted()
        let speechLevel = ordered[ordered.count * 9 / 10]
        guard speechLevel >= 300, !Task.isCancelled else { return false }
        let quietLevel = min(100, speechLevel / 25)
        let group = min(150, levels.count)
        for offset in stride(from: 0, through: levels.count - group + 49, by: 50) {
            let start = min(offset, levels.count - group)
            let local = levels[start..<(start + group)].sorted()
            let foreground = local[group * 9 / 10]
            if foreground < quietLevel { continue }
            // Require a brief pause and at least 12 dB contrast between quieter
            // syllable gaps and the foreground. Continuous mixtures lack that contrast.
            guard local[1] < quietLevel, local[group / 10] < foreground * 0.25 else { return false }
        }

        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(sampleRate),
                                         channels: 1, interleaved: false),
              let request = try? SNClassifySoundRequest(classifierIdentifier: .version1) else { return false }
        request.windowDuration = CMTime(value: 1, timescale: 1)
        request.overlapFactor = 0.5
        let observer = CleanSpeechObserver(levels: levels, quietLevel: quietLevel)
        let analyzer = SNAudioStreamAnalyzer(format: format)
        do { try analyzer.add(request, withObserver: observer) } catch { return false }
        defer { analyzer.removeAllRequests() }

        // SoundAnalysis emits only complete windows. Zero-pad to the next half-second so
        // its final inference includes the actual tail, including late interference.
        let hop = sampleRate / 2
        let paddedFrames = ((frames + hop - 1) / hop) * hop
        for start in stride(from: 0, to: paddedFrames, by: sampleRate) {
            let count = min(sampleRate, paddedFrames - start)
            guard !Task.isCancelled, !observer.rejected,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
                  let destination = buffer.int16ChannelData?[0] else { return false }
            buffer.frameLength = AVAudioFrameCount(count)
            let copied = min(count, frames - start)
            let lower = pcm.startIndex + 2 * start
            pcm.copyBytes(to: UnsafeMutableRawBufferPointer(start: destination, count: copied * 2),
                          from: lower..<(lower + 2 * copied))
            if copied < count { destination.advanced(by: copied).update(repeating: 0, count: count - copied) }
            analyzer.analyze(buffer, atAudioFramePosition: AVAudioFramePosition(start))
        }
        analyzer.completeAnalysis()
        return !Task.isCancelled && observer.accepted(through: frames)
    }
}

private final class CleanSpeechObserver: NSObject, SNResultsObserving {
    private struct State {
        var coveredFrames = 0
        var speechWindows = 0
        var hasConfidentSpeech = false
        var ambiguousWindows = 0
        var needsConfirmation = false
        var rejected = false
        var completed = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let levels: [Double]
    private let quietLevel: Double
    init(levels: [Double], quietLevel: Double) {
        self.levels = levels
        self.quietLevel = quietLevel
    }
    var rejected: Bool { state.withLock { $0.rejected } }
    func accepted(through frames: Int) -> Bool {
        state.withLock { state in
            // A brief uncertain sound needs later speech to confirm it. Require
            // at least four speech windows per uncertain one across the clip.
            state.completed && !state.rejected && state.coveredFrames >= frames
                && state.hasConfidentSpeech && !state.needsConfirmation
                && state.speechWindows >= 4 * state.ambiguousWindows
        }
    }
    func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let result = result as? SNClassificationResult else {
            state.withLock { $0.rejected = true }; return
        }
        let start = Int((result.timeRange.start.seconds * 24_000).rounded())
        let end = Int((result.timeRange.end.seconds * 24_000).rounded())
        state.withLock { state in
            guard start >= 0, start <= state.coveredFrames, end > start else { state.rejected = true; return }
            let window = QuietRoomAnalysis.levelFrames
            let lower = min(state.coveredFrames / window, levels.count)
            state.coveredFrames = max(end, state.coveredFrames)
            let upper = min((end + window - 1) / window, levels.count)
            guard upper >= lower else { state.rejected = true; return }
            let activeFrames = levels[lower..<upper].count { $0 >= quietLevel }
            if activeFrames == 0 { return }
            let music = result.classification(forIdentifier: "music")?.confidence ?? 1
            guard let top = result.classifications.first, music < 0.60,
                  ["chatter", "babble"].allSatisfy({ (result.classification(forIdentifier: $0)?.confidence ?? 1) < 0.4 }) else {
                state.rejected = true; return
            }
            if top.identifier == "speech", top.confidence >= 0.6, music < 0.4 {
                state.speechWindows += 1
                if top.confidence >= 0.90 { state.hasConfidentSpeech = true }
                state.needsConfirmation = false
            } else {
                // Before speech begins, tolerate up to 100 ms of low-confidence activity.
                let briefOnset = activeFrames <= 5
                guard !state.needsConfirmation, top.identifier == "speech" || top.confidence < 0.8,
                      state.speechWindows > 0 || briefOnset else {
                    state.rejected = true; return
                }
                state.ambiguousWindows += 1
                state.needsConfirmation = true
            }
        }
    }
    func request(_ request: SNRequest, didFailWithError error: Error) { state.withLock { $0.rejected = true } }
    func requestDidComplete(_ request: SNRequest) { state.withLock { $0.completed = true } }
}
