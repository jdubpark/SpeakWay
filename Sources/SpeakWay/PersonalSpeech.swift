import AVFoundation
import Foundation
import os
import SpeakWayCore

/// Checks audio against the enrolled voice on this Mac, in the order it arrives.
@MainActor final class VoiceCheck {
    struct Result {
        let outcome: LocalSpeakerGate.GateOutcome
        let mayLackOwnWords: Bool
        let verified: Data
    }

    private let gate: LocalSpeakerGate
    private nonisolated let input: AsyncStream<Data>.Continuation
    private nonisolated let dropped = OSAllocatedUnfairLock(initialState: false)
    private let verified = OSAllocatedUnfairLock(initialState: Data())
    private let checked = SpeechEvent()
    private var result: Result?
    private var work: Task<Void, Never>?

    /// `strict` is asked before each piece of audio. Once it says yes, the check stays strict.
    init(engine: any SpeakerEmbeddingEngine, voiceprints: EnrolledVoiceprints,
         strict: @escaping @Sendable () -> Bool, onVerified: @escaping @Sendable (Data) -> Void) {
        let gate = LocalSpeakerGate(engine: engine, voiceprints: voiceprints) { [verified] chunk in
            verified.withLock { $0.append(chunk) }
            onVerified(chunk)
        }
        let (stream, input) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(600))
        self.gate = gate
        self.input = input
        // A stalled speaker model cannot be interrupted. This task then stays behind, so it keeps nothing of the turn.
        work = Task { [weak self, verified] in
            for await chunk in stream {
                if strict() { await gate.setStrictMode(true) }
                await gate.append(pcm24k: chunk)
            }
            let outcome = await gate.finish(), snapshot = await gate.snapshot()
            self?.result = Result(outcome: outcome, mayLackOwnWords: snapshot.mayLackOwnWords, verified: verified.withLock { $0 })
            self?.checked.resolve(.success(()))
        }
    }

    nonisolated func append(_ chunk: Data) {
        if case .dropped = input.yield(chunk) { dropped.withLock { $0 = true } }
    }

    /// Nil when some audio was not checked: it was dropped, or the check took longer than `budget`.
    func finish(within budget: Duration) async -> Result? {
        input.finish()
        try? await checked.wait(timeout: budget, message: "The voice check took too long.")
        return dropped.withLock { $0 } ? nil : result
    }

    func cancel() {
        input.finish(); work?.cancel()
        verified.withLock { $0 = Data() }
        Task { [gate] in await gate.cancel() }
    }
}

/// Transcribes only the enrolled voice. With the speaker model ready, this Mac verifies the speech and
/// streams the verified part to `gpt-live-transcribe`; unverified audio leaves only when some of it is
/// unclear, for `gpt-4o-transcribe-diarize` to match. Without the model, the recording is uploaded at the end.
@MainActor final class PersonalSpeech: SpeechSession {
    private static let logger = Logger(subsystem: "com.speakway.mac", category: "VoiceMatching")

    let recording: PCMRecording
    private(set) var note: String?
    private let profile: VoiceProfile
    private let stream: OpenAIRealtimeStream
    private let uploader: SpeechUploader
    private let localEngine: (any SpeakerEmbeddingEngine)?
    private let voiceprints: EnrolledVoiceprints?
    private let archive: RecordingArchive?
    private let capture: AudioCapture
    private let playback: @Sendable () -> PlaybackContext
    private let onLiveTextStopped: () -> Void
    /// Listens for other voices in Adaptive mode. Always match is strict without it.
    private let monitor: AcousticMonitor?
    private var check: VoiceCheck?
    private var playbackWatch: Task<Void, Never>?
    private var started = false

    init(profile: VoiceProfile, adaptive: Bool, recording: PCMRecording = PCMRecording(), stream: OpenAIRealtimeStream,
         uploader: SpeechUploader, localEngine: (any SpeakerEmbeddingEngine)? = nil,
         voiceprints: EnrolledVoiceprints? = nil, archive: RecordingArchive? = nil, capture: AudioCapture? = nil,
         playback: @escaping @Sendable () -> PlaybackContext = SystemAudioPlayback.current,
         onLiveTextStopped: @escaping () -> Void = {}) {
        self.profile = profile; self.recording = recording; self.stream = stream; self.uploader = uploader
        self.localEngine = localEngine; self.voiceprints = voiceprints
        self.archive = archive; self.capture = capture ?? AudioCapture()
        self.playback = playback; self.onLiveTextStopped = onLiveTextStopped
        monitor = adaptive ? AcousticMonitor() : nil
    }

    /// Protected mode never publishes an unfiltered interim transcript, so `onText` stays unused.
    func start(onText: @escaping (String) -> Void, onLevel: @escaping (Float) -> Void,
               onFailure: @escaping (Error) -> Void) async throws {
        started = true
        if monitor != nil { watchPlayback() }
        check = makeCheck { [weak stream] in stream?.append($0) }
        if check != nil { stream.start(onKeyRejected: onFailure, onStopped: onLiveTextStopped) }
        try await capture.start(format: AudioCapture.speechFormat, voiceProcessing: true, onBuffer: { [recording, archive, monitor, check] buffer in
            let pcm = buffer.pcm16
            if recording.append(pcm) == .overflow { return }
            archive?.append(pcm)
            monitor?.append(pcm24k: pcm)
            check?.append(pcm)
        }, onLevel: onLevel, onFailure: onFailure)
    }

    func stopMicrophone(at end: TimeInterval) async -> Bool { await capture.finish(at: end) }

    func finish(onStatus: @MainActor (String) -> Void) async throws -> String {
        let start = ContinuousClock.now
        defer { cancel() }
        let pcm = try recording.speech()
        onStatus("Verifying your voice…")
        var budget = Duration.seconds(5)
        if !started {
            // The recording comes from an earlier attempt, and this one has checked none of it.
            await checkAgain(pcm)
            budget += .seconds(pcm.count / (VoiceProfile.sampleRate * 2) / 3)
        }
        guard let check else { return try await transcribeWithoutCheck(pcm, onStatus: onStatus) }

        let result = await check.finish(within: budget)
        try Task.checkCancellation()
        // After a refusal or a lost connection, only a click sends anything again.
        if let ending = stream.ending { throw ending }
        let action = result.map {
            ProtectedSpeechRouting.decideForLocalGate(outcome: $0.outcome, verifiedPCMBytes: $0.verified.count)
        } ?? .cloudSpeakerMatch(reason: "the voice check could not keep up")
        Self.logger.info("route=\(String(describing: action), privacy: .public) gate=\(String(describing: start.duration(to: .now)), privacy: .public) maxSim=\(result?.outcome.maxSimilarity ?? -1, format: .fixed(precision: 3))")
        switch action {
        case .transcribeVerified:
            if result?.mayLackOwnWords == true { note = "Some of your words may be missing, because SpeakWay could not tell whose voice they were." }
            onStatus("Finishing your transcript…")
            if stream.started { return try await stream.finish() }
            return try await uploader.transcribe(pcm: result?.verified ?? Data()).text
        case .rejectUnmatched:
            throw SpeakerTranscription.unmatched
        case .cloudSpeakerMatch, .cloudCleanSpeech:
            stream.cancel()
            return try await match(pcm, onStatus: onStatus)
        }
    }

    func cancel() {
        capture.stop()
        playbackWatch?.cancel()
        monitor?.cancel()
        check?.cancel()
        stream.cancel()
        uploader.cancel()
    }

    // MARK: - Helpers

    /// Nil while the on-device speaker model is not ready.
    private func makeCheck(onVerified: @escaping @Sendable (Data) -> Void) -> VoiceCheck? {
        guard let localEngine, let voiceprints, !voiceprints.isEmpty else { return nil }
        // Adaptive starts relaxed in a quiet room and tightens as soon as another voice can be in the audio.
        return VoiceCheck(engine: localEngine, voiceprints: voiceprints, strict: { [weak monitor, weak recording] in
            guard let monitor, let recording else { return true }
            return recording.playbackMayLeak || monitor.hasLiveInterference
        }, onVerified: onVerified)
    }

    /// Speaker playback can start, or headphones can be unplugged, at any time during the recording.
    private func watchPlayback() {
        recording.playbackMayLeak = playback().mayLeakIntoMicrophone
        playbackWatch = Task.detached(priority: .utility) { [recording, playback] in
            while !recording.playbackMayLeak {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                if playback().mayLeakIntoMicrophone { recording.playbackMayLeak = true }
            }
        }
    }

    private func checkAgain(_ pcm: Data) async {
        monitor?.append(pcm24k: pcm)
        _ = await monitor?.finish()
        check = makeCheck { _ in }
        let second = VoiceProfile.sampleRate * 2
        for start in stride(from: 0, to: pcm.count, by: second) {
            check?.append(pcm[start..<min(start + second, pcm.count)])
        }
    }

    /// Asks OpenAI which speech is the user's.
    private func match(_ pcm: Data, onStatus: @MainActor (String) -> Void) async throws -> String {
        onStatus("Matching your voice…")
        let result = try await uploader.transcribe(.match(profile), pcm: pcm)
        if result.leavesOutWords { note = "Some of your words overlapped another voice and were left out." }
        return result.text
    }

    private func transcribeWithoutCheck(_ pcm: Data, onStatus: @MainActor (String) -> Void) async throws -> String {
        let mayLeak = recording.playbackMayLeak
        let acoustic = mayLeak ? .insufficientEvidence : await monitor?.finish() ?? .insufficientEvidence
        try Task.checkCancellation()
        let action = ProtectedSpeechRouting.decideForBatchFallback(adaptive: monitor != nil,
                                                                   playbackMayLeak: mayLeak, acoustic: acoustic)
        Self.logger.info("route=\(String(describing: action), privacy: .public) gate=notReady")
        guard action == .cloudCleanSpeech else { return try await match(pcm, onStatus: onStatus) }
        onStatus("Transcribing clean speech…")
        // Settings hides the speech model while this Mac cannot check the voice.
        return try await uploader.transcribe(.quietRoom(), pcm: pcm).text
    }
}
