import AVFoundation
import Foundation
import Testing
@testable import SpeakWayCore

private func samplePCM(seconds: Double = 2, amplitude: Int16 = 1_600) -> Data {
    let count = Int(seconds * 24_000)
    var pcm = Data(capacity: count * 2)
    for index in 0..<count {
        var sample = (index % 48 < 24 ? amplitude : -amplitude).littleEndian
        Swift.withUnsafeBytes(of: &sample) { pcm.append(contentsOf: $0) }
    }
    return pcm
}

private struct LegacyVoiceProfile: Codable {
    let createdAt: Date
    let pcm: Data
}

private func tonePCM(seconds: Int, frequency: Double, amplitude: Double) -> Data {
    let frameCount = seconds * VoiceProfile.sampleRate
    var pcm = Data(capacity: frameCount * 2)
    for frame in 0..<frameCount {
        var sample = Int16((amplitude * sin(2 * .pi * frequency * Double(frame) / Double(VoiceProfile.sampleRate))).rounded()).littleEndian
        Swift.withUnsafeBytes(of: &sample) { pcm.append(contentsOf: $0) }
    }
    return pcm
}

private func silentAndVoicedPCM(voiced: Data, leadingSilenceSeconds: Int) -> Data {
    Data(repeating: 0, count: leadingSilenceSeconds * VoiceProfile.sampleRate * 2) + voiced
}

@Test(arguments: [1, 9])
func microphoneConversionPreservesVoiceWithAdditionalProcessingChannels(channels: Int) throws {
    let layout = try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | AudioChannelLayoutTag(channels)))
    let input = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                         interleaved: false, channelLayout: layout))
    let output = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000, channels: 1, interleaved: true))
    let converter = try #require(MicrophoneAudio.converter(from: input, to: output))
    var pcm = Data()
    for chunk in 0..<24 {
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: input, frameCapacity: 4096))
        buffer.frameLength = 4096
        for channel in 0..<channels {
            for frame in 0..<4096 {
                let time = Double(chunk * 4096 + frame) / 48_000
                // Channel zero is the microphone. Extra channels must not replace or mix into it.
                buffer.floatChannelData![channel][frame] = Float(channel == 0
                    ? 0.12 * sin(2 * .pi * 220 * time) : 0.8 * sin(2 * .pi * 880 * time))
            }
        }
        let converted = try #require(AVAudioPCMBuffer(pcmFormat: output, frameCapacity: 2080))
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: converted, error: &error) { _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true; state.pointee = .haveData; return buffer
        }
        if let error { throw error }
        #expect(status != .error)
        pcm.append(Data(bytes: converted.int16ChannelData![0], count: Int(converted.frameLength) * 2))
    }
    // Independent expected RMS for a 0.12-amplitude sine, after float-to-PCM16 conversion.
    let energy = pcm.withUnsafeBytes { bytes in
        bytes.bindMemory(to: Int16.self).reduce(0.0) { $0 + pow(Double($1), 2) }
    }
    let rms = sqrt(energy / Double(pcm.count / 2))
    #expect((2700...2900).contains(rms))
    #expect(try VoiceProfile(pcm: pcm).duration >= 2)
}

@Test func voiceProfileRejectsUnusableSamplesAndKeepsTheEightSecondEnrollmentTarget() throws {
    let profile = try VoiceProfile(pcm: samplePCM(seconds: 8), createdAt: Date(timeIntervalSince1970: 1_700_000_000))
    #expect(profile.duration == 8)
    #expect(profile.wavData.prefix(4) == Data("RIFF".utf8))
    #expect(Array(profile.wavData[22..<28]) == [1, 0, 0xc0, 0x5d, 0, 0])
    #expect(Array(profile.wavData[34..<36]) == [16, 0])
    #expect(profile.wavData.suffix(profile.pcm.count) == profile.pcm)
    let padded = Data([0, 0]) + samplePCM() + Data([0, 0])
    let offsetPCM = padded.dropFirst(2).dropLast(2)
    #expect(offsetPCM.startIndex != 0)
    #expect(try VoiceProfile(pcm: offsetPCM).duration == 2)

    let silent = Data(repeating: 0, count: 96_000)
    let clipped = samplePCM(seconds: 2, amplitude: .max)
    var constant = Data(capacity: 96_000)
    for _ in 0..<48_000 { constant.append(contentsOf: [0xe8, 0x03]) }
    for invalid in [Data(), samplePCM(seconds: 2) + Data([1]), samplePCM(seconds: 1), samplePCM(seconds: 11), silent, clipped, constant] {
        #expect(throws: (any Error).self) { try VoiceProfile(pcm: invalid) }
    }
}

@Test func legacyProfileLoadsAsOriginalAndPreservesOtherSlotsAcrossUpdates() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = VoiceProfileStore(directory: directory)
    let original = try VoiceProfile(pcm: samplePCM(), createdAt: Date(timeIntervalSince1970: 1_700_000_000.25))
    let english = try VoiceProfile(pcm: samplePCM(amplitude: 2_100), createdAt: Date(timeIntervalSince1970: 1_700_000_001))
    let replacementEnglish = try VoiceProfile(pcm: samplePCM(amplitude: 2_400), createdAt: Date(timeIntervalSince1970: 1_700_000_002))
    let korean = try VoiceProfile(pcm: samplePCM(amplitude: 2_700), createdAt: Date(timeIntervalSince1970: 1_700_000_003))
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let savedFile = directory.appendingPathComponent("voice-profile.json")
    let legacyBytes = try JSONEncoder().encode(LegacyVoiceProfile(createdAt: original.createdAt, pcm: original.pcm))
    try legacyBytes.write(to: savedFile)

    var samples = try store.load()
    #expect(samples[.original] == original)
    #expect(samples[.english] == nil && samples[.korean] == nil)
    #expect(try Data(contentsOf: savedFile) == legacyBytes)

    samples[.english] = english
    samples[.korean] = korean
    try store.save(samples)
    samples = try store.load()
    #expect(samples[.original] == original)
    #expect(samples[.english] == english)
    #expect(samples[.korean] == korean)

    samples[.english] = replacementEnglish
    try store.save(samples)
    samples = try store.load()
    #expect(samples[.english] == replacementEnglish)
    #expect(samples[.korean] == korean && samples[.original] == original)

    samples[.korean] = nil
    try store.save(samples)
    samples = try store.load()
    #expect(samples[.korean] == nil)
    #expect(samples[.english] == replacementEnglish && samples[.original] == original)

    samples[.original] = nil
    try store.save(samples)
    samples = try store.load()
    #expect(samples[.original] == nil && samples[.english] == replacementEnglish)

    samples[.english] = nil
    try store.save(samples)
    #expect(samples.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: savedFile.path))
    #expect(try store.load().isEmpty)
}

@Test func profileStoreUsesOwnerOnlyPermissionsAndRejectsCorruptUnknownVersionAndSlot() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = VoiceProfileStore(directory: directory)
    var samples = VoiceSamples()
    samples[.english] = try VoiceProfile(pcm: samplePCM(), createdAt: Date(timeIntervalSince1970: 1_700_000_000.25))

    #expect(try store.load().isEmpty)
    try store.save(samples)
    #expect(try store.load() == samples)
    let directoryMode = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int
    #expect(directoryMode == 0o700)
    let savedFile = try #require(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
    let fileMode = try FileManager.default.attributesOfItem(atPath: savedFile.path)[.posixPermissions] as? Int
    #expect(fileMode == 0o600)

    try Data("not a profile".utf8).write(to: savedFile, options: .atomic)
    #expect(throws: (any Error).self) { try store.load() }

    let storedSample = ["createdAt": 0, "pcm": samplePCM().base64EncodedString()] as [String: Any]
    let unknownVersion = try JSONSerialization.data(withJSONObject: ["version": 2, "samples": ["english": storedSample]])
    try unknownVersion.write(to: savedFile, options: .atomic)
    #expect(throws: (any Error).self) { try store.load() }

    let fractionalVersion = try JSONSerialization.data(withJSONObject: ["version": 1.5, "samples": ["english": storedSample]])
    try fractionalVersion.write(to: savedFile, options: .atomic)
    #expect(throws: (any Error).self) { try store.load() }

    let unknownSlot = try JSONSerialization.data(withJSONObject: ["version": 1, "samples": ["spanish": storedSample]])
    try unknownSlot.write(to: savedFile, options: .atomic)
    #expect(throws: (any Error).self) { try store.load() }

    try store.delete()
    #expect(try store.load().isEmpty)
}

@Test func voiceSamplesPreferTheRequestedLanguageAndCombineVoicedExcerpts() throws {
    let original = try VoiceProfile(pcm: samplePCM(amplitude: 900))
    let englishVoice = tonePCM(seconds: 4, frequency: 220, amplitude: 4_000)
    let koreanVoice = tonePCM(seconds: 4, frequency: 330, amplitude: 2_000)
    let english = try VoiceProfile(pcm: silentAndVoicedPCM(voiced: englishVoice, leadingSilenceSeconds: 4))
    let korean = try VoiceProfile(pcm: silentAndVoicedPCM(voiced: koreanVoice, leadingSilenceSeconds: 0) + Data(repeating: 0, count: 4 * VoiceProfile.sampleRate * 2))

    var samples = VoiceSamples()
    samples[.original] = original
    samples[.english] = english
    samples[.korean] = korean
    #expect(try samples.reference(for: "en-US") == english)
    #expect(try samples.reference(for: "ko-KR") == korean)

    let mixed = try #require(try samples.reference(for: "ko-en"))
    #expect(mixed.pcm == englishVoice + koreanVoice)
    #expect((2.0...8.0).contains(mixed.duration))
    #expect(mixed.duration <= Double(VoiceProfile.maximumSeconds))

    samples[.english] = nil
    #expect(try samples.reference(for: "en-US") == original)
    #expect(try samples.reference(for: "ko-en") == original)
    samples[.original] = nil
    #expect(try samples.reference(for: "en-US") == korean)

    var empty = VoiceSamples()
    #expect(try empty.reference(for: "auto") == nil)
    empty[.english] = english
    #expect(try empty.reference(for: "auto") == english)
}

@Test func mixedReferenceAvoidsAClippedPeakInsideAValidSavedSample() throws {
    let fullTone = tonePCM(seconds: 8, frequency: 220, amplitude: 5_000)
    var clippedRun = Data(capacity: 960 * 2)
    for _ in 0..<960 { clippedRun.append(contentsOf: [0xff, 0x7f]) }
    var localizedClipping = fullTone
    localizedClipping.replaceSubrange(0..<clippedRun.count, with: clippedRun)
    let english = try VoiceProfile(pcm: localizedClipping)
    let korean = try VoiceProfile(pcm: tonePCM(seconds: 4, frequency: 330, amplitude: 2_000))
    var samples = VoiceSamples()
    samples[.english] = english
    samples[.korean] = korean

    let mixed = try #require(try samples.reference(for: "auto"))
    #expect(mixed.duration == 8)
    #expect(mixed.pcm.range(of: clippedRun) == nil)

    // The whole sample is valid, but all audible four-second windows include
    // too much clipping. Keep a shorter clear excerpt instead of its silent half.
    let silentHalf = Data(repeating: 0, count: 4 * 24_000 * 2)
    let shortSpeech = fullTone.prefix(silentHalf.count - clippedRun.count)
    samples[.english] = try VoiceProfile(pcm: silentHalf + clippedRun + shortSpeech)
    let shorterMix = try #require(try samples.reference(for: "auto"))
    let englishExcerpt = Data(shorterMix.pcm.dropLast(korean.pcm.count))
    let usableEnglish = try VoiceProfile(pcm: englishExcerpt)
    #expect((2.0...4.0).contains(usableEnglish.duration))
    #expect(shorterMix.pcm.suffix(korean.pcm.count) == korean.pcm)

    // A valid overall level can come entirely from a brief distorted peak.
    // The healthy other language must not conceal an unusable contribution.
    samples[.english] = try VoiceProfile(pcm: clippedRun + Data(repeating: 0, count: 8 * 24_000 * 2 - clippedRun.count))
    #expect(throws: (any Error).self) { try samples.reference(for: "auto") }
}

@Test func diarizedRequestSendsWavReferenceAndOnlySupportedFields() throws {
    var samples = VoiceSamples()
    samples[.english] = try VoiceProfile(pcm: samplePCM(seconds: 4, amplitude: 1_200))
    samples[.korean] = try VoiceProfile(pcm: samplePCM(seconds: 4, amplitude: 1_900))
    let profile = try #require(try samples.reference(for: "ko-en"))
    let recording = samplePCM(seconds: 1)
    let request = try SpeakerTranscription.makeRequest(pcm: recording, profile: profile, key: " test-key ", locale: "en-US")
    #expect(request.url?.absoluteString == "https://api.openai.com/v1/audio/transcriptions" && request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
    let boundary = try #require(request.value(forHTTPHeaderField: "Content-Type")?.components(separatedBy: "boundary=").last)
    let body = try #require(request.httpBody)
    let filePart = try #require(body.range(of: Data("Content-Disposition: form-data; name=\"file\"".utf8)))
    let fields = String(decoding: body[..<filePart.lowerBound], as: UTF8.self)
    #expect(fields.contains("name=\"model\"\r\n\r\ngpt-4o-transcribe-diarize"))
    #expect(fields.contains("name=\"response_format\"\r\n\r\ndiarized_json"))
    #expect(fields.contains("name=\"chunking_strategy\"\r\n\r\nauto"))
    #expect(fields.contains("name=\"known_speaker_names[]\"\r\n\r\nme"))
    #expect(fields.components(separatedBy: "name=\"known_speaker_names[]\"").count - 1 == 1)
    #expect(fields.components(separatedBy: "name=\"known_speaker_references[]\"").count - 1 == 1)
    #expect(fields.contains("name=\"language\"\r\n\r\nen"))
    #expect(!fields.contains("name=\"prompt\"") && !fields.contains("name=\"languages\""))
    #expect(!fields.contains("timestamp_granularities") && fields.contains("--\(boundary)"))

    let referenceField = try #require(fields.range(of: "name=\"known_speaker_references[]\"\r\n\r\n"))
    let reference = String(fields[referenceField.upperBound...]).components(separatedBy: "\r\n")[0]
    let encoded = try #require(reference.split(separator: ",", maxSplits: 1).last)
    #expect(reference.hasPrefix("data:audio/wav;base64,"))
    #expect(Data(base64Encoded: String(encoded)) == profile.wavData)
    #expect(body.range(of: Data("RIFF".utf8)) != nil)

    for locale in ["ko-en", "auto"] {
        let bilingual = try SpeakerTranscription.makeRequest(pcm: recording, profile: profile, key: "key", locale: locale)
        let multipart = String(decoding: try #require(bilingual.httpBody), as: UTF8.self)
        #expect(!multipart.contains("name=\"language\""))
        #expect(!multipart.contains("name=\"languages\""))
    }
    #expect(throws: (any Error).self) { try SpeakerTranscription.makeRequest(pcm: Data(), profile: profile, key: "key", locale: "en-US") }
    let overLimit = Data(repeating: 1, count: 24_000 * 2 * 310 + 2)
    #expect(throws: (any Error).self) { try SpeakerTranscription.makeRequest(pcm: overLimit, profile: profile, key: "key", locale: "en-US") }
}

@Test func diarizedResponseKeepsOnlyExplicitMatchedKoreanAndEnglishSegments() throws {
    let response = Data(#"{"text":"UNFILTERED: include every voice","duration":3.4,"segments":[{"speaker":"speaker_0","text":"Video voice first","start":0,"end":0.8},{"speaker":"me","text":"안녕하세요","start":1,"end":1.5},{"speaker":"speaker_1","text":"Someone nearby","start":1.7,"end":2.1},{"speaker":"me","text":"the meeting is tomorrow.","start":2.2,"end":3.1}]}"#.utf8)
    let result = try SpeakerTranscription.decodeResponse(response)
    #expect(result.text == "안녕하세요 the meeting is tomorrow.")
    #expect(result.audioSeconds == 3.4)
}

@Test func diarizedResponseFailsClosedForMissingMatchesLabelsMalformedOrderAndOverlap() throws {
    let noMatch = Data(#"{"segments":[{"speaker":"speaker_0","text":"Other person","start":0,"end":1}]}"#.utf8)
    let overallTextOnly = Data(#"{"text":"UNFILTERED words without labels"}"#.utf8)
    let missingLabel = Data(#"{"segments":[{"text":"Unnamed words","start":0,"end":1}]}"#.utf8)
    let malformed = Data(#"{"segments":[{"speaker":"me","text":"Bad time","start":2,"end":1}]}"#.utf8)
    let outOfOrder = Data(#"{"segments":[{"speaker":"speaker_0","text":"First","start":2,"end":3},{"speaker":"me","text":"Second","start":1,"end":1.5}]}"#.utf8)
    for response in [noMatch, overallTextOnly, missingLabel, malformed, outOfOrder] {
        #expect(throws: (any Error).self) { try SpeakerTranscription.decodeResponse(response) }
    }

    let partiallyOverlapped = Data(#"{"segments":[{"speaker":"me","text":"ambiguous words","start":0,"end":1.1},{"speaker":"speaker_1","text":"nearby overlap","start":0.9,"end":1.2},{"speaker":"me","text":"keep these words","start":1.3,"end":2}]}"#.utf8)
    #expect(try SpeakerTranscription.decodeResponse(partiallyOverlapped).text == "keep these words")
    let onlyOverlap = Data(#"{"segments":[{"speaker":"me","text":"ambiguous words","start":0,"end":1.1},{"speaker":"speaker_1","text":"nearby overlap","start":0.9,"end":1.2}]}"#.utf8)
    #expect(throws: (any Error).self) { try SpeakerTranscription.decodeResponse(onlyOverlap) }
}

@Test func onlyMyVoiceSettingsMigrateDefaultOffAndExplainFinishTimeAudioTransfer() throws {
    let oldSettings = Data(#"{"textPolicyVersion":1,"languagePolicyVersion":1,"autoInsert":false}"#.utf8)
    var settings = try JSONDecoder().decode(Settings.self, from: oldSettings)
    #expect(!settings.onlyMyVoice && !settings.autoInsert)
    settings.onlyMyVoice = true
    let restored = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings))
    #expect(restored.onlyMyVoice && !restored.autoInsert)
    #expect(restored.privacySummary.contains("voice sample and recording are sent to OpenAI after you finish speaking"))
}
