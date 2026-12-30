import AVFAudio
import Foundation
import Testing
@testable import SpeakWayCore

private let samanthaSpeech = Result<Data, Error> {
    // Generate a spoken fixture with the system voice; no microphone or user audio.
    let wav = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
    defer { try? FileManager.default.removeItem(at: wav) }
    let say = Process()
    say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    say.arguments = ["-v", "Samantha", "--file-format=WAVE", "--data-format=LEI16@24000", "-o", wav.path,
                     "We have a meeting this afternoon. Please review the notes and bring your drawings for tomorrow."]
    try say.run()
    say.waitUntilExit()
    try #require(say.terminationStatus == 0)
    // Sandboxed macOS can return success with an empty WAV. Use the system's
    // Samantha voice preview in that case, still without a microphone.
    if try AVAudioFile(forReading: wav).length == 0 {
        let assets = URL(fileURLWithPath: "/System/Library/AssetsV2/com_apple_MobileAsset_TTSAXResourceModelAssets")
        let preview = try #require(FileManager.default.contentsOfDirectory(at: assets, includingPropertiesForKeys: nil)
            .map { $0.appendingPathComponent("AssetData/Contents/com.apple.voice.compact.en-US.Samantha.caf") }
            .first { FileManager.default.fileExists(atPath: $0.path) })
        let convert = Process()
        convert.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
        convert.arguments = ["-f", "WAVE", "-d", "LEI16@24000", preview.path, wav.path]
        try convert.run()
        convert.waitUntilExit()
        try #require(convert.terminationStatus == 0)
    }
    let file = try AVAudioFile(forReading: wav, commonFormat: .pcmFormatInt16, interleaved: false)
    try #require(file.length > 0)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
    try file.read(into: buffer)
    let samples = try #require(buffer.int16ChannelData?[0])
    return Data(bytes: samples, count: Int(buffer.frameLength) * 2)
}

private func tone(frames: Int, amplitude: Double = 8_000, frequency: Double = 900) -> Data {
    (0..<frames).map { Int16(amplitude * sin(Double($0) * 2 * .pi * frequency / 24_000)) }
        .withUnsafeBytes { Data($0) }
}

@Test func adaptiveMatchingUsesCleanSpeechAndChecksForLateInterference() async throws {
    let clean = try samanthaSpeech.get()
    #expect(await QuietRoomAnalysis.allowsUnmatchedTranscription(pcm: clean))

    // A quiet 40 ms click in the opening pause precedes otherwise clear speech.
    var opening = Data(count: 48_000)
    opening.replaceSubrange(12_000..<13_920, with: tone(frames: 960, amplitude: 600, frequency: 750))
    let clickThenSpeech = opening + clean
    #expect(await QuietRoomAnalysis.allowsUnmatchedTranscription(pcm: clickThenSpeech))

    let interrupted = clean + tone(frames: 12_000)
    #expect(!(await QuietRoomAnalysis.allowsUnmatchedTranscription(pcm: interrupted)))
    guard case .vocalInterference = await QuietRoomAnalysis.analyze(pcm: interrupted) else {
        Issue.record("The 500 ms alarm must still be detectable after the key-up trim")
        return
    }
}

@Test func clearSpeechOverSteadyFanNoise() async throws {
    var speech = try samanthaSpeech.get()
    // Seeded white noise through a one-pole low-pass filter, scaled to RMS 400.
    var seed: UInt32 = 42
    var low = 0.0
    let fan = (0..<speech.count / 2).map { _ in
        seed = 1_664_525 &* seed &+ 1_013_904_223
        low += 0.04 * (Double(seed) / Double(UInt32.max) - 0.5 - low)
        return low
    }
    let scale = 400 / sqrt(fan.reduce(0.0) { $0 + $1 * $1 } / Double(fan.count))
    speech.withUnsafeMutableBytes { bytes in
        let samples = bytes.bindMemory(to: Int16.self)
        for i in samples.indices {
            samples[i] = Int16(clamping: Int(samples[i]) + Int(fan[i] * scale))
        }
    }
    #expect(await QuietRoomAnalysis.analyze(pcm: speech) == .clean)
}

@Test func briskSpeechDoesNotNeedAPauseEveryThreeSeconds() async throws {
    let speech = try samanthaSpeech.get()
    // Remove quiet gaps, then join two phrases without a pause.
    var phrase = Data()
    for start in stride(from: 0, through: speech.count - 960, by: 960) {
        let block = speech[start..<(start + 960)]
        if block.withUnsafeBytes({ $0.bindMemory(to: Int16.self).contains { abs(Int($0)) > 1_200 } }) {
            phrase.append(block)
        }
    }
    let brisk = Data(count: 24_000) + phrase + phrase
    #expect(await QuietRoomAnalysis.analyze(pcm: brisk) == .clean)
}

@Test func trailingKeyUpClickDoesNotRejectCleanSpeech() async throws {
    let speech = try samanthaSpeech.get()
    let click = tone(frames: 1_920, frequency: 1_600)
    #expect(await QuietRoomAnalysis.analyze(pcm: speech + click) == .clean)
}

@Test func longerTrimSeparatesAnAlarmFromSpeechInTheSameWindow() async throws {
    // End speech at 3.25 s so the live classifier has already seen the first
    // 250 ms of the alarm when finish asks for a longer trim.
    let speech = try samanthaSpeech.get().prefix(156_000)
    let trimmed = await QuietRoomAnalysis.analyze(pcm: speech + tone(frames: 12_000), trimTailMilliseconds: 500)
    #expect(trimmed == .clean)
    let audible = await QuietRoomAnalysis.analyze(pcm: speech + tone(frames: 20_400), trimTailMilliseconds: 500)
    guard case .vocalInterference = audible else {
        Issue.record("The 350 ms of alarm before the cutoff must be detected")
        return
    }
}

@Test func streamingDetectsInterferenceBeforeStop() async throws {
    func stream(_ pcm: Data) -> AcousticMonitor {
        let monitor = AcousticMonitor()
        for start in stride(from: 0, to: pcm.count, by: 4_096) {
            monitor.append(pcm24k: pcm[start..<min(start + 4_096, pcm.count)])
        }
        return monitor
    }

    let speech = try samanthaSpeech.get()
    let clean = stream(speech)
    #expect(await clean.finish() == .clean)
    #expect(!clean.hasLiveInterference)
    #expect(clean.liveInterferenceReason == nil)

    let interrupted = stream(speech + tone(frames: 24_000) + speech)
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while !interrupted.hasLiveInterference, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(interrupted.hasLiveInterference)
    #expect(interrupted.liveInterferenceReason != nil)
    guard case .vocalInterference = await interrupted.finish() else {
        Issue.record("The mid-recording alarm must be present in the final verdict")
        return
    }
}

@Test func cancellationPreventsQueuedOrCachedApproval() async throws {
    let speech = try samanthaSpeech.get()
    let queued = AcousticMonitor()
    queued.append(pcm24k: speech)
    queued.cancel()
    queued.append(pcm24k: speech)
    #expect(await queued.finish() == .insufficientEvidence)

    let completed = AcousticMonitor()
    completed.append(pcm24k: speech)
    #expect(await completed.finish() == .clean)
    completed.cancel()
    #expect(await completed.finish() == .insufficientEvidence)
}

@Test func playbackLeaksUnlessRoutedToHeadphonesOrInactive() {
    #expect(PlaybackContext(isOutputActive: true, isHeadphones: false).mayLeakIntoMicrophone)
    #expect(!PlaybackContext(isOutputActive: true, isHeadphones: true).mayLeakIntoMicrophone)
    #expect(!PlaybackContext(isOutputActive: false, isHeadphones: false).mayLeakIntoMicrophone)
    #expect(!PlaybackContext(isOutputActive: false, isHeadphones: true).mayLeakIntoMicrophone)
}

@Test func aSoundProcessWhoseStateCannotBeReadCountsAsPlayback() {
    let own: SystemAudioPlayback.AudioProcess = (pid: 7, runsOutput: 1), silent: SystemAudioPlayback.AudioProcess = (pid: 8, runsOutput: 0)
    #expect(!SystemAudioPlayback.mayPlay([own, silent], besides: 7))
    #expect(SystemAudioPlayback.mayPlay([own, silent, (pid: 9, runsOutput: 1)], besides: 7))
    #expect(SystemAudioPlayback.mayPlay([own, silent, (pid: 9, runsOutput: nil)], besides: 7))
    #expect(SystemAudioPlayback.mayPlay([silent, (pid: nil, runsOutput: 1)], besides: 7))
    #expect(SystemAudioPlayback.mayPlay(nil, besides: 7))
}

@Test func insufficientAcousticEvidenceRequiresVoiceMatching() async {
    for data in [Data(), Data(repeating: 0, count: 48_000), Data(repeating: 5, count: 9_600)] {
        #expect(await QuietRoomAnalysis.analyze(pcm: data) == .insufficientEvidence)
    }
}
