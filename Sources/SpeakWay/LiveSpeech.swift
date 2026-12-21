import AVFoundation
import SpeakWayCore

@MainActor final class LiveSpeech: SpeechSession {
    private let key: String
    private let settings: Settings
    private let capture = AudioCapture()
    private var openAIStream: OpenAIRealtimeStream?
    private var socket: URLSessionWebSocketTask?
    private var networkSession: URLSession?
    private var receiveTask: Task<Void, Never>?
    private var sender: BufferedAudioSender?
    private var cartesiaTranscript = CartesiaTranscript()
    private var isCartesia: Bool { settings.speechProvider == .cartesia }
    private let completed = SpeechEvent()
    private var cancelled = false
    private var byteCount = 0
    private let archive: RecordingArchive?
    private let usage: SpeechUsageMeter?
    init(key: String, settings: Settings, archive: RecordingArchive? = nil, usage: SpeechUsageMeter? = nil) {
        self.key = key; self.settings = settings; self.archive = archive; self.usage = usage
    }

    func start(onText: @escaping (String) -> Void, onLevel: @escaping (Float) -> Void,
               onFailure: @escaping (Error) -> Void) async throws {
        try Task.checkCancellation()
        guard !cancelled else { throw CancellationError() }
        if isCartesia {
            try startCartesia(onText: onText, onFailure: onFailure)
        } else {
            let stream = OpenAIRealtimeStream(key: key, model: settings.transcriptionModel,
                                              locale: settings.locale, usage: usage)
            openAIStream = stream
            stream.start(onText: onText, onFailure: onFailure)
        }
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000, channels: 1, interleaved: true)!
        let archive = archive
        let cartesiaSender = sender
        let stream = openAIStream
        try await capture.start(format: format, onBuffer: { buffer in
            guard let samples = buffer.int16ChannelData?[0] else { return }
            let data = Data(bytes: samples, count: Int(buffer.frameLength) * 2)
            archive?.append(data)
            if let cartesiaSender {
                cartesiaSender.append(data)
            } else if let stream {
                stream.append(data)
            }
        }, onLevel: onLevel, onFailure: onFailure)
    }

    func finish(onStatus: @MainActor (String) -> Void) async throws -> String {
        capture.stop()
        if let openAIStream {
            defer { cancel() }
            return try await openAIStream.finish()
        }
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(30))
            if !Task.isCancelled {
                fail(SpeakWayError.message("Cartesia timed out while finishing your recording."))
                socket?.cancel(with: .goingAway, reason: nil)
            }
        }
        defer { watchdog.cancel(); cancel() }
        try await sender?.finish()
        guard byteCount >= 4_800 else {
            cancel()
            throw SpeakWayError.message("The recording was too short. Speak for at least a moment, then press Fn again.")
        }
        try await socket?.send(.string("finalize"))
        try await completed.wait(timeout: .seconds(25),
                                 message: "Cartesia live timed out. Check your connection and model access in Settings.")
        try? await socket?.send(.string("close"))
        return cartesiaTranscript.text
    }

    private func startCartesia(onText: @escaping (String) -> Void, onFailure: @escaping (Error) -> Void) throws {
        if settings.cartesiaModel != "ink-whisper",
           !["en", "fr", "hi", "ja", "es"].contains(String(settings.locale.prefix(2))) {
            throw SpeakWayError.message("Ink 2 supports English, French, Hindi, Japanese and Spanish. Choose Ink Whisper for this speech language, or use another provider.")
        }
        var url = URLComponents(string: "wss://api.cartesia.ai/stt/websocket")!
        url.queryItems = [URLQueryItem(name: "model", value: settings.cartesiaModel),
                          URLQueryItem(name: "encoding", value: "pcm_s16le"),
                          URLQueryItem(name: "sample_rate", value: "24000"),
                          URLQueryItem(name: "cartesia_version", value: "2026-08-14")]
        if settings.cartesiaModel == "ink-whisper" {
            url.queryItems?.append(URLQueryItem(name: "language", value: String(settings.locale.prefix(2))))
        }
        var request = URLRequest(url: url.url!)
        request.setValue(key, forHTTPHeaderField: "X-API-Key")

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        let network = URLSession(configuration: configuration); networkSession = network
        let socket = network.webSocketTask(with: request); self.socket = socket
        socket.maximumMessageSize = 2 * 1024 * 1024
        socket.resume()
        receiveTask = Task {
            do {
                while !Task.isCancelled {
                    let message = try await socket.receive()
                    let data: Data
                    switch message {
                    case .string(let value): data = Data(value.utf8)
                    case .data(let value): data = value
                    @unknown default: continue
                    }
                    guard let event = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                    try cartesiaTranscript.consume(event)
                    if cartesiaTranscript.completed { completed.resolve(.success(())) }
                    onText(cartesiaTranscript.text)
                    if cartesiaTranscript.completed { return }
                }
            } catch {
                if !cancelled && !Task.isCancelled { fail(error); onFailure(error) }
            }
        }
        sender = BufferedAudioSender(prepare: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                socket.sendPing { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                }
            }
        }, send: { [self] data in
            try await socket.send(.data(data))
            byteCount += data.count
        }, onFailure: { [weak self] error in
            guard let self, !cancelled else { return }
            fail(error); onFailure(error)
        })
    }

    private func fail(_ error: Error) {
        completed.resolve(.failure(error))
    }

    func cancel() {
        cancelled = true
        fail(CancellationError())
        capture.stop()
        openAIStream?.cancel(); openAIStream = nil
        sender?.cancel(); receiveTask?.cancel()
        socket?.cancel(with: .normalClosure, reason: nil); networkSession?.invalidateAndCancel()
    }
}
