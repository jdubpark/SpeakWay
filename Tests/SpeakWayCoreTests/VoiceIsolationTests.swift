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

private func expectAAC(_ audio: Data, seconds: Double, silenceAtEachEnd: Double) throws {
    // Account for Core Audio's ~20 KB M4A header overhead plus ~48 kbps AAC payload.
    #expect(audio.count < 22_000 + Int(seconds * 8_000))
    #expect(audio.count < Int(seconds * 48_000))
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
    defer { try? FileManager.default.removeItem(at: url) }
    try audio.write(to: url)
    let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
    #expect(file.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatMPEG4AAC)
    #expect(file.fileFormat.sampleRate == 16_000 && file.fileFormat.channelCount == 1)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
    defer { withExtendedLifetime(buffer) {} }
    try file.read(into: buffer)
    let channel = try #require(buffer.int16ChannelData?[0])
    let samples = UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
    let first = try #require(samples.firstIndex { abs(Int($0)) > 500 })
    let last = try #require(samples.lastIndex { abs(Int($0)) > 500 })
    let padding = Int(silenceAtEachEnd * 16_000)
    // Allow one AAC-LC frame for encoder padding and the edges of the tone.
    #expect(abs(samples.count - Int(seconds * 16_000)) <= 1024)
    #expect(abs(first - padding) <= 1024)
    #expect(abs(samples.count - last - 1 - padding) <= 1024)
}

@Test func diarizedRequestTrimsOnlyTheRecordingAndSendsAACWithSupportedFields() async throws {
    let silence = Data(repeating: 0, count: 48_000)
    var samples = VoiceSamples()
    samples[.english] = try VoiceProfile(pcm: silence + samplePCM(seconds: 3, amplitude: 1_200))
    samples[.korean] = try VoiceProfile(pcm: samplePCM(seconds: 3, amplitude: 1_900) + silence)
    let cached = try #require(try VoiceReferenceCache().reference(for: samples, locale: "ko-en"))
    let profile = cached.profile
    let padding = Data(repeating: 0, count: 15 * 48_000)
    let recording = padding + samplePCM(seconds: 1) + padding
    let upload = try await SpeakerTranscription.match(profile).prepare(
        pcm: recording, key: " test-key ", locale: "en-US", cachedReference: cached)
    let request = upload.request
    // The 31-second input becomes 1 second of speech with 200 ms on either side.
    let sentRecordingBytes = 48_000 + 2 * 9_600
    #expect(upload.sentPCMBytes == sentRecordingBytes + profile.pcm.count)
    #expect(upload.modelName == "gpt-4o-transcribe-diarize")
    #expect(throws: (any Error).self) { try upload.transcript(from: Data(#"{"text":"uncertain speaker"}"#.utf8)) }
    #expect(request.url?.absoluteString == "https://api.openai.com/v1/audio/transcriptions" && request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
    let boundary = try #require(request.value(forHTTPHeaderField: "Content-Type")?.components(separatedBy: "boundary=").last)
    let body = try #require(request.httpBody)
    let filePart = try #require(body.range(of: Data("Content-Disposition: form-data; name=\"file\"".utf8)))
    let fields = String(decoding: body[..<filePart.lowerBound], as: UTF8.self)
    #expect(fields.contains("name=\"model\"\r\n\r\ngpt-4o-transcribe-diarize"))
    #expect(fields.contains("name=\"response_format\"\r\n\r\ndiarized_json"))
    #expect(!fields.contains("name=\"chunking_strategy\""))
    #expect(fields.contains("name=\"known_speaker_names[]\"\r\n\r\nme"))
    #expect(fields.components(separatedBy: "name=\"known_speaker_names[]\"").count - 1 == 1)
    #expect(fields.components(separatedBy: "name=\"known_speaker_references[]\"").count - 1 == 1)
    #expect(fields.contains("name=\"language\"\r\n\r\nen"))
    #expect(!fields.contains("name=\"prompt\"") && !fields.contains("name=\"languages\""))
    #expect(!fields.contains("timestamp_granularities") && fields.contains("--\(boundary)"))

    let referenceField = try #require(fields.range(of: "name=\"known_speaker_references[]\"\r\n\r\n"))
    let reference = String(fields[referenceField.upperBound...]).components(separatedBy: "\r\n")[0]
    let matchesCache = reference == cached.dataURL
    #expect(matchesCache)
    let encoded = try #require(reference.split(separator: ",", maxSplits: 1).last)
    let referenceAudio = try #require(Data(base64Encoded: String(encoded)))
    let referenceType = reference.prefix(while: { $0 != "," })
    #expect(referenceType == "data:audio/mp4;base64")
    let fileHeaders = Data("filename=\"recording.m4a\"\r\nContent-Type: audio/mp4\r\n\r\n".utf8)
    let audioStart = try #require(body.range(of: fileHeaders)?.upperBound)
    let audioEnd = body.endIndex - Data("\r\n--\(boundary)--\r\n".utf8).count
    let recordingAudio = body[audioStart..<audioEnd]
    #expect(body.count < upload.sentPCMBytes / 3)
    try expectAAC(referenceAudio, seconds: 8, silenceAtEachEnd: 1)
    try expectAAC(recordingAudio, seconds: 1.4, silenceAtEachEnd: 0.2)
}

@Test(arguments: [(2_000, 120), (8_000, 320)])
func uploadTrimsEdgesAtTheRMSFloorOrFourPercentOfPeak(peak: Int16, threshold: Int16) throws {
    let edge = samplePCM(seconds: 1, amplitude: threshold)
    let soft = samplePCM(seconds: 0.5, amplitude: threshold + 1)
    let middle = soft + Data(count: 48_000) + samplePCM(seconds: 0.5, amplitude: peak)
    // Start on an odd byte to cover sliced PCM. Keep the quiet passage between voiced windows.
    let pcm = (Data([0]) + edge + middle + edge).dropFirst()
    let upload = try UploadAudio(pcm: pcm, trimSilence: true)
    #expect(upload.effectivePCMBytes == middle.count + 2 * 9_600)
}

@Test func diarizedRequestKeepsSilenceAndHonorsLanguageChunkingAndSizeLimits() async throws {
    let profile = try VoiceProfile(pcm: samplePCM())
    let recording = samplePCM(seconds: 1)
    for locale in ["ko-en", "auto"] {
        let bilingual = try await SpeakerTranscription.match(profile).prepare(pcm: recording, key: "key", locale: locale)
        let multipart = String(decoding: try #require(bilingual.request.httpBody), as: UTF8.self)
        #expect(!multipart.contains("name=\"language\""))
        #expect(!multipart.contains("name=\"languages\""))
    }
    let thirtySeconds = Data(repeating: 0, count: 30 * 24_000 * 2)
    for (pcm, needsChunking) in [(thirtySeconds, false), (thirtySeconds + Data([0, 0]), true)] {
        let turn = try await SpeakerTranscription.match(profile).prepare(pcm: pcm, key: "key", locale: "auto")
        let payload = try #require(turn.request.httpBody)
        #expect(turn.sentPCMBytes == pcm.count + profile.pcm.count)
        let file = try #require(payload.range(of: Data("name=\"file\"".utf8)))
        let fileStart = try #require(payload[file.upperBound...].range(of: Data("\r\n\r\n".utf8))?.upperBound)
        let fileEnd = try #require(payload.range(of: Data("\r\n--".utf8), options: .backwards)?.lowerBound)
        #expect(fileEnd > fileStart)
        #expect((payload.range(of: Data("name=\"chunking_strategy\"\r\n\r\nauto".utf8)) != nil) == needsChunking)
    }
    // A very short input can be smaller as WAV than the compressed container's headers.
    let shortRecording = recording.prefix(2)
    let shortRequest = try await SpeakerTranscription.match(profile).prepare(pcm: shortRecording, key: "key", locale: "en-US")
    let shortBody = try #require(shortRequest.request.httpBody)
    let wavHeaders = Data("filename=\"recording.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8)
    #expect(shortBody.range(of: try wavHeaders + PCM24KMonoWAV.data(from: shortRecording)) != nil)
    let overLimit = Data(repeating: 1, count: 24_000 * 2 * 310 + 2)
    for invalid in [Data(), recording + Data([1]), overLimit] {
        await #expect(throws: (any Error).self) {
            try await SpeakerTranscription.match(profile).prepare(pcm: invalid, key: "key", locale: "en-US")
        }
    }
}

@Test func voiceReferenceCacheTracksLocaleAndSampleReplacementAndNeverSendsAStaleVoice() async throws {
    let cache = VoiceReferenceCache()
    var samples = VoiceSamples()
    let english = try VoiceProfile(pcm: samplePCM())
    let korean = try VoiceProfile(pcm: samplePCM(seconds: 3, amplitude: 2_100))
    samples[.english] = english
    samples[.korean] = korean
    let first = try #require(try cache.reference(for: samples, locale: "en-US"))
    #expect(first.profile == english)
    let repeated = try cache.reference(for: samples, locale: "en-US") == first
    #expect(repeated)

    let second = try #require(try cache.reference(for: samples, locale: "ko-KR"))
    #expect(second.profile == korean)
    let replacement = try VoiceProfile(pcm: samplePCM(amplitude: 2_600), createdAt: korean.createdAt)
    samples[.korean] = replacement
    let updated = try #require(try cache.reference(for: samples, locale: "ko-KR"))
    #expect(updated.profile == replacement)
    let changed = updated.dataURL != second.dataURL
    #expect(changed)

    let recording = samplePCM(seconds: 1)
    let upload = try await SpeakerTranscription.match(replacement).prepare(
        pcm: recording, key: "key", locale: "ko-KR", cachedReference: second)
    let body = try #require(upload.request.httpBody)
    #expect(body.range(of: Data(second.dataURL.utf8)) == nil)
    #expect(body.range(of: Data("name=\"known_speaker_references[]\"\r\n\r\ndata:audio/".utf8)) != nil)
    #expect(upload.sentPCMBytes == recording.count + replacement.pcm.count)
    samples[.korean] = nil
    samples[.english] = nil
    #expect(try cache.reference(for: samples, locale: "ko-KR") == nil)
}

@Test func quietRoomTranscriptionOmitsReferenceAndUsesOnlyPlainResponses() async throws {
    let recording = samplePCM(seconds: 1)
    let cached = try CachedVoiceReference(profile: VoiceProfile(pcm: samplePCM()))
    for locale in ["ko-en", "ko-KR", "auto"] {
        let upload = try await SpeakerTranscription.quietRoom.prepare(
            pcm: recording, key: "key", locale: locale, cachedReference: cached)
        let body = try #require(upload.request.httpBody)
        #expect(body.range(of: Data(cached.dataURL.utf8)) == nil)
        let file = try #require(body.range(of: Data("name=\"file\"".utf8)))
        let fields = String(decoding: body[..<file.lowerBound], as: UTF8.self)
        #expect(fields.contains("name=\"model\"\r\n\r\ngpt-transcribe\r\n"))
        #expect(fields.contains("name=\"response_format\"\r\n\r\njson\r\n"))
        #expect(!fields.contains("known_speaker") && !fields.contains("chunking_strategy"))
        #expect(fields.contains("name=\"languages[]\"\r\n\r\nko\r\n") == (locale == "ko-en"))
        #expect(fields.contains("name=\"languages[]\"\r\n\r\nen\r\n") == (locale == "ko-en"))
        #expect(fields.contains("name=\"language\"\r\n\r\nko\r\n") == (locale == "ko-KR"))
        #expect(upload.sentPCMBytes == recording.count && upload.modelName == "gpt-transcribe")
    }
    let upload = try await SpeakerTranscription.quietRoom.prepare(pcm: recording, key: "key", locale: "en-US")
    let response = Data(#"{"text":"Bonjour, 다음 주.","usage":{"type":"duration","seconds":1.0}}"#.utf8)
    #expect(try upload.transcript(from: response) == "Bonjour, 다음 주.")
    #expect(upload.providerDuration(in: response) == 1.0)
    for invalid in [#"{"text":"  "}"#, #"{"error":{"message":"failure"},"text":"details"}"#,
                    #"{"text":"mixed speakers","segments":[]}"#] {
        #expect(throws: (any Error).self) { try upload.transcript(from: Data(invalid.utf8)) }
    }
}

private final class SpeechTestProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        if url.path == "/pending" {
            NotificationCenter.default.post(name: .init(url.absoluteString), object: "started")
            return
        }
        let response: URLResponse
        if url.path == "/non-http" {
            response = URLResponse(url: url, mimeType: nil, expectedContentLength: 2, textEncodingName: nil)
        } else {
            response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("ok".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        NotificationCenter.default.post(name: .init(request.url!.absoluteString), object: "stopped")
    }
}

@Test @MainActor func speechHTTPClientCancelsOnlyThePendingRequestAndRejectsNonHTTPResponses() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [SpeechTestProtocol.self]
    config.timeoutIntervalForResource = 5
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let client = SpeechHTTPClient(session: session)
    let url = URL(string: "https://speech.invalid/pending?\(UUID())")!
    let started = SpeechEvent(), stopped = SpeechEvent()
    let observer = NotificationCenter.default.addObserver(forName: .init(url.absoluteString), object: nil, queue: nil) { note in
        let event = note.object as? String == "started" ? started : stopped
        Task { @MainActor in event.resolve(.success(())) }
    }
    defer { NotificationCenter.default.removeObserver(observer) }
    let pending = Task { try await client.send(URLRequest(url: url)) }
    defer { pending.cancel() }
    try await started.wait(timeout: .seconds(3), message: "The request never started.")
    pending.cancel()
    try await stopped.wait(timeout: .seconds(3), message: "Cancellation never reached the request.")
    do {
        _ = try await pending.value
        Issue.record("A cancelled request returned a response.")
    } catch {
        #expect(error is CancellationError || (error as? URLError)?.code == .cancelled)
    }

    let (data, response) = try await client.send(URLRequest(url: URL(string: "https://speech.invalid/next")!))
    #expect(response.statusCode == 200 && data == Data("ok".utf8))
    do {
        _ = try await client.send(URLRequest(url: URL(string: "https://speech.invalid/non-http")!))
        Issue.record("A non-HTTP response was accepted.")
    } catch SpeakWayError.message(let message) {
        #expect(message == "OpenAI returned an unreadable transcription response. Check your connection and try again.")
    }
}

@Test func diarizedResponseKeepsOnlyExplicitMatchedKoreanAndEnglishSegments() throws {
    let response = Data(#"{"text":"UNFILTERED: include every voice","duration":3.4,"segments":[{"speaker":"speaker_0","text":"Video voice first","start":0,"end":0.8},{"speaker":"me","text":"안녕하세요","start":1,"end":1.5},{"speaker":"speaker_1","text":"Someone nearby","start":1.7,"end":2.1},{"speaker":"me","text":"the meeting is tomorrow.","start":2.2,"end":3.1}]}"#.utf8)
    let result = try SpeakerTranscription.decodeMatchedResponse(response)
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
        #expect(throws: (any Error).self) { try SpeakerTranscription.decodeMatchedResponse(response) }
    }

    let partiallyOverlapped = Data(#"{"segments":[{"speaker":"me","text":"ambiguous words","start":0,"end":1.1},{"speaker":"speaker_1","text":"nearby overlap","start":0.9,"end":1.2},{"speaker":"me","text":"keep these words","start":1.3,"end":2}]}"#.utf8)
    #expect(try SpeakerTranscription.decodeMatchedResponse(partiallyOverlapped).text == "keep these words")
    let onlyOverlap = Data(#"{"segments":[{"speaker":"me","text":"ambiguous words","start":0,"end":1.1},{"speaker":"speaker_1","text":"nearby overlap","start":0.9,"end":1.2}]}"#.utf8)
    #expect(throws: (any Error).self) { try SpeakerTranscription.decodeMatchedResponse(onlyOverlap) }
}

@Test func onlyMyVoiceSettingsMigrateDefaultOffAndExplainFinishTimeAudioTransfer() throws {
    let oldSettings = Data(#"{"textPolicyVersion":1,"languagePolicyVersion":1,"autoInsert":false}"#.utf8)
    let settings = try JSONDecoder().decode(Settings.self, from: oldSettings)
    #expect(!settings.onlyMyVoice && !settings.autoInsert)
    let oldProtectedSettings = Data(#"{"onlyMyVoice":true,"autoInsert":false}"#.utf8)
    var stored = try JSONDecoder().decode(Settings.self, from: oldProtectedSettings)
    #expect(stored.onlyMyVoice && !stored.adaptiveVoiceMatching)
    #expect(stored.privacySummary.contains("only verified speech streams to OpenAI"))
    stored.adaptiveVoiceMatching = true
    let restored = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(stored))
    #expect(restored.onlyMyVoice && restored.adaptiveVoiceMatching && !restored.autoInsert)
    #expect(restored.privacySummary.contains("another person speaking clearly may pass"))
}
