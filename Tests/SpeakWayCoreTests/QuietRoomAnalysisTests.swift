import AVFAudio
import Foundation
import Testing
@testable import SpeakWayCore

@Test func adaptiveMatchingUsesCleanSpeechAndChecksForLateInterference() async throws {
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
    let file = try AVAudioFile(forReading: wav, commonFormat: .pcmFormatInt16, interleaved: false)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
    try file.read(into: buffer)
    let samples = try #require(buffer.int16ChannelData?[0])
    let clean = Data(bytes: samples, count: Int(buffer.frameLength) * 2)
    #expect(await QuietRoomAnalysis.allowsUnmatchedTranscription(pcm: clean))

    // A quiet 40 ms click in the opening pause precedes otherwise clear speech.
    var opening = [Int16](repeating: 0, count: 24_000)
    for frame in 0..<960 {
        opening[6_000 + frame] = Int16(600 * sin(Double(frame) * 2 * .pi * 750 / 24_000))
    }
    let clickThenSpeech = opening.withUnsafeBytes { Data($0) } + clean
    #expect(await QuietRoomAnalysis.allowsUnmatchedTranscription(pcm: clickThenSpeech))

    let alarm = (0..<12_000).map { frame in Int16(8000 * sin(Double(frame) * 2 * .pi * 900 / 24_000)) }
    let interrupted = clean + alarm.withUnsafeBytes { Data($0) }
    #expect(!(await QuietRoomAnalysis.allowsUnmatchedTranscription(pcm: interrupted)))
}

@Test func insufficientAcousticEvidenceRequiresVoiceMatching() async {
    for data in [Data(), Data(repeating: 0, count: 48_000), Data(repeating: 5, count: 9_600)] {
        #expect(!(await QuietRoomAnalysis.allowsUnmatchedTranscription(pcm: data)))
    }
}
