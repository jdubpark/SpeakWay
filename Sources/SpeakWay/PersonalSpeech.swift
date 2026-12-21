import AVFoundation
import Foundation
import os
import SpeakWayCore

/// Thread-safe FIFO bridge between the background `LocalSpeakerGate` actor and `@MainActor`
/// streaming, keeping every verified chunk ordered through completion and HTTP fallback.
private final class VerifiedAudioQueue: Sendable {
    private struct State {
        var undrained: [Data] = []
        var allVerified = Data()
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func enqueue(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        state.withLock {
            $0.undrained.append(chunk)
            $0.allVerified.append(chunk)
        }
    }

    func drainPending() -> [Data] {
        state.withLock {
            let chunks = $0.undrained
            $0.undrained.removeAll(keepingCapacity: true)
            return chunks
        }
    }

    func allVerifiedPCM() -> Data {
        state.withLock { $0.allVerified }
    }

    func clear() {
        state.withLock {
            $0.undrained.removeAll()
            $0.allVerified = Data()
        }
    }
}

@MainActor final class PersonalSpeech: SpeechSession {
    private static let logger = Logger(subsystem: "com.speakway.mac", category: "VoiceMatching")
    private static let localVerificationFinishBudget: Duration = .seconds(5)

    private enum Strategy {
        /// Local CoreML speaker engine + enrolled voiceprints are ready:
        /// streams ONLY `LocalSpeakerGate`-verified segments live to `gpt-live-transcribe`.
        /// Unverified raw microphone audio never leaves this Mac on this path.
        case localGated(
            gate: LocalSpeakerGate,
            stream: OpenAIRealtimeStream,
            feedTask: Task<Void, Never>,
            feedContinuation: AsyncStream<Data>.Continuation,
            droppedInput: OSAllocatedUnfairLock<Bool>
        )
        /// Local CoreML model is still downloading or unavailable:
        /// runs streaming `AcousticMonitor` during capture and finishes over the warm
        /// pooled `SpeechHTTPClient` with cached AAC references and 16 kHz AAC uploads.
        case batchCloudFallback
    }

    private let key: String
    private let settings: Settings
    private let archive: RecordingArchive?
    private let mode: VoiceMode
    private let usageStore: UsageStore
    private let httpClient: SpeechHTTPClient
    private let cachedReference: CachedVoiceReference?
    private let localEngine: (any SpeakerEmbeddingEngine)?
    private let voiceprints: EnrolledVoiceprints?

    private let capture = AudioCapture()
    private var profile: VoiceProfile?
    private var recording: PCMRecording?
    private var acousticMonitor: AcousticMonitor?
    private let verifiedQueue = VerifiedAudioQueue()
    private var playbackContext = PlaybackContext(isOutputActive: false, isHeadphones: false)
    private var strategy: Strategy = .batchCloudFallback
    private var activeHTTPMeter: SpeechUsageMeter?
    private var cancelled = false
    private var started = false
    private var finishing = false
    private var captureError: Error?

    init(key: String, settings: Settings, profile: VoiceProfile,
         cachedReference: CachedVoiceReference? = nil,
         httpClient: SpeechHTTPClient,
         localEngine: (any SpeakerEmbeddingEngine)? = nil,
         voiceprints: EnrolledVoiceprints? = nil,
         archive: RecordingArchive?, mode: VoiceMode, usageStore: UsageStore) {
        self.key = key
        self.settings = settings
        self.profile = profile
        self.cachedReference = cachedReference
        self.httpClient = httpClient
        self.localEngine = localEngine
        self.voiceprints = voiceprints
        self.archive = archive
        self.mode = mode
        self.usageStore = usageStore
    }

    func start(onText: @escaping (String) -> Void, onLevel: @escaping (Float) -> Void,
               onFailure: @escaping (Error) -> Void) async throws {
        _ = onText // Protected mode never publishes an unfiltered interim transcript.
        try Task.checkCancellation()
        guard !cancelled else { throw CancellationError() }
        guard !started else { throw SpeakWayError.message("This recording has already started.") }
        started = true
        captureError = nil

        let maxBytes = VoiceProfile.sampleRate * 2 * 310
        let recording = PCMRecording(maxBytes: maxBytes)
        self.recording = recording
        playbackContext = SystemAudioPlayback.current()

        let monitor = AcousticMonitor()
        acousticMonitor = monitor

        var gateInput: AsyncStream<Data>.Continuation?
        var droppedInputFlag: OSAllocatedUnfairLock<Bool>?
        if let localEngine, let voiceprints, !voiceprints.isEmpty {
            let queue = verifiedQueue
            let gate = LocalSpeakerGate(engine: localEngine, voiceprints: voiceprints) { [weak self] verifiedChunk in
                queue.enqueue(verifiedChunk)
                Task { @MainActor [weak self] in
                    self?.drainVerifiedAudioIfGated()
                }
            }
            // Always match starts strict; Adaptive starts relaxed in quiet rooms and tightens
            // immediately if speaker output is active or competing vocal noise appears.
            let initialStrict = !settings.adaptiveVoiceMatching || playbackContext.mayLeakIntoMicrophone
            if initialStrict {
                Task { await gate.setStrictMode(true) }
            }

            let meter = SpeechUsageMeter(store: usageStore, mode: mode, model: settings.transcriptionModel)
            let gatedStream = OpenAIRealtimeStream(key: key, model: settings.transcriptionModel,
                                                   locale: settings.locale, usage: meter)
            gatedStream.start()

            let droppedFlag = OSAllocatedUnfairLock(initialState: false)
            let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(600))
            let feedTask = Task {
                for await chunk in stream {
                    guard !Task.isCancelled else { break }
                    if monitor.hasLiveInterference {
                        await gate.setStrictMode(true)
                    }
                    await gate.append(pcm24k: chunk)
                }
            }
            gateInput = continuation
            droppedInputFlag = droppedFlag
            strategy = .localGated(gate: gate, stream: gatedStream, feedTask: feedTask,
                                   feedContinuation: continuation, droppedInput: droppedFlag)
        } else {
            strategy = .batchCloudFallback
        }

        let archive = archive
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000, channels: 1, interleaved: true)!
        do {
            try await capture.start(format: format, voiceProcessing: true, onBuffer: { buffer in
                guard let samples = buffer.int16ChannelData?[0], buffer.frameLength > 0 else { return }
                let byteCount = Int(buffer.frameLength) * 2
                let bytes = UnsafeRawBufferPointer(start: samples, count: byteCount)
                let result = recording.append(bytes)
                if result == .overflow { return }
                let chunk = Data(bytes: samples, count: byteCount)
                archive?.append(chunk)
                monitor.append(pcm24k: chunk)
                if let gateInput {
                    if case .dropped = gateInput.yield(chunk) {
                        droppedInputFlag?.withLock { $0 = true }
                    }
                }
            }, onLevel: onLevel, onFailure: { [weak self] error in
                guard let self, !self.cancelled else { return }
                self.captureError = error
                onFailure(error)
            })
            guard !cancelled, !Task.isCancelled else { throw CancellationError() }
        } catch {
            cancel()
            started = false
            throw error
        }
    }

    func finish(onStatus: @MainActor (String) -> Void) async throws -> String {
        defer { cancel() }
        let finishStart = ContinuousClock.now
        try Task.checkCancellation()
        guard !cancelled else { throw CancellationError() }
        guard started, !finishing, let recording, let profile else {
            throw SpeakWayError.message("There is no active recording to finish.")
        }
        finishing = true
        capture.stop()
        if let captureError { throw captureError }
        let pcm = try recording.snapshot()
        guard !cancelled else { throw CancellationError() }
        guard pcm.count >= ProtectedSpeechRouting.minimumVerifiedBytes else {
            throw SpeakWayError.message("The recording was too short. Speak for at least a moment, then press Fn again.")
        }

        switch strategy {
        case .localGated(let gate, let gatedStream, let feedTask, let feedContinuation, let droppedInput):
            onStatus("Verifying your voice…")
            feedContinuation.finish()
            let tGate = ContinuousClock.now
            let outcome = await Self.finishGateWithinBudget(feedTask: feedTask, gate: gate,
                                                            budget: Self.localVerificationFinishBudget)
            let gateMs = Self.milliseconds(since: tGate)
            try Task.checkCancellation()
            guard !cancelled else { throw CancellationError() }

            // If input overflowed or local verification timed out, escalate full PCM to cloud matching.
            guard let outcome, !droppedInput.withLock({ $0 }) else {
                feedTask.cancel()
                gatedStream.cancel()
                let reason = droppedInput.withLock({ $0 }) ? "gate queue overflow" : "local verification timed out"
                Self.logger.info("route=localGated->cloudFallback reason=\(reason, privacy: .public) gateMs=\(gateMs, format: .fixed(precision: 1))")
                onStatus("Matching your voice…")
                return try await transcribeOverHTTP(route: .match(profile), pcm: pcm, finishStart: finishStart,
                                                    label: "localGatedFallback(\(reason))", maxSim: nil)
            }

            drainVerifiedAudio(into: gatedStream)
            let verifiedPCM = verifiedQueue.allVerifiedPCM()
            let action = ProtectedSpeechRouting.decideForLocalGate(
                outcome: outcome,
                streamHealthy: !gatedStream.hasFailed,
                verifiedPCMBytes: verifiedPCM.count
            )
            let maxSim: Float? = switch outcome {
            case .verified(_, _, _, _, let sim), .noMatchedSpeech(_, let sim), .ambiguousNeedsCloudMatch(_, let sim): sim
            }

            switch action {
            case .finishGatedLiveStream:
                onStatus("Finishing your transcript…")
                let tNet = ContinuousClock.now
                do {
                    let text = try await gatedStream.finish()
                    Self.logger.info("route=localGatedLive gateMs=\(gateMs, format: .fixed(precision: 1)) netMs=\(Self.milliseconds(since: tNet), format: .fixed(precision: 1)) totalMs=\(Self.milliseconds(since: finishStart), format: .fixed(precision: 1)) maxSim=\(maxSim ?? -1, format: .fixed(precision: 3))")
                    return text
                } catch {
                    gatedStream.cancel()
                    try Task.checkCancellation()
                    guard !cancelled else { throw CancellationError() }
                    onStatus("Transcribing your voice…")
                    return try await transcribeOverHTTP(route: .quietRoom, pcm: verifiedPCM, finishStart: finishStart,
                                                        label: "localGatedHTTPFallback", maxSim: maxSim)
                }

            case .transcribeVerifiedPCMOverHTTP:
                gatedStream.cancel()
                onStatus("Transcribing your voice…")
                return try await transcribeOverHTTP(route: .quietRoom, pcm: verifiedPCM, finishStart: finishStart,
                                                    label: "localGatedHTTPFallback", maxSim: maxSim)

            case .cloudSpeakerMatch(let reason):
                gatedStream.cancel()
                Self.logger.info("route=localGated->cloudMatch reason=\(reason, privacy: .public) gateMs=\(gateMs, format: .fixed(precision: 1)) maxSim=\(maxSim ?? -1, format: .fixed(precision: 3))")
                onStatus("Matching your voice…")
                return try await transcribeOverHTTP(route: .match(profile), pcm: pcm, finishStart: finishStart,
                                                    label: "localGatedCloudMatch(\(reason))", maxSim: maxSim)

            case .rejectUnmatched:
                gatedStream.cancel()
                Self.logger.info("route=localGatedRejected gateMs=\(gateMs, format: .fixed(precision: 1)) totalMs=\(Self.milliseconds(since: finishStart), format: .fixed(precision: 1)) maxSim=\(maxSim ?? -1, format: .fixed(precision: 3))")
                throw Self.unmatchedError()

            case .cloudCleanSpeech:
                gatedStream.cancel()
                onStatus("Transcribing clean speech…")
                return try await transcribeOverHTTP(route: .quietRoom, pcm: verifiedPCM, finishStart: finishStart,
                                                    label: "localGatedClean", maxSim: maxSim)
            }

        case .batchCloudFallback:
            var acoustic = AcousticVerdict.insufficientEvidence
            var acousticMs = 0.0
            if settings.adaptiveVoiceMatching && !playbackContext.mayLeakIntoMicrophone {
                let tAcoustic = ContinuousClock.now
                acoustic = await acousticMonitor?.finish() ?? .insufficientEvidence
                acousticMs = Self.milliseconds(since: tAcoustic)
            }
            try Task.checkCancellation()
            guard !cancelled else { throw CancellationError() }
            let action = ProtectedSpeechRouting.decideForBatchFallback(
                adaptive: settings.adaptiveVoiceMatching,
                playbackMayLeak: playbackContext.mayLeakIntoMicrophone,
                acoustic: acoustic
            )
            switch action {
            case .cloudCleanSpeech:
                onStatus("Transcribing clean speech…")
                return try await transcribeOverHTTP(route: .quietRoom, pcm: pcm, finishStart: finishStart,
                                                    label: "batchClean(acousticMs=\(String(format: "%.1f", acousticMs)))", maxSim: nil)
            default:
                onStatus("Matching your voice…")
                return try await transcribeOverHTTP(route: .match(profile), pcm: pcm, finishStart: finishStart,
                                                    label: "batchMatch(acousticMs=\(String(format: "%.1f", acousticMs)))", maxSim: nil)
            }
        }
    }

    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        capture.stop()
        acousticMonitor?.cancel(); acousticMonitor = nil
        verifiedQueue.clear()
        if case .localGated(_, let stream, let feedTask, let feedContinuation, _) = strategy {
            feedContinuation.finish()
            feedTask.cancel()
            stream.cancel()
        }
        strategy = .batchCloudFallback
        recording?.discard()
        recording = nil
        profile = nil
        activeHTTPMeter?.finish(providerSeconds: nil, completed: false)
        activeHTTPMeter = nil
    }

    // MARK: - Helpers

    private func drainVerifiedAudioIfGated() {
        guard !cancelled, !finishing else { return }
        if case .localGated(_, let stream, _, _, _) = strategy {
            drainVerifiedAudio(into: stream)
        }
    }

    private func drainVerifiedAudio(into stream: OpenAIRealtimeStream) {
        for chunk in verifiedQueue.drainPending() {
            stream.append(chunk)
        }
    }

    private static func finishGateWithinBudget(feedTask: Task<Void, Never>,
                                               gate: LocalSpeakerGate,
                                               budget: Duration) async -> LocalSpeakerGate.GateOutcome? {
        await withTaskGroup(of: LocalSpeakerGate.GateOutcome?.self) { group in
            group.addTask {
                await feedTask.value
                guard !Task.isCancelled else { return nil }
                return await gate.finish()
            }
            group.addTask {
                try? await Task.sleep(for: budget)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private func transcribeOverHTTP(route: SpeakerTranscription, pcm: Data,
                                    finishStart: ContinuousClock.Instant,
                                    label: String, maxSim: Float?) async throws -> String {
        let tPrep = ContinuousClock.now
        let upload = try await route.prepare(pcm: pcm, key: key, locale: settings.locale,
                                             cachedReference: cachedReference)
        let prepMs = Self.milliseconds(since: tPrep)
        try Task.checkCancellation()
        guard !cancelled else { throw CancellationError() }

        let meter = SpeechUsageMeter(store: usageStore, mode: mode, model: upload.modelName)
        activeHTTPMeter = meter
        meter.willSendAudio()
        let tNet = ContinuousClock.now
        let (data, http) = try await httpClient.send(upload.request)
        let netMs = Self.milliseconds(since: tNet)
        let successfulResponse = (200..<300).contains(http.statusCode)
        if successfulResponse {
            meter.didSendAudio(bytes: upload.sentPCMBytes)
            meter.finish(providerSeconds: upload.providerDuration(in: data), completed: true)
            activeHTTPMeter = nil
        }
        try Task.checkCancellation()
        guard !cancelled else { throw CancellationError() }
        guard successfulResponse else { throw Self.httpError(http.statusCode) }
        let result = try upload.transcript(from: data)
        try Task.checkCancellation()
        guard !cancelled else { throw CancellationError() }
        let simText = maxSim.map { String(format: "%.3f", $0) } ?? "n/a"
        Self.logger.info("route=\(label, privacy: .public) model=\(upload.modelName, privacy: .public) prepMs=\(prepMs, format: .fixed(precision: 1)) netMs=\(netMs, format: .fixed(precision: 1)) totalMs=\(Self.milliseconds(since: finishStart), format: .fixed(precision: 1)) bodyBytes=\(upload.request.httpBody?.count ?? 0) maxSim=\(simText, privacy: .public)")
        return result
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let duration = start.duration(to: .now)
        return Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
    }

    private static func unmatchedError() -> SpeakWayError {
        .message("No words were confidently matched to your voice. Check the sample or try speaking more clearly.")
    }

    private static func httpError(_ status: Int) -> SpeakWayError {
        switch status {
        case 401, 403:
            return .message("OpenAI rejected this request. Check your API key and access to the transcription model.")
        case 413:
            return .message("OpenAI rejected the audio as too large. Record a shorter turn and try again.")
        case 429:
            return .message("OpenAI is rate limiting transcription requests. Wait a moment, then try again.")
        case 400:
            return .message("OpenAI could not accept the audio transcription request. Check model access and try again.")
        default:
            return .message("OpenAI transcription failed with HTTP \(status). Check your connection and model access, then try again.")
        }
    }
}
