import Foundation

/// Verifies speech in a stream of mono, little-endian 24 kHz PCM16.
public actor LocalSpeakerGate {
    public struct Configuration: Equatable, Sendable {
        public var acceptThreshold: Float
        public var strictAcceptThreshold: Float
        public var rejectThreshold: Float
        public var minDecisionSpeechSeconds: Double
        public var stepSpeechSeconds: Double
        public var contextWindowSeconds: Double
        public var preRollMilliseconds: Int
        public var gapSilenceMilliseconds: Int
        public var minShortUtteranceSeconds: Double

        public init(acceptThreshold: Float = 0.52,
                    strictAcceptThreshold: Float = 0.58,
                    rejectThreshold: Float = 0.42,
                    minDecisionSpeechSeconds: Double = 0.9,
                    stepSpeechSeconds: Double = 0.5,
                    contextWindowSeconds: Double = 1.5,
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
        public let maxSimilarity: Float
        public let minSpeechSimilarity: Float
        public let evaluatedWindows: Int
    }

    public enum GateOutcome: Equatable, Sendable {
        case verified(verifiedBytes: Int, allSpeechVerified: Bool, rejectedOtherSpeaker: Bool,
                      hasAmbiguousSpeech: Bool, maxSimilarity: Float)
        case noMatchedSpeech(rejectedOtherSpeaker: Bool, maxSimilarity: Float)
        case ambiguousNeedsCloudMatch(reason: String, maxSimilarity: Float)
    }

    private static let bytesPerSecond = VoiceProfile.sampleRate * 2
    private static let frameMilliseconds = 20
    private static let frameBytes = bytesPerSecond * frameMilliseconds / 1_000
    private static let hangoverBytes = 13 * frameBytes

    private let engine: any SpeakerEmbeddingEngine
    private let voiceprints: EnrolledVoiceprints
    private let configuration: Configuration
    private let onVerifiedAudio: @Sendable (Data) -> Void
    private let preRollBytes: Int
    private let contextBytes: Int
    private let gapBytes: Int

    private var queuedPCM = Data()
    private var draining: Task<Void, Never>?
    private var finished = false
    private var strictMode = false
    private var noiseFloor = 120.0
    private var quietPCM = Data()
    private var pendingPCM = Data()
    private var pendingSpeechPCM = Data()
    private var burstContextPCM = Data()
    private var burstVerified = false
    private var needsGapBeforeNextEmit = false

    private var verifiedBytes = 0
    private var rejectedOtherSpeaker = false
    private var hasAmbiguousSpeech = false
    private var hasShortUnverifiedSpeech = false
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
                     maxSimilarity: maxSimilarity, minSpeechSimilarity: minSpeechSimilarity,
                     evaluatedWindows: evaluatedWindows)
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
        if hasAmbiguousSpeech || (hasShortUnverifiedSpeech && !rejectedOtherSpeaker) {
            let reason = hasAmbiguousSpeech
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
                quietPCM = Data()
            }
            draining = nil
        }
        draining = task
        await task.value
    }

    private var pendingSpeechSeconds: Double {
        Double(pendingSpeechPCM.count) / Double(Self.bytesPerSecond)
    }

    private var ambiguousRetryLimitSeconds: Double {
        max(configuration.contextWindowSeconds, configuration.minDecisionSpeechSeconds * 2)
    }

    private var holdingAmbiguousBurst = false

    private func consume(_ frame: Data) async {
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
        if !quietPCM.isEmpty {
            pendingPCM.append(quietPCM)
            quietPCM = Data()
        }
        pendingPCM.append(frame)
        pendingSpeechPCM.append(frame)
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
        if !pendingSpeechPCM.isEmpty {
            if pendingSpeechSeconds >= configuration.minShortUtteranceSeconds ||
                (burstVerified && pendingSpeechSeconds >= 0.06) {
                await evaluatePending(finalForBurst: true)
            } else if !burstVerified {
                hasShortUnverifiedSpeech = true
            }
        }
        resetBurst()
    }

    private func evaluatePending(finalForBurst: Bool) async {
        let samples = AudioResampler.pcm24kInt16To16kFloat(burstContextPCM)
        guard !samples.isEmpty, let embedding = try? await engine.embedding(for16kHz: samples) else {
            hasAmbiguousSpeech = true
            resetBurst()
            return
        }
        let contextSimilarity = voiceprints.similarity(to: embedding)
        evaluatedWindows += 1
        let threshold = strictMode ? configuration.strictAcceptThreshold : configuration.acceptThreshold

        // Inside an already-verified burst, also verify the newly arrived speech step on its own
        // so a zero-pause speaker switch (or short tail from another voice inside hangover) cannot
        // ride on earlier verified user audio in context.
        var similarity = contextSimilarity
        var accepted = contextSimilarity >= threshold
        if accepted, burstVerified, pendingSpeechSeconds >= 0.12 {
            let stepSamples = AudioResampler.pcm24kInt16To16kFloat(pendingSpeechPCM)
            guard !stepSamples.isEmpty, let stepEmbedding = try? await engine.embedding(for16kHz: stepSamples) else {
                hasAmbiguousSpeech = true
                resetBurst()
                return
            }
            let stepSimilarity = voiceprints.similarity(to: stepEmbedding)
            let stepFloor = pendingSpeechSeconds >= 0.45
                ? max(configuration.rejectThreshold, threshold - 0.14)
                : configuration.rejectThreshold
            if stepSimilarity < stepFloor {
                accepted = false
                similarity = stepSimilarity
            }
        }

        maxSimilarity = max(maxSimilarity, similarity)
        minSpeechSimilarity = min(minSpeechSimilarity, similarity)
        if accepted {
            let audio = needsGapBeforeNextEmit && verifiedBytes > 0 ? Data(count: gapBytes) + pendingPCM : pendingPCM
            onVerifiedAudio(audio)
            verifiedBytes += audio.count
            pendingPCM = Data()
            pendingSpeechPCM = Data()
            holdingAmbiguousBurst = false
            burstVerified = true
            needsGapBeforeNextEmit = false
        } else if similarity <= configuration.rejectThreshold {
            rejectedOtherSpeaker = true
            resetBurst()
        } else if !burstVerified && !finalForBurst && pendingSpeechSeconds < ambiguousRetryLimitSeconds {
            // Borderline unverified onset: hold audio and wait for fuller context before deciding
            // so the user's own sentence is not silently discarded on an early short window.
            holdingAmbiguousBurst = true
        } else {
            hasAmbiguousSpeech = true
            resetBurst()
        }
    }

    private func resetBurst() {
        pendingPCM = Data()
        pendingSpeechPCM = Data()
        burstContextPCM = Data()
        holdingAmbiguousBurst = false
        burstVerified = false
        needsGapBeforeNextEmit = true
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
