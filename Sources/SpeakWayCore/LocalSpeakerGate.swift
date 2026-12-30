import Foundation

/// Verifies speech in a stream of mono, little-endian 24 kHz PCM16.
public actor LocalSpeakerGate {
    /// Defaults come from `scripts/benchmark-gate.sh`. The model needs about 1.5 s of speech to recognize a
    /// voice: at 0.5 s nearly half of a speaker's own clips score below 0.42, and at 3 s almost none do.
    public struct Configuration: Equatable, Sendable {
        public var acceptThreshold: Float
        public var strictAcceptThreshold: Float
        /// Speech scoring below this is someone else. It applies to one second or more; shorter speech scores
        /// low even for the right voice, so its limit shrinks in proportion.
        public var rejectThreshold: Float
        public var minDecisionSpeechSeconds: Double
        public var stepSpeechSeconds: Double
        public var contextWindowSeconds: Double
        public var preRollMilliseconds: Int
        public var gapSilenceMilliseconds: Int
        /// Speech shorter than this cannot verify a speaker without other speech beside it.
        public var minShortUtteranceSeconds: Double

        public init(acceptThreshold: Float = 0.45,
                    strictAcceptThreshold: Float = 0.50,
                    rejectThreshold: Float = 0.30,
                    minDecisionSpeechSeconds: Double = 1.5,
                    stepSpeechSeconds: Double = 1.5,
                    contextWindowSeconds: Double = 3.0,
                    preRollMilliseconds: Int = 150,
                    gapSilenceMilliseconds: Int = 250,
                    minShortUtteranceSeconds: Double = 0.35) {
            self.acceptThreshold = acceptThreshold
            self.strictAcceptThreshold = strictAcceptThreshold
            self.rejectThreshold = rejectThreshold
            self.minDecisionSpeechSeconds = minDecisionSpeechSeconds
            self.stepSpeechSeconds = stepSpeechSeconds
            self.contextWindowSeconds = contextWindowSeconds
            self.preRollMilliseconds = preRollMilliseconds
            self.gapSilenceMilliseconds = gapSilenceMilliseconds
            self.minShortUtteranceSeconds = minShortUtteranceSeconds
        }
    }

    public struct GateSnapshot: Equatable, Sendable {
        public let verifiedBytes: Int
        public let rejectedOtherSpeaker: Bool
        public let hasAmbiguousSpeech: Bool
        public let hasShortUnverifiedSpeech: Bool
        /// The verified audio may lack words of the user: a sound too short to check was left out, or the
        /// voice changed without a pause, so the cut may have taken a word with it.
        public let mayLackOwnWords: Bool
        public let maxSimilarity: Float
        public let minSpeechSimilarity: Float
        public let evaluatedWindows: Int
    }

    public enum GateOutcome: Equatable, Sendable {
        case verified(verifiedBytes: Int, allSpeechVerified: Bool, rejectedOtherSpeaker: Bool,
                      hasAmbiguousSpeech: Bool, maxSimilarity: Float)
        case noMatchedSpeech(rejectedOtherSpeaker: Bool, maxSimilarity: Float)
        case ambiguousNeedsCloudMatch(reason: String, maxSimilarity: Float)

        public var maxSimilarity: Float {
            switch self {
            case .verified(_, _, _, _, let similarity), .noMatchedSpeech(_, let similarity),
                 .ambiguousNeedsCloudMatch(_, let similarity): return similarity
            }
        }
    }

    private static let bytesPerSecond = VoiceProfile.sampleRate * 2
    private static let frameMilliseconds = 20
    private static let frameBytes = bytesPerSecond * frameMilliseconds / 1_000
    private static let hangoverBytes = 13 * frameBytes
    /// Key clicks and other sounds this short carry no word.
    private static let minWordBytes = 6 * frameBytes
    /// Long enough to recognize a voice that spoke only at one end of a part.
    private static let edgeBytes = 30 * frameBytes
    /// Verified speech supports a short word only across a pause up to this long.
    private static let supportBytes = 2 * bytesPerSecond
    /// Another person usually starts after a pause, so a separate short burst needs a slightly higher score.
    private static let separateBurstMargin: Float = 0.04

    private let engine: any SpeakerEmbeddingEngine
    private let voiceprints: EnrolledVoiceprints
    private let configuration: Configuration
    private let onVerifiedAudio: @Sendable (Data) -> Void
    private let preRollBytes: Int
    private let contextBytes: Int
    private let gapBytes: Int

    /// Speech between two pauses, or one step of it, with the quiet audio around its words.
    private struct Burst {
        /// The offset of `audio` in the input.
        var start = 0
        /// The offset of the first active frame. A pause ends here, after the quiet audio that leads in.
        var speechStart = 0
        var audio = Data()
        /// The active frames of `audio`, which the model scores.
        var speech = Data()
        var end: Int { start + audio.count }
    }

    private var queuedPCM = Data()
    private var draining: Task<Void, Never>?
    private var finished = false
    private var cancelled = false
    private var strictMode = false
    private var noiseFloor = 120.0
    /// How much input was read.
    private var position = 0
    private var quietPCM = Data()
    private var pending = Burst()
    private var burstContextPCM = Data()
    private var burstVerified = false
    private var holdingAmbiguousBurst = false
    /// The latest verified speech, for scoring a short word that stands next to a pause. Empty after another voice.
    private var verifiedSpeechPCM = Data()
    /// Where the latest verified and the latest rejected speech ended in the input.
    private var verifiedEnd = -1
    private var rejectedEnd = -1
    /// Short bursts that wait for verified speech after them.
    private var heldBursts: [Burst] = []

    private var verifiedBytes = 0
    private var rejectedOtherSpeaker = false
    private var hasAmbiguousSpeech = false
    private var hasShortUnverifiedSpeech = false
    private var cutBesideOwnSpeech = false
    private var maxSimilarity: Float = -1
    private var minSpeechSimilarity: Float = 1
    private var evaluatedWindows = 0

    public init(engine: any SpeakerEmbeddingEngine, voiceprints: EnrolledVoiceprints,
                configuration: Configuration = .init(), onVerifiedAudio: @escaping @Sendable (Data) -> Void) {
        self.engine = engine
        self.voiceprints = voiceprints
        self.configuration = configuration
        self.onVerifiedAudio = onVerifiedAudio
        let preRollFrames = (max(0, configuration.preRollMilliseconds) + Self.frameMilliseconds - 1) / Self.frameMilliseconds
        preRollBytes = preRollFrames * Self.frameBytes
        contextBytes = max(1, Int(configuration.contextWindowSeconds * Double(VoiceProfile.sampleRate))) * 2
        gapBytes = max(0, configuration.gapSilenceMilliseconds) * (Self.bytesPerSecond / 1_000)
    }

    public func setStrictMode(_ strict: Bool) {
        strictMode = strict
    }

    public func append(pcm24k: Data) async {
        guard !finished, !pcm24k.isEmpty else { return }
        queuedPCM.append(pcm24k)
        if queuedPCM.count >= Self.frameBytes { await drain() }
    }

    public func snapshot() -> GateSnapshot {
        GateSnapshot(verifiedBytes: verifiedBytes, rejectedOtherSpeaker: rejectedOtherSpeaker,
                     hasAmbiguousSpeech: hasAmbiguousSpeech, hasShortUnverifiedSpeech: hasShortUnverifiedSpeech,
                     mayLackOwnWords: hasShortUnverifiedSpeech || cutBesideOwnSpeech, maxSimilarity: maxSimilarity, minSpeechSimilarity: minSpeechSimilarity,
                     evaluatedWindows: evaluatedWindows)
    }

    /// Lets go of all audio. A model call that is still running ends without effect.
    public func cancel() {
        cancelled = true; finished = true
        queuedPCM = Data(); quietPCM = Data(); verifiedSpeechPCM = Data(); heldBursts = []
        resetBurst()
    }

    public func finish() async -> GateOutcome {
        finished = true
        await drain()
        if verifiedBytes >= Self.bytesPerSecond / 10 {
            let allVerified = !rejectedOtherSpeaker && !hasAmbiguousSpeech && !hasShortUnverifiedSpeech
            return .verified(verifiedBytes: verifiedBytes, allSpeechVerified: allVerified,
                             rejectedOtherSpeaker: rejectedOtherSpeaker, hasAmbiguousSpeech: hasAmbiguousSpeech,
                             maxSimilarity: maxSimilarity)
        }
        if hasAmbiguousSpeech || cutBesideOwnSpeech || (hasShortUnverifiedSpeech && !rejectedOtherSpeaker) {
            let reason = hasAmbiguousSpeech || cutBesideOwnSpeech
                ? "Local speaker verification was inconclusive."
                : "The speech was too short to verify the speaker locally."
            return .ambiguousNeedsCloudMatch(reason: reason, maxSimilarity: maxSimilarity)
        }
        return .noMatchedSpeech(rejectedOtherSpeaker: rejectedOtherSpeaker, maxSimilarity: maxSimilarity)
    }

    // The actor can receive more PCM or finish while the engine is suspended.
    // Only this task may advance the stream across an embedding request.
    private func drain() async {
        if let draining {
            await draining.value
            return
        }
        let task = Task {
            while queuedPCM.count >= Self.frameBytes {
                let frame = queuedPCM.prefix(Self.frameBytes)
                queuedPCM.removeFirst(Self.frameBytes)
                await consume(frame)
            }
            if finished {
                let completeBytes = queuedPCM.count / 2 * 2
                if completeBytes > 0 { await consume(queuedPCM.prefix(completeBytes)) }
                queuedPCM = Data()
                await closeBurst()
                giveUpHeldBursts()
                quietPCM = Data()
            }
            draining = nil
        }
        draining = task
        await task.value
    }

    private var pendingSpeechSeconds: Double {
        Double(pending.speech.count) / Double(Self.bytesPerSecond)
    }

    private func rejectLimit(for speech: Data) -> Float {
        configuration.rejectThreshold * Float(min(1, Double(speech.count) / Double(Self.bytesPerSecond)))
    }

    private var ambiguousRetryLimitSeconds: Double {
        max(configuration.contextWindowSeconds, configuration.minDecisionSpeechSeconds * 2)
    }

    private func consume(_ frame: Data) async {
        let start = position
        position += frame.count
        let rms = Self.rms(frame)
        if rms < max(noiseFloor * 2.8, 280) {
            let rate = rms < noiseFloor ? 0.2 : 0.02
            noiseFloor = min(1_200, max(40, noiseFloor + rate * (rms - noiseFloor)))
            quietPCM.append(frame)
            if !burstContextPCM.isEmpty && quietPCM.count >= Self.hangoverBytes {
                await closeBurst()
            }
            if burstContextPCM.isEmpty && quietPCM.count > preRollBytes {
                quietPCM.removeFirst(quietPCM.count - preRollBytes)
            }
            return
        }

        // Preserve pre-roll and brief dips in the output. Only active frames
        // consume the context budget so pauses cannot displace unscored speech.
        if pending.audio.isEmpty {
            pending.start = start - quietPCM.count; pending.speechStart = start
            // After a long pause, someone else may speak. A short word then waits for speech after it. Each verified
            // part was checked itself, so speech from before a short pause still counts: without it, the benchmark
            // loses most of the short last words of a sentence.
            if start - verifiedEnd > Self.supportBytes { verifiedSpeechPCM = Data() }
        }
        pending.audio.append(quietPCM + frame)
        quietPCM = Data()
        pending.speech.append(frame)
        burstContextPCM.append(frame)
        if burstContextPCM.count > contextBytes {
            burstContextPCM.removeFirst(burstContextPCM.count - contextBytes)
        }
        let interval: Double
        if burstVerified {
            interval = configuration.stepSpeechSeconds
        } else if holdingAmbiguousBurst {
            interval = ambiguousRetryLimitSeconds
        } else {
            interval = configuration.minDecisionSpeechSeconds
        }
        if pendingSpeechSeconds >= interval { await evaluatePending(finalForBurst: false) }
    }

    private func closeBurst() async {
        if burstVerified {
            if pendingSpeechSeconds >= 0.06 { await evaluatePending(finalForBurst: true) }
            // The last sound of a word that was just verified. It is too short to score, or to hold another voice.
            else if !pending.speech.isEmpty { await emit(pending) }
        } else if pendingSpeechSeconds >= configuration.minDecisionSpeechSeconds {
            await evaluatePending(finalForBurst: true)
        } else if pending.speech.count >= Self.minWordBytes {
            await resolveShortBurst(pending)
        }
        resetBurst()
    }

    /// A burst shorter than one decision window scores low even for the user. Score it together with
    /// verified speech, after its own score has ruled out a clearly different voice.
    private func resolveShortBurst(_ burst: Burst) async {
        guard let alone = await similarity(of: burst.speech) else { return markUnresolved(burst.speech) }
        evaluatedWindows += 1
        maxSimilarity = max(maxSimilarity, alone)
        minSpeechSimilarity = min(minSpeechSimilarity, alone)
        let canStandAlone = Double(burst.speech.count) / Double(Self.bytesPerSecond) >= configuration.minShortUtteranceSeconds
        if alone <= rejectLimit(for: burst.speech) + Self.separateBurstMargin {
            await rejectSpeaker(burst)
        } else if canStandAlone && alone >= acceptThreshold {
            await emit(burst)
        } else if verifiedSpeechPCM.isEmpty {
            heldBursts.append(burst)
        } else {
            await resolveBesideVerifiedSpeech(burst)
        }
    }

    /// Without a pause between them, the cut between two voices may have taken a word with it.
    private func noPause(from end: Int, to start: Int) -> Bool { end >= 0 && start - end < Self.hangoverBytes }

    private func resolveBesideVerifiedSpeech(_ burst: Burst) async {
        if let joined = await similarity(of: verifiedSpeechPCM.suffix(max(0, contextBytes - burst.speech.count)) + burst.speech),
           joined >= acceptThreshold {
            await emit(burst)
        } else {
            markUnresolved(burst.speech)
        }
    }

    /// Someone else spoke. Verified speech on one side of that supports no word on the other side.
    private func rejectSpeaker(_ burst: Burst) async {
        // The user may still have spoken the first or the last words of it.
        for edge in [burst.speech.prefix(Self.edgeBytes), burst.speech.suffix(Self.edgeBytes)]
            where !cutBesideOwnSpeech && burst.speech.count > Self.edgeBytes {
            if let own = await similarity(of: edge), own >= acceptThreshold { cutBesideOwnSpeech = true }
        }
        rejectedOtherSpeaker = true
        rejectedEnd = burst.end
        verifiedSpeechPCM = Data()
        giveUpHeldBursts()
    }

    private func giveUpHeldBursts() {
        for burst in heldBursts { markUnresolved(burst.speech) }
        heldBursts = []
    }

    private func markUnresolved(_ speech: Data) {
        if Double(speech.count) / Double(Self.bytesPerSecond) >= configuration.minShortUtteranceSeconds {
            hasAmbiguousSpeech = true
        } else {
            hasShortUnverifiedSpeech = true
        }
    }

    private var acceptThreshold: Float {
        strictMode ? configuration.strictAcceptThreshold : configuration.acceptThreshold
    }

    private func similarity(of speech: Data) async -> Float? {
        let samples = AudioResampler.pcm24kInt16To16kFloat(speech)
        guard !samples.isEmpty, let embedding = try? await engine.embedding(for16kHz: samples), !cancelled else { return nil }
        return voiceprints.similarity(to: embedding)
    }

    private func emit(_ burst: Burst) async {
        if noPause(from: rejectedEnd, to: burst.speechStart) { cutBesideOwnSpeech = true }
        verifiedSpeechPCM = Data((verifiedSpeechPCM + burst.speech).suffix(contextBytes))
        // Words held from before this speech come first.
        let held = heldBursts
        heldBursts = []
        for word in held {
            if burst.speechStart - word.end <= Self.supportBytes { await resolveBesideVerifiedSpeech(word) } else { markUnresolved(word.speech) }
        }
        // Silence stands in for what was left out, and never lasts longer than that did.
        let gap = verifiedBytes > 0 ? min(gapBytes, burst.start - verifiedEnd) : 0
        let output = Data(count: gap) + burst.audio
        onVerifiedAudio(output)
        verifiedBytes += output.count
        verifiedEnd = burst.end
    }

    private func evaluatePending(finalForBurst: Bool) async {
        guard var score = await similarity(of: burstContextPCM) else { return abandonBurst() }
        evaluatedWindows += 1
        var accepted = score >= acceptThreshold
        var limit = rejectLimit(for: burstContextPCM)

        // The context already scores this step with the speech before it. Inside a verified burst, also
        // check the step on its own so another voice cannot ride on the user's earlier words.
        if accepted, burstVerified, pending.speech.count >= Self.minWordBytes {
            guard let step = await similarity(of: pending.speech) else { return abandonBurst() }
            let stepLimit = rejectLimit(for: pending.speech)
            if step <= stepLimit {
                accepted = false
                score = step
                limit = stepLimit
            }
        }

        maxSimilarity = max(maxSimilarity, score)
        minSpeechSimilarity = min(minSpeechSimilarity, score)
        if accepted {
            await emit(pending)
            pending = Burst()
            holdingAmbiguousBurst = false
            burstVerified = true
        } else if score <= limit {
            if noPause(from: verifiedEnd, to: pending.speechStart) { cutBesideOwnSpeech = true }
            await rejectSpeaker(pending)
            resetBurst()
        } else if !burstVerified && !finalForBurst && pendingSpeechSeconds < ambiguousRetryLimitSeconds {
            // Borderline unverified onset: hold audio and wait for fuller context before deciding
            // so the user's own sentence is not silently discarded on an early short window.
            holdingAmbiguousBurst = true
        } else {
            abandonBurst()
        }
    }

    /// Leaves speech out of the verified audio and asks for a second opinion on the turn.
    private func abandonBurst() {
        hasAmbiguousSpeech = true
        resetBurst()
    }

    private func resetBurst() {
        pending = Burst()
        burstContextPCM = Data()
        holdingAmbiguousBurst = false
        burstVerified = false
    }

    private static func rms(_ frame: Data) -> Double {
        frame.withUnsafeBytes { bytes in
            var energy = 0.0
            for offset in stride(from: 0, to: bytes.count, by: 2) {
                let sample = Double(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: Int16.self)))
                energy += sample * sample
            }
            return sqrt(energy / Double(bytes.count / 2))
        }
    }
}
