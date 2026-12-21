import Foundation
import Synchronization
import Testing
@testable import SpeakWayCore

struct LocalSpeakerGateTests {
    @Test func streamsWithPreRollAcrossUnalignedChunksAndBriefDips() async {
        let output = GateOutput()
        let gate = output.makeGate()
        let preRoll = tone(160, amplitude: 100)
        let speech = tone(900)
        let pcm = tone(140, amplitude: 40) + preRoll + speech
        // Split both frames and individual Int16 samples across calls.
        for start in stride(from: 0, to: pcm.count, by: 1_477) {
            await gate.append(pcm24k: pcm[start..<min(start + 1_477, pcm.count)])
        }
        #expect(output.audio == preRoll + speech)
        let continuation = silence(100) + tone(500)
        await gate.append(pcm24k: continuation)
        let expected = preRoll + speech + continuation
        #expect(output.audio == expected)
        let snapshot = await gate.snapshot()
        #expect(snapshot.verifiedBytes == expected.count)
        #expect(snapshot.evaluatedWindows == 2)
        #expect(snapshot.minSpeechSimilarity > 0.99)
        let outcome = await gate.finish()
        #expect(outcome == .verified(verifiedBytes: expected.count, allSpeechVerified: true,
                                     rejectedOtherSpeaker: false, hasAmbiguousSpeech: false,
                                     maxSimilarity: snapshot.maxSimilarity))
        #expect(output.audio == expected)
    }

    @Test func verifiedStepsAndPartialFinalFrameUseRollingContext() async {
        let engine = ToneEngine()
        let output = GateOutput()
        let gate = output.makeGate(engine: engine)
        let speech = tone(1_965)
        await gate.append(pcm24k: speech)
        #expect(output.audio == speech.prefix(1_900 * 48))
        _ = await gate.finish()
        #expect(output.audio == speech)
        // The 65 ms tail must be scored with the preceding speech, and each 500 ms verified step
        // checks both the rolling context and the newly arrived 500 ms speech step.
        let sizes = await engine.windowSizes
        #expect(sizes == [14_400, 22_400, 8_000, 24_000, 8_000, 24_000])
    }

    @Test func zeroPauseSpeakerSwitchAtEqualVolumeIsRejected() async {
        let output = GateOutput()
        let gate = output.makeGate()
        let user = tone(900, amplitude: 6_000)
        let other = tone(500, user: 0, amplitude: 6_000)
        await gate.append(pcm24k: user + other)
        let snapshot = await gate.snapshot()
        #expect(snapshot.rejectedOtherSpeaker)
        #expect(output.audio == user)
        let outcome = await gate.finish()
        #expect(outcome == .verified(verifiedBytes: user.count, allSpeechVerified: false,
                                     rejectedOtherSpeaker: true, hasAmbiguousSpeech: false,
                                     maxSimilarity: snapshot.maxSimilarity))
    }

    @Test func shortOtherSpeakerTailInsideHangoverIsRejected() async {
        let output = GateOutput()
        let gate = output.makeGate()
        let user = tone(900, amplitude: 6_000)
        // 200 ms of another speaker immediately following verified speech (no pause).
        let otherTail = tone(200, user: 0, amplitude: 6_000)
        await gate.append(pcm24k: user + otherTail)
        let outcome = await gate.finish()
        #expect(output.audio == user)
        guard case .verified(let bytes, let allVerified, let rejectedOther, false, _) = outcome else {
            Issue.record("Expected verified user prefix with rejected other tail, got \(outcome)")
            return
        }
        #expect(bytes == user.count && !allVerified && rejectedOther)
    }

    @Test func ambiguousMiddleSentenceEscalatesInsteadOfSilentlyDropping() async {
        let output = GateOutput()
        let gate = output.makeGate()
        let first = tone(1_000)
        let ambiguousMiddle = tone(1_000, user: 0.44)
        let third = tone(1_000)
        for segment in [first, silence(400), ambiguousMiddle, silence(400), third] {
            await gate.append(pcm24k: segment)
        }
        let outcome = await gate.finish()
        guard case .verified(_, let allVerified, false, let hasAmbiguous, _) = outcome else {
            Issue.record("Expected verified turn carrying hasAmbiguousSpeech, got \(outcome)")
            return
        }
        #expect(!allVerified && hasAmbiguous)
        let action = ProtectedSpeechRouting.decideForLocalGate(
            outcome: outcome, streamHealthy: true, verifiedPCMBytes: output.audio.count)
        guard case .cloudSpeakerMatch = action else {
            Issue.record("Expected cloud fallback so middle sentence is not silently dropped, got \(action)")
            return
        }
    }

    @Test func borderlineOnsetResolvesWhenFullerContextConfirmsUser() async {
        let output = GateOutput()
        let gate = output.makeGate()
        // First 900 ms is borderline (0.44), followed immediately by 900 ms clear user speech.
        let onset = tone(900, user: 0.44)
        let clear = tone(900, user: 1.0)
        await gate.append(pcm24k: onset)
        // Held for fuller context, not prematurely dropped as ambiguous.
        #expect(output.audio.isEmpty)
        let midSnap = await gate.snapshot()
        #expect(!midSnap.hasAmbiguousSpeech && !midSnap.rejectedOtherSpeaker)
        await gate.append(pcm24k: clear)
        let outcome = await gate.finish()
        guard case .verified(let bytes, true, false, false, _) = outcome else {
            Issue.record("Expected fuller context to verify held onset, got \(outcome)")
            return
        }
        #expect(bytes == (onset + clear).count && output.audio == onset + clear)
    }

    @Test func protectedSpeechRoutingCoversAllLocalAndBatchStates() {
        let cleanVerified = LocalSpeakerGate.GateOutcome.verified(
            verifiedBytes: 24_000, allSpeechVerified: true, rejectedOtherSpeaker: false,
            hasAmbiguousSpeech: false, maxSimilarity: 0.85)
        #expect(ProtectedSpeechRouting.decideForLocalGate(
            outcome: cleanVerified, streamHealthy: true, verifiedPCMBytes: 24_000) == .finishGatedLiveStream)
        #expect(ProtectedSpeechRouting.decideForLocalGate(
            outcome: cleanVerified, streamHealthy: false, verifiedPCMBytes: 24_000) == .transcribeVerifiedPCMOverHTTP)
        #expect(ProtectedSpeechRouting.decideForLocalGate(
            outcome: cleanVerified, streamHealthy: true, verifiedPCMBytes: 1_000) == .rejectUnmatched)

        let verifiedWithRejectedOther = LocalSpeakerGate.GateOutcome.verified(
            verifiedBytes: 24_000, allSpeechVerified: false, rejectedOtherSpeaker: true,
            hasAmbiguousSpeech: false, maxSimilarity: 0.85)
        #expect(ProtectedSpeechRouting.decideForLocalGate(
            outcome: verifiedWithRejectedOther, streamHealthy: true, verifiedPCMBytes: 24_000) == .finishGatedLiveStream)

        let verifiedWithAmbiguity = LocalSpeakerGate.GateOutcome.verified(
            verifiedBytes: 24_000, allSpeechVerified: false, rejectedOtherSpeaker: false,
            hasAmbiguousSpeech: true, maxSimilarity: 0.85)
        if case .cloudSpeakerMatch = ProtectedSpeechRouting.decideForLocalGate(
            outcome: verifiedWithAmbiguity, streamHealthy: true, verifiedPCMBytes: 24_000) {} else {
            Issue.record("Ambiguous segment must escalate to cloud matching")
        }

        let noMatch = LocalSpeakerGate.GateOutcome.noMatchedSpeech(rejectedOtherSpeaker: true, maxSimilarity: 0.12)
        #expect(ProtectedSpeechRouting.decideForLocalGate(
            outcome: noMatch, streamHealthy: true, verifiedPCMBytes: 0) == .rejectUnmatched)

        let shortAmbiguous = LocalSpeakerGate.GateOutcome.ambiguousNeedsCloudMatch(reason: "too short", maxSimilarity: 0.45)
        #expect(ProtectedSpeechRouting.decideForLocalGate(
            outcome: shortAmbiguous, streamHealthy: true, verifiedPCMBytes: 0) == .cloudSpeakerMatch(reason: "too short"))

        // Batch fallback matrix
        #expect(ProtectedSpeechRouting.decideForBatchFallback(
            adaptive: true, playbackMayLeak: false, acoustic: .clean) == .cloudCleanSpeech)
        if case .cloudSpeakerMatch = ProtectedSpeechRouting.decideForBatchFallback(
            adaptive: true, playbackMayLeak: true, acoustic: .clean) {} else {
            Issue.record("Active speaker playback must force cloud matching in batch fallback")
        }
        if case .cloudSpeakerMatch = ProtectedSpeechRouting.decideForBatchFallback(
            adaptive: false, playbackMayLeak: false, acoustic: .clean) {} else {
            Issue.record("Always match must never skip cloud matching")
        }
        if case .cloudSpeakerMatch = ProtectedSpeechRouting.decideForBatchFallback(
            adaptive: true, playbackMayLeak: false, acoustic: .vocalInterference(reason: "babble")) {} else {
            Issue.record("Detected interference must force cloud matching")
        }
    }

    @Test func pinnedDefaultModelSourceCarriesSHA256ForEveryRequiredFile() {
        let source = WeSpeakerModelSource.pinnedDefault
        for file in WeSpeakerModelSource.requiredFiles {
            let digest = source.sha256ByFile[file] ?? ""
            #expect(digest.count == 64 && digest.allSatisfy { $0.isHexDigit })
        }
    }

    @Test func otherSpeakerOnlyIsRejected() async {
        let output = GateOutput()
        let gate = output.makeGate()
        await gate.append(pcm24k: tone(1_500, user: 0))
        let outcome = await gate.finish()
        guard case .noMatchedSpeech(true, let score) = outcome else {
            Issue.record("Expected rejection of the other speaker, got \(outcome)")
            return
        }
        #expect(abs(score) < 0.01)
        #expect(output.audio.isEmpty)
    }

    @Test func interleavedSpeakersEmitOnlyUserAudioWithAnInsertedGap() async throws {
        let output = GateOutput()
        let gate = output.makeGate()
        let other = tone(1_500, user: 0)
        let first = tone(2_000)
        let second = tone(1_500, amplitude: 7_000)
        for segment in [other, silence(500), first, silence(500), other, silence(500), second] {
            await gate.append(pcm24k: segment)
        }
        let outcome = await gate.finish()
        let audio = output.audio
        let a = try #require(audio.range(of: first))
        let b = try #require(audio.range(of: second, in: a.upperBound..<audio.endIndex))
        let gap = audio[a.upperBound..<b.lowerBound]
        #expect(gap.count >= 250 * 48)
        #expect(gap.allSatisfy { $0 == 0 })
        #expect(audio[..<a.lowerBound].allSatisfy { $0 == 0 })
        #expect(audio[b.upperBound...].allSatisfy { $0 == 0 })
        let snapshot = await gate.snapshot()
        #expect(snapshot.maxSimilarity > 0.99)
        #expect(snapshot.minSpeechSimilarity < 0.01)
        #expect(outcome == .verified(verifiedBytes: audio.count, allSpeechVerified: false,
                                     rejectedOtherSpeaker: true, hasAmbiguousSpeech: false,
                                     maxSimilarity: snapshot.maxSimilarity))
    }

    @Test func rejectionMidBurstRequiresFreshVerification() async {
        let output = GateOutput()
        let gate = output.makeGate()
        let user = tone(900, amplitude: 1_800)
        await gate.append(pcm24k: user)
        // The louder second voice dominates even with the first 900 ms still in context.
        await gate.append(pcm24k: tone(500, user: 0))
        let rejected = await gate.snapshot()
        #expect(rejected.rejectedOtherSpeaker)
        #expect(output.audio == user)
        await gate.append(pcm24k: user.prefix(500 * 48))
        #expect(output.audio == user)
        await gate.append(pcm24k: user.dropFirst(500 * 48))
        let expected = user + silence(250) + user
        #expect(output.audio == expected)
        let outcome = await gate.finish()
        #expect(outcome == .verified(verifiedBytes: expected.count, allSpeechVerified: false,
                                     rejectedOtherSpeaker: true, hasAmbiguousSpeech: false,
                                     maxSimilarity: rejected.maxSimilarity))
    }

    @Test func shortPausesCannotPushUnscoredSpeechOutOfContext() async {
        let output = GateOutput()
        let gate = output.makeGate()
        await gate.append(pcm24k: tone(400, user: 0, amplitude: 20_000))
        for _ in 0..<5 {
            await gate.append(pcm24k: silence(240) + tone(100, amplitude: 5_000))
        }
        // These 900 ms of speech span 2.1 s, with no pause long enough to end the burst.
        let snapshot = await gate.snapshot()
        #expect(snapshot.rejectedOtherSpeaker)
        #expect(output.audio.isEmpty)
    }

    @Test func strictModeWithholdsAnOverlapAcceptedInNormalMode() async {
        let chord = tone(900, user: 0.54)
        let normal = GateOutput()
        let normalGate = normal.makeGate()
        await normalGate.append(pcm24k: chord)
        #expect(normal.audio == chord)

        let strict = GateOutput()
        let gate = strict.makeGate()
        await gate.setStrictMode(true)
        await gate.append(pcm24k: chord)
        // Held for fuller context while mid-burst, never leaked.
        #expect(strict.audio.isEmpty)
        let outcome = await gate.finish()
        let snapshot = await gate.snapshot()
        #expect(snapshot.hasAmbiguousSpeech)
        #expect(!snapshot.rejectedOtherSpeaker)
        #expect(abs(snapshot.maxSimilarity - 0.54) < 0.01)
        guard case .ambiguousNeedsCloudMatch = outcome else {
            Issue.record("Expected a strict-mode cloud match, got \(outcome)")
            return
        }
        #expect(strict.audio.isEmpty)
    }

    @Test func pauseTriggersScoringBeforeTheNextBurst() async {
        let output = GateOutput()
        let gate = output.makeGate()
        let word = tone(400)
        await gate.append(pcm24k: word)
        #expect(output.audio.isEmpty)
        await gate.append(pcm24k: silence(300))
        #expect(output.audio == word)
    }

    @Test func shortBorderlineTurnNeedsCloudWithoutLeakingAudio() async {
        let output = GateOutput()
        let gate = output.makeGate()
        // The last partial frame takes the turn past the 350 ms scoring minimum.
        await gate.append(pcm24k: tone(355, user: 0.44))
        let outcome = await gate.finish()
        guard case .ambiguousNeedsCloudMatch(let reason, let score) = outcome else {
            Issue.record("Expected an ambiguous short turn, got \(outcome)")
            return
        }
        #expect(!reason.isEmpty)
        #expect(abs(score - 0.44) < 0.01)
        #expect(output.audio.isEmpty)
    }

    @Test func onlyActiveSpeechCanTriggerShortTurnFallback() async {
        let quiet = GateOutput()
        let quietGate = quiet.makeGate()
        await quietGate.append(pcm24k: silence(1_000))
        let quietOutcome = await quietGate.finish()
        guard case .noMatchedSpeech(false, _) = quietOutcome else {
            Issue.record("Silence triggered matching, got \(quietOutcome)")
            return
        }
        #expect(quiet.audio.isEmpty)

        let output = GateOutput()
        let gate = output.makeGate()
        await gate.append(pcm24k: silence(500) + tone(240) + silence(500))
        let outcome = await gate.finish()
        guard case .ambiguousNeedsCloudMatch = outcome else {
            Issue.record("Expected a cloud match for a short word, got \(outcome)")
            return
        }
        let snapshot = await gate.snapshot()
        #expect(snapshot.evaluatedWindows == 0)
        #expect(output.audio.isEmpty)
    }

    @Test func noiseFloorAdaptsToBackgroundAndRecoversAfterQuiet() async {
        let output = GateOutput()
        let gate = output.makeGate()
        // The background rises from 290 to 382 RMS, above the initial speech threshold.
        await gate.append(pcm24k: tone(2_000, amplitude: 410) + tone(1_000, amplitude: 540))
        let background = await gate.snapshot()
        #expect(background.evaluatedWindows == 0)
        #expect(output.audio.isEmpty)

        let softVoice = tone(900, amplitude: 410)
        await gate.append(pcm24k: silence(300) + softVoice)
        #expect(output.audio == silence(160) + softVoice)
    }

    @Test func embeddingFailureCannotReleaseSpeech() async {
        struct UnavailableEngine: SpeakerEmbeddingEngine {
            func embedding(for16kHz samples: [Float]) async throws -> [Float] {
                throw SpeakWayError.message("Model unavailable")
            }
        }
        let output = GateOutput()
        let gate = output.makeGate(engine: UnavailableEngine())
        await gate.append(pcm24k: tone(1_400))
        let outcome = await gate.finish()
        if case .verified = outcome { Issue.record("Unscored audio was verified") }
        #expect(output.audio.isEmpty)
    }

    @Test func enrollmentKeepsSlotsSeparateAndUsesTheClosestVoiceprint() async throws {
        var samples = VoiceSamples()
        samples[.english] = try VoiceProfile(pcm: tone(2_000))
        samples[.korean] = try VoiceProfile(pcm: tone(2_000, user: 0))
        samples[.original] = try VoiceProfile(pcm: tone(2_000, user: 0.6))
        let enrolled = try await EnrolledVoiceprints(samples: samples, engine: ToneEngine(scale: 7))
        #expect(enrolled.sourceSamples == samples)
        let english = try #require(enrolled.embeddings[.english])
        let korean = try #require(enrolled.embeddings[.korean])
        let original = try #require(enrolled.embeddings[.original])
        try #require([english, korean, original].allSatisfy { $0.count == 2 })
        #expect(abs(english[0] - 1) < 0.001)
        #expect(abs(korean[1] - 1) < 0.001)
        #expect(abs(original[0] - 0.6) < 0.001)
        #expect(abs(original[1] - 0.8) < 0.001)
        #expect(abs(enrolled.similarity(to: [3, -4]) - 0.6) < 0.001)
        #expect(abs(enrolled.similarity(to: [-3, 4]) - 0.8) < 0.001)
        #expect(enrolled.similarity(to: [3, 4]) > 0.999)
        for invalid: [Float] in [[], [1], [0, 0]] {
            #expect(enrolled.similarity(to: invalid) == 0)
        }
        let empty = EnrolledVoiceprints(sourceSamples: VoiceSamples(), embeddings: [:])
        #expect(empty.similarity(to: [1, 0]) == -1)
    }

    @Test func resamplingPreservesDurationAndSineRMS() {
        let pcm = tone(1_000)
        let samples = AudioResampler.pcm24kInt16To16kFloat(pcm)
        #expect(samples.count == 16_000)
        let energy = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
        let rms = sqrt(energy / Double(samples.count))
        let expected = 12_000.0 / 32_768.0 / sqrt(2.0)
        #expect(abs(rms - expected) < 0.003)
        #expect(AudioResampler.pcm24kInt16To16kFloat(Data()).isEmpty)
        #expect(AudioResampler.pcm24kInt16To16kFloat(Data([0])).isEmpty)
    }

    @Test func kaldiFeaturesMatchReferenceLogMelEnergies() throws {
        var samples = [Float]()
        for i in 0..<48_000 {
            let value = (37 * i + (i * i) % 97) % 509 - 100
            samples.append(Float(value) / 1_024)
        }
        // Reference values from an independent 512-point NumPy rFFT and triangular mel filters.
        let features = WeSpeakerFbank.compute(samples)
        try #require(features.count == 298 * 80)
        let probes: [(Int, Int, Float)] = [
            (0, 0, 13.5486716), (1, 25, 18.8399333), (57, 40, 20.8007452), (297, 79, 24.3125680)
        ]
        for (frame, bin, energy) in probes {
            #expect(abs(features[frame * 80 + bin] - energy) < 0.002)
        }
    }

    @Test func failedCacheLoadsAllowAFreshPreparation() async throws {
        let files = FileManager.default
        let base = files.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? files.removeItem(at: base) }
        let source = WeSpeakerModelSource(repo: "test", revision: "1", endpoint: base)
        let store = VoiceMatcherModelStore(baseDirectory: base, source: source)
        let compiled = base.appending(path: "test/1/WeSpeakerResNet293LM.mlmodelc")
        for _ in 0..<2 {
            // Simulate an incomplete cache. A stale in-flight task would miss the second copy.
            try files.createDirectory(at: compiled, withIntermediateDirectories: true)
            try #require(await store.isCachedOnDisk())
            await #expect(throws: (any Error).self) { try await store.prepare() }
            guard case .failed = await store.currentStatus() else {
                Issue.record("Expected a failed model load")
                return
            }
            #expect(await store.cachedEngineIfReady() == nil)
            #expect(!files.fileExists(atPath: compiled.path))
        }
    }
}

private final class GateOutput: Sendable {
    private let bytes = Mutex(Data())
    var audio: Data { bytes.withLock { $0 } }

    func makeGate(engine: any SpeakerEmbeddingEngine = ToneEngine()) -> LocalSpeakerGate {
        let prints = EnrolledVoiceprints(sourceSamples: VoiceSamples(), embeddings: [.english: [1, 0]])
        return LocalSpeakerGate(engine: engine, voiceprints: prints) { chunk in
            self.bytes.withLock { $0.append(chunk) }
        }
    }
}

// The two orthogonal coordinates are the measured amplitudes at 500 and 1,000 Hz.
// Project onto both phases so the resampler's delay cannot change the speaker.
private actor ToneEngine: SpeakerEmbeddingEngine {
    private(set) var windowSizes: [Int] = []
    private let scale: Float

    init(scale: Float = 1) { self.scale = scale }

    func embedding(for16kHz samples: [Float]) async throws -> [Float] {
        windowSizes.append(samples.count)
        func magnitude(at frequency: Double) -> Double {
            let step = 2 * Double.pi * frequency / 16_000
            var real = 0.0, imaginary = 0.0
            for (index, value) in samples.enumerated() {
                let phase = step * Double(index)
                real += Double(value) * cos(phase)
                imaginary += Double(value) * sin(phase)
            }
            return hypot(real, imaginary)
        }
        let user = magnitude(at: 500)
        let other = magnitude(at: 1_000)
        let norm = hypot(user, other)
        guard norm > 0 else { throw SpeakWayError.message("Missing test tone") }
        return [Float(user / norm) * scale, Float(other / norm) * scale]
    }
}

private func silence(_ milliseconds: Int) -> Data {
    Data(count: milliseconds * 48)
}

private func tone(_ milliseconds: Int, user: Double = 1, amplitude: Double = 12_000) -> Data {
    let other = sqrt(1 - user * user)
    let samples = (0..<(milliseconds * 24)).map { index in
        let phase = 2 * Double.pi * 500 * Double(index) / 24_000
        let value = amplitude * (user * sin(phase) + other * sin(2 * phase))
        return Int16(value.rounded()).littleEndian
    }
    return samples.withUnsafeBytes { Data($0) }
}
