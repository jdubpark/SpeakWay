import AVFoundation
import Foundation
import Network
import Synchronization
import Testing
@testable import SpeakWay
@testable import SpeakWayCore

/// Runs the real speech sessions with a fake microphone, a loopback realtime server,
/// and stubbed uploads. No audio is recorded and nothing leaves this Mac.
struct SpeechSessionTests {
    @Test @MainActor func aHealthyStreamGetsEveryWordIncludingTheLastBuffer() async throws {
        let turn = try await Turn()
        try await turn.start()
        turn.microphone.feed(tone(500))
        turn.microphone.lastBuffer = tone(80)
        #expect(try await turn.finish() == "live transcript")
        #expect(turn.server.audio == tone(500) + tone(80))
        #expect(turn.uploads.models.isEmpty && turn.failures.isEmpty)
        #expect(turn.usage.records.map(\.model) == ["gpt-live-transcribe"])
    }

    @Test @MainActor func aLostConnectionKeepsRecordingAndOnlyAnotherAttemptSendsTheWholeRecording() async throws {
        let turn = try await Turn(dropAfterBytes: 400 * 48)
        turn.uploads.responses = [(200, #"{"text":"whole recording"}"#)]
        try await turn.start()
        turn.microphone.feed(tone(500))
        try await eventually { turn.liveTextStopped == 1 }
        // The last words are 30 dB quieter than the first ones.
        turn.microphone.feed(tone(500, amplitude: 14_142) + silence(400) + tone(600, amplitude: 424))
        do { _ = try await turn.finish(); Issue.record("The connection was lost") }
        catch { #expect(error.localizedDescription.hasPrefix("The connection to OpenAI was lost")) }
        #expect(turn.failures.isEmpty && turn.uploads.models.isEmpty)
        let again = try turn.makeSpeech(recording: turn.speech.recording)
        #expect(try await again.finish(onStatus: { _ in }) == "whole recording")
        #expect(turn.uploads.models == ["gpt-transcribe"])
        // Both requests can be billed, so each has a receipt.
        let upload = try #require(turn.usage.records.first { $0.model == "gpt-transcribe" })
        #expect(abs(try #require(upload.audioSeconds) - 2) < 0.01)
        #expect(turn.usage.records.count == 2)
    }

    @Test @MainActor func anErrorFromOpenAIIsShownAndNothingIsSentAgainWithoutAClick() async throws {
        for onlyMyVoice in [false, true] {
            for (answer, message) in [(RealtimeFixture.failure("The model is overloaded."), "The model is overloaded."),
                                      (#"{"type":"#, "could not read")] {
                let turn = try await Turn(onlyMyVoice: onlyMyVoice, answer: answer)
                try await turn.start()
                turn.microphone.feed(tone(1_600) + silence(400))
                do { _ = try await turn.finish(); Issue.record("An error is not a transcript") }
                catch { #expect(error.localizedDescription.contains(message)) }
                #expect(turn.uploads.models.isEmpty && turn.speech.recording.count == (tone(1_600) + silence(400)).count)
            }
        }
    }

    @Test @MainActor func aFailedOrEmptyAnswerKeepsTheAudioForOneMoreAttemptPerClick() async throws {
        for answer in [(503, "{}"), (200, #"{"text":""}"#)] {
            let turn = try await Turn(dropAfterBytes: 1)
            turn.uploads.responses = [answer, (200, #"{"text":"last attempt"}"#)]
            let controller = try await turn.startController()
            turn.microphone.feed(tone(1_000))
            try await eventually { turn.liveTextStopped == 1 }
            controller.finish()
            for attempts in 0...1 {
                try await eventually { controller.phase == .failed }
                #expect(turn.uploads.models.count == attempts && controller.canRetry)
                // A model chosen in Settings after the first upload failed applies to the next one.
                if attempts == 1 { turn.settings.transcriptionModel = "gpt-4o-transcribe" }
                controller.retry(settings: turn.settings, session: { try turn.makeSpeech(recording: $0) }) { request, _ in TextResult(text: request.transcript) }
            }
            try await eventually { controller.phase == .ready }
            #expect(controller.result?.text == "last attempt" && turn.uploads.models == ["gpt-transcribe", "gpt-4o-transcribe"])
        }
    }

    @Test @MainActor func aRejectedKeyStopsTheTurnWithoutUploading() async throws {
        let server = try HTTPFixture()
        let address = try await server.start(); defer { server.stop() }
        server.handler = { connection, _ in
            HTTPFixture.send(HTTPFixture.headers(length: 0, status: 401), on: connection)
        }
        for onlyMyVoice in [false, true] {
            let turn = try await Turn(onlyMyVoice: onlyMyVoice, realtimeURL: URL(string: "ws://127.0.0.1:\(address.port!)/realtime")!)
            try await turn.start()
            // This voice is unclear, which would send the recording to the cloud matcher.
            let speech = tone(1_400, user: 0.36) + silence(400)
            turn.microphone.feed(speech)
            try await eventually { !turn.failures.isEmpty }
            #expect(turn.failures.first?.localizedDescription.contains("API key") == true)
            await #expect(throws: SpeechUploader.RequestFailed.self) { try await turn.finish() }
            #expect(turn.liveTextStopped == 0 && turn.uploads.models.isEmpty)
            #expect(turn.speech.recording.count == speech.count) // A new key can still transcribe it.
        }
    }

    @Test @MainActor func theMicrophoneIsOffBeforeTheNetworkWaitAndAnInterruptedTurnSendsNothingMore() async throws {
        let turn = try await Turn(ready: false)
        let controller = try await turn.startController()
        turn.microphone.feed(tone(1_000))
        try await eventually { turn.server.connected }
        controller.finish()
        try await eventually { controller.phase == .processing }
        #expect(turn.microphone.isOff)
        #expect(controller.interrupt("The Mac locked."))
        turn.server.makeReady()
        try await Task.sleep(for: .milliseconds(300))
        #expect(turn.server.audio.isEmpty && turn.uploads.models.isEmpty && controller.canRetry)
    }

    @Test @MainActor func unclearSpeechGoesToTheCloudMatcherOnceAndToNoOtherModel() async throws {
        let mixed = tone(1_600, amplitude: 2_000) + silence(400) + tone(1_400, user: 0.36, amplitude: 20_000) + silence(400)
        let noMatch = #"{"text":"every voice","segments":[{"speaker":"speaker_0","text":"other","start":0,"end":1}]}"#
        for answer in [(404, "{}"), (503, "{}"), (200, noMatch)] {
            let turn = try await Turn(onlyMyVoice: true)
            turn.uploads.responses = [answer, (200, #"{"text":"every voice"}"#)]
            try await turn.start()
            turn.microphone.feed(mixed)
            await #expect(throws: (any Error).self) { try await turn.finish() }
            #expect(turn.uploads.models == [SpeakerTranscription.model] && turn.speech.recording.count == mixed.count)
            // Only verified speech reached the live connection.
            #expect(turn.server.audio.count <= tone(1_600).count)
            guard answer.0 != 200 else { continue }
            let match = try #require(turn.usage.records.first { $0.model == SpeakerTranscription.model })
            #expect(match.knownCostUSD == 0 && !match.hasUnknownCost)
        }
    }

    @Test @MainActor func aCloudMatchNeverFollowsALostConnection() async throws {
        let turn = try await Turn(onlyMyVoice: true, dropAfterBytes: 1)
        try await turn.start()
        turn.microphone.feed(tone(1_600, amplitude: 2_000) + silence(400))
        try await eventually { turn.liveTextStopped == 1 }
        turn.microphone.feed(tone(1_400, user: 0.36, amplitude: 20_000) + silence(400))
        await #expect(throws: SpeechUploader.RequestFailed.self) { try await turn.finish() }
        #expect(turn.uploads.models.isEmpty && turn.failures.isEmpty)
    }

    @Test @MainActor func aShortSoundThatCouldBeAWordLeavesANote() async throws {
        for (part, noted) in [(tone(200, user: 0.5), true), (tone(200, user: 0), false)] {
            let turn = try await Turn(onlyMyVoice: true)
            try await turn.start()
            turn.microphone.feed(tone(1_600) + silence(3_000) + part + silence(400))
            #expect(try await turn.finish() == "live transcript")
            #expect((turn.speech.note != nil) == noted)
        }
    }

    @Test @MainActor func anotherAttemptChecksTheKeptRecordingBeforeItSendsAnything() async throws {
        let turn = try await Turn(onlyMyVoice: true, dropAfterBytes: 1)
        turn.uploads.responses = [(200, #"{"text":"my words"}"#)]
        try await turn.start()
        // A clear stranger speaks after the user.
        let mine = tone(1_600)
        turn.microphone.feed(mine + silence(600) + tone(1_600, user: 0) + silence(400))
        await #expect(throws: SpeechUploader.RequestFailed.self) { try await turn.finish() }
        let again = try turn.makeSpeech(recording: turn.speech.recording)
        #expect(try await again.finish(onStatus: { _ in }) == "my words")
        #expect(turn.uploads.models == ["gpt-transcribe"])
        let sent = try #require(turn.usage.records.first { $0.model == "gpt-transcribe" })
        #expect(abs(try #require(sent.audioSeconds) - 1.6) < 0.3)
    }

    @Test @MainActor func aStalledSpeakerModelHoldsNeitherTheTurnNorItsAudio() async throws {
        weak var stream: OpenAIRealtimeStream?, recording: PCMRecording?
        let start = ContinuousClock.now
        do {
            let turn = try await Turn(onlyMyVoice: true, engine: StalledEngine())
            turn.uploads.responses = [(200, #"{"segments":[{"speaker":"me","text":"mine","start":0,"end":1}]}"#)]
            try await turn.start()
            turn.microphone.feed(tone(2_000))
            #expect(try await turn.finish() == "mine")
            stream = turn.stream; recording = turn.speech.recording
        }
        try await eventually { stream == nil && recording == nil }
        #expect(start.duration(to: .now) < .seconds(9)) // The model needs 12 seconds.
    }

    @Test @MainActor func adaptiveMatchingTurnsStrictWhenPlaybackStartsDuringTheRecording() async throws {
        for playbackStarts in [false, true] {
            let playing = Mutex(false)
            let turn = try await Turn(onlyMyVoice: true, adaptive: true, playback: {
                PlaybackContext(isOutputActive: playing.withLock { $0 }, isHeadphones: false)
            })
            turn.uploads.responses = [(200, #"{"segments":[{"speaker":"me","text":"matched","start":0,"end":1}]}"#)]
            try await turn.start()
            if playbackStarts {
                playing.withLock { $0 = true }
                try await eventually { turn.speech.recording.playbackMayLeak }
                playing.withLock { $0 = false } // The sound stays in the recording after the player stops.
            }
            // This voice passes in a quiet room only. The turn is shorter than the 1.15 seconds after which
            // the listener for other sounds gives its first answer, so only playback can make it strict.
            turn.microphone.feed(tone(900, user: 0.47) + silence(200))
            #expect(try await turn.finish() == (playbackStarts ? "matched" : "live transcript"))
            #expect(turn.speech.recording.playbackMayLeak == playbackStarts)
        }
    }

    @Test func onlyAudioCapturedBeforeTheFinishPressIsKept() async {
        let fence = CaptureFence()
        let kept = Mutex<[Int]>([])
        let deliver = { @Sendable (start: Double?) in
            fence.deliver(frames: 4_800, sampleRate: 48_000, start: start) { frames, _ in kept.withLock { $0.append(frames) }; return frames }
        }
        deliver(10.0)
        let closing = Task { await fence.close(at: 10.25) }
        try? await Task.sleep(for: .milliseconds(20))
        for start in [10.1, 10.2, 10.3] { deliver(start) }
        #expect(await closing.value)
        // The press came in the middle of the third buffer. The fourth one was captured after it.
        #expect(kept.withLock { $0 } == [4_800, 4_800, 2_400])

        // A microphone that sends nothing more cannot hold up the turn, but its last words may be missing.
        let silent = CaptureFence()
        #expect(await !silent.close(at: 0))
        silent.deliver(frames: 4_800, sampleRate: 48_000, start: 0) { _, _ in Issue.record("The fence is closed"); return 0 }
        // A buffer that gave no usable audio is not a sign of life.
        let broken = CaptureFence()
        broken.deliver(frames: 4_800, sampleRate: 48_000, start: 0) { _, _ in 0 }
        #expect(broken.deliveredFrames == 0 && fence.deliveredFrames == 12_000)
    }

    @Test func aRecordingThatMayLackAudioIsReported() async {
        // Every buffer spans 100 ms. The last one arrives as the press falls in its middle.
        for (lost, untimed, complete) in [(false, false, true), (true, false, false), (false, true, false)] {
            let fence = CaptureFence(), kept = Mutex<[Int]>([])
            let deliver = { @Sendable (start: Double?, lost: Bool) in
                fence.deliver(frames: 4_800, sampleRate: 48_000, start: start) { frames, _ in kept.withLock { $0.append(frames) }; return lost ? nil : frames }
            }
            let now = ProcessInfo.processInfo.systemUptime
            deliver(now - 0.15, lost)
            let closing = Task { await fence.close(at: now - 0.05) }
            try? await Task.sleep(for: .milliseconds(100))
            // Without a time stamp, a buffer that arrives after the press ended after it.
            deliver(untimed ? nil : now - 0.05, false)
            #expect(await closing.value == complete)
            #expect(kept.withLock { $0 } == [4_800, 0])
        }
    }
}

/// A speaker model that never answers in time.
private actor StalledEngine: SpeakerEmbeddingEngine {
    func embedding(for16kHz samples: [Float]) async throws -> [Float] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().asyncAfter(deadline: .now() + 12) { continuation.resume() }
        }
        return [1, 0]
    }
}

@MainActor private final class Turn {
    let microphone = FakeMicrophone()
    let server: RealtimeFixture
    let uploads: UploadStub
    let usage = UsageStore(directory: nil)
    var failures: [Error] = []
    var liveTextStopped = 0
    var settings = Settings()
    private(set) var speech: (any SpeechSession)!
    private(set) weak var stream: OpenAIRealtimeStream?
    private let key = "test-\(UUID().uuidString)"
    private let url: URL
    private let engine: any SpeakerEmbeddingEngine
    private let playback: @Sendable () -> PlaybackContext

    init(onlyMyVoice: Bool = false, adaptive: Bool = false, dropAfterBytes: Int? = nil, ready: Bool = true,
         answer: String = RealtimeFixture.transcript, realtimeURL: URL? = nil, engine: any SpeakerEmbeddingEngine = ToneEngine(),
         playback: @escaping @Sendable () -> PlaybackContext = { PlaybackContext(isOutputActive: false, isHeadphones: false) }) async throws {
        server = try RealtimeFixture(dropAfterBytes: dropAfterBytes, ready: ready, answer: answer)
        let address = try await server.start()
        url = realtimeURL ?? address
        uploads = UploadStub(key: key)
        self.engine = engine; self.playback = playback
        settings.locale = "en-US"; settings.transcriptionModel = "gpt-live-transcribe"
        settings.onlyMyVoice = onlyMyVoice; settings.adaptiveVoiceMatching = adaptive
        speech = try makeSpeech(recording: PCMRecording())
    }

    func makeSpeech(recording: PCMRecording) throws -> any SpeechSession {
        let uploader = SpeechUploader(key: key, settings: settings, mode: .dictate, usage: usage, client: uploads.client)
        let stream = OpenAIRealtimeStream(key: key, settings: settings,
                                          usage: SpeechUsageMeter(store: usage, mode: .dictate, model: settings.transcriptionModel), url: url)
        self.stream = stream
        let onLiveTextStopped: () -> Void = { [weak self] in self?.liveTextStopped += 1 }
        guard settings.onlyMyVoice else {
            return LiveSpeech(recording: recording, stream: stream, uploader: uploader, capture: microphone, onLiveTextStopped: onLiveTextStopped)
        }
        return PersonalSpeech(
            profile: try VoiceProfile(pcm: tone(2_000)), adaptive: settings.adaptiveVoiceMatching, recording: recording, stream: stream, uploader: uploader,
            localEngine: engine, voiceprints: EnrolledVoiceprints(sourceSamples: VoiceSamples(), embeddings: [.english: [1, 0]]),
            capture: microphone, playback: playback, onLiveTextStopped: onLiveTextStopped)
    }

    func start() async throws {
        try await speech.start(onText: { _ in }, onLevel: { _ in }, onFailure: { [weak self] in self?.failures.append($0) })
    }
    func finish() async throws -> String {
        _ = await speech.stopMicrophone(at: ProcessInfo.processInfo.systemUptime)
        return try await speech.finish(onStatus: { _ in })
    }
    func startController() async throws -> VoiceController {
        let controller = VoiceController()
        controller.start(mode: .dictate, selection: "", settings: settings, session: speech) { request, _ in TextResult(text: request.transcript) }
        try await eventually { controller.phase == .listening }
        return controller
    }
}

@MainActor private final class FakeMicrophone: AudioCapture {
    /// Arrives after the finish press, like the buffer that holds the last word.
    var lastBuffer = Data()
    private var onBuffer: ((AVAudioPCMBuffer) -> Void)?
    private var format: AVAudioFormat?

    override func start(format: AVAudioFormat, voiceProcessing: Bool, onBuffer: @escaping (AVAudioPCMBuffer) -> Void,
                        onLevel: @escaping (Float) -> Void, onFailure: @escaping (Error) -> Void) async throws {
        self.format = format; self.onBuffer = onBuffer
    }
    var isOff: Bool { onBuffer == nil }
    override func finish(at end: TimeInterval) async -> Bool { feed(lastBuffer); stop(); return true }
    override func stop() { onBuffer = nil }

    func feed(_ pcm: Data) {
        for start in stride(from: 0, to: pcm.count, by: 4_800) {
            let chunk = pcm[start..<min(start + 4_800, pcm.count)]
            guard let format, let onBuffer,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunk.count / 2)) else { return }
            buffer.frameLength = buffer.frameCapacity
            chunk.copyBytes(to: UnsafeMutableRawBufferPointer(start: buffer.int16ChannelData![0], count: chunk.count))
            onBuffer(buffer)
        }
    }
}

/// A loopback stand-in for OpenAI's realtime transcription socket.
@MainActor private final class RealtimeFixture {
    private let listener: NWListener
    private let dropAfterBytes: Int?
    /// What OpenAI sends once it has the whole recording.
    private let answer: String
    nonisolated static let transcript = #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"1","transcript":"live transcript"}"#
    static func failure(_ message: String) -> String {
        #"{"type":"conversation.item.input_audio_transcription.failed","item_id":"1","error":{"message":"\#(message)"}}"#
    }
    private var ready: Bool
    private var connections: [NWConnection] = []
    private(set) var connected = false
    private(set) var audio = Data()

    init(dropAfterBytes: Int?, ready: Bool, answer: String) throws {
        self.dropAfterBytes = dropAfterBytes; self.ready = ready; self.answer = answer
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let webSocket = NWProtocolWebSocket.Options(); webSocket.autoReplyPing = true
        parameters.defaultProtocolStack.applicationProtocols.insert(webSocket, at: 0)
        listener = try NWListener(using: parameters)
    }
    deinit { listener.cancel() }

    func makeReady() {
        ready = true
        for connection in connections { send(#"{"type":"session.updated"}"#, on: connection) }
    }

    func start() async throws -> URL {
        let ready = SpeechEvent()
        listener.stateUpdateHandler = { state in
            Task { @MainActor in
                if case .ready = state { ready.resolve(.success(())) }
                if case .failed(let error) = state { ready.resolve(.failure(error)) }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                self?.connections.append(connection)
                connection.start(queue: .main)
                self?.receive(connection)
            }
        }
        listener.start(queue: .main)
        try await ready.wait(timeout: .seconds(5), message: "The loopback server did not start.")
        return URL(string: "ws://127.0.0.1:\(listener.port!.rawValue)/realtime")!
    }

    private func receive(_ connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            Task { @MainActor in
                guard let self, let data, error == nil,
                      let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
                switch event["type"] as? String {
                case "session.update":
                    self.connected = true
                    if self.ready { self.send(#"{"type":"session.updated"}"#, on: connection) }
                case "input_audio_buffer.append":
                    self.audio.append(Data(base64Encoded: event["audio"] as? String ?? "") ?? Data())
                    if let limit = self.dropAfterBytes, self.audio.count >= limit { connection.cancel(); return }
                case "input_audio_buffer.commit":
                    self.send(#"{"type":"input_audio_buffer.committed","item_id":"1"}"#, on: connection)
                    self.send(self.answer, on: connection)
                default: break
                }
                self.receive(connection)
            }
        }
    }

    private func send(_ text: String, on connection: NWConnection) {
        let context = NWConnection.ContentContext(identifier: "text", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        connection.send(content: Data(text.utf8), contentContext: context, completion: .idempotent)
    }
}

/// Answers one test's uploads in order. Each test has its own key, so parallel tests stay apart.
private final class UploadStub: Sendable {
    private struct State { var responses: [(Int, String)] = []; var models: [String] = [] }
    private static let stubs = Mutex<[String: UploadStub]>([:])
    private let state = Mutex(State())
    let client: SpeechHTTPClient

    init(key: String) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        client = SpeechHTTPClient(session: URLSession(configuration: configuration))
        Self.stubs.withLock { $0["Bearer \(key)"] = self }
    }
    var responses: [(Int, String)] {
        get { state.withLock { $0.responses } }
        set { state.withLock { $0.responses = newValue } }
    }
    var models: [String] { state.withLock { $0.models } }

    private final class StubProtocol: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            var body = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open()
                var bytes = [UInt8](repeating: 0, count: 65_536)
                while true {
                    let count = stream.read(&bytes, maxLength: bytes.count)
                    if count <= 0 { break }
                    body.append(contentsOf: bytes[..<count])
                }
                stream.close()
            }
            // The model is the first multipart field.
            let model = String(decoding: body.prefix(400), as: UTF8.self).components(separatedBy: "\r\n").dropFirst(3).first ?? ""
            let stub = UploadStub.stubs.withLock { $0[request.value(forHTTPHeaderField: "Authorization") ?? ""] }
            let answer = stub?.state.withLock { state -> (Int, String)? in
                state.models.append(model)
                return state.responses.isEmpty ? nil : state.responses.removeFirst()
            }
            guard let (status, text) = answer ?? nil else {
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)); return
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(text.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }
}
