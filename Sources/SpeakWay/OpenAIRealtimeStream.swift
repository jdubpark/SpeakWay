import Foundation
import os
import SpeakWayCore

/// Manages one manually committed OpenAI Realtime transcription WebSocket turn.
/// Shared by `LiveSpeech` and `PersonalSpeech` so streaming, buffering, metering,
/// and cancellation obey one transport implementation. It holds no copy of the recording.
@MainActor final class OpenAIRealtimeStream {
    private let key: String
    private let settings: Settings
    private let usage: SpeechUsageMeter?
    private let url: URL
    private var socket: URLSessionWebSocketTask?
    private var networkSession: URLSession?
    private var receiveTask: Task<Void, Never>?
    private var keepaliveTask: Task<Void, Never>?
    private nonisolated let sender = OSAllocatedUnfairLock<BufferedAudioSender?>(initialState: nil)
    private var transcript = RealtimeTranscript()
    private let ready = SpeechEvent()
    private let completed = SpeechEvent()
    private var onKeyRejected: (Error) -> Void = { _ in }
    private var onStopped: () -> Void = {}
    /// Why the stream gives no transcript. Nil while it still can.
    private(set) var ending: Error?
    var started: Bool { socket != nil }

    nonisolated static let endpoint = URL(string: "wss://api.openai.com/v1/realtime?intent=transcription")!

    init(key: String, settings: Settings, usage: SpeechUsageMeter? = nil, url: URL = endpoint) {
        self.key = key
        self.settings = settings
        self.usage = usage
        self.url = url
    }

    /// A rejected key ends the turn, because nothing can be transcribed until it is replaced.
    /// `onStopped` reports any other end. The recording then goes on, and `finish` throws the reason.
    func start(onText: @escaping (String) -> Void = { _ in }, onKeyRejected: @escaping (Error) -> Void,
               onStopped: @escaping () -> Void) {
        guard ending == nil, socket == nil else { return }
        self.onKeyRejected = onKeyRejected; self.onStopped = onStopped
        var request = URLRequest(url: url)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 300
        configuration.timeoutIntervalForResource = 360
        let network = URLSession(configuration: configuration)
        networkSession = network
        let socket = network.webSocketTask(with: request)
        self.socket = socket
        socket.maximumMessageSize = 2 * 1024 * 1024
        socket.resume()

        // Keep an idle gated socket alive during silent pauses before the user speaks.
        keepaliveTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                guard let self, self.ending == nil, let activeSocket = self.socket else { return }
                activeSocket.sendPing { _ in }
            }
        }

        receiveTask = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    let message = try await socket.receive()
                    guard let self, self.ending == nil else { return }
                    let data: Data
                    switch message {
                    case .string(let value): data = Data(value.utf8)
                    case .data(let value): data = value
                    @unknown default: continue
                    }
                    guard let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                        throw SpeakWayError.message("OpenAI sent an answer that SpeakWay could not read. Choose Try again to send the recording again.")
                    }
                    if event["type"] as? String == "session.updated" {
                        self.ready.resolve(.success(()))
                    }
                    try self.transcript.consume(event)
                    if self.transcript.completed {
                        self.usage?.finish(providerSeconds: self.transcript.audioSeconds, completed: true)
                        self.completed.resolve(.success(()))
                    }
                    onText(self.transcript.text)
                    if self.transcript.completed { return }
                }
            } catch {
                self?.stop(error)
            }
        }

        let buffered = BufferedAudioSender(prepare: { [weak self] in
            guard let self else { throw CancellationError() }
            try await self.send(ProviderWire.transcriptionConfiguration(model: self.settings.transcriptionModel, locale: self.settings.locale,
                                                                         keywords: self.settings.keywords))
            try await self.ready.wait(timeout: .seconds(15),
                                      message: "OpenAI live timed out. Check your connection and model access in Settings.")
        }, send: { [weak self] data in
            guard let self else { throw CancellationError() }
            self.usage?.willSendAudio()
            try await self.send(["type": "input_audio_buffer.append", "audio": data.base64EncodedString()])
            self.usage?.didSendAudio(bytes: data.count)
        }, onFailure: { [weak self] error in self?.stop(error) })
        sender.withLock { $0 = buffered }
    }

    nonisolated func append(_ data: Data) {
        guard !data.isEmpty else { return }
        sender.withLock { $0 }?.append(data)
    }

    /// The transcript of everything appended, or an error that says why there is none.
    func finish() async throws -> String {
        let watchdog = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            if !Task.isCancelled { self?.stop(SpeakWayError.message("OpenAI timed out while finishing your recording.")) }
        }
        defer { watchdog.cancel(); cancel() }
        do {
            if let ending { throw ending }
            try await sender.withLock { $0 }?.finish()
            try await send(["type": "input_audio_buffer.commit"])
            try await completed.wait(timeout: .seconds(25),
                                     message: "OpenAI live timed out. Check your connection and model access in Settings.")
            return transcript.text
        } catch {
            try Task.checkCancellation()
            stop(error)
            throw ending ?? error
        }
    }

    func cancel() { end(CancellationError()) }

    private func stop(_ error: Error) {
        guard ending == nil else { return }
        var reason = error
        if !(error is SpeakWayError || error is SpeechUploader.RequestFailed) {
            // The system describes a broken connection in words that help nobody. The answer that opened it tells more.
            let status = (socket?.response as? HTTPURLResponse)?.statusCode ?? 0
            reason = SpeechUploader.RequestFailed(status: status >= 400 ? status : nil)
        }
        end(reason)
        if (reason as? SpeechUploader.RequestFailed)?.rejectedKey == true { onKeyRejected(reason) } else { onStopped() }
    }

    /// Ends the attempt for good, whatever the reason: the queued audio is dropped and the socket closes.
    private func end(_ error: Error) {
        guard ending == nil else { return }
        ending = error
        ready.resolve(.failure(error))
        completed.resolve(.failure(error))
        sender.withLock { $0 }?.cancel()
        sender.withLock { $0 = nil }
        keepaliveTask?.cancel()
        receiveTask?.cancel()
        socket?.cancel(with: .normalClosure, reason: nil)
        networkSession?.invalidateAndCancel()
        usage?.finish(providerSeconds: transcript.audioSeconds, completed: transcript.completed)
    }

    private func send(_ event: [String: Any]) async throws {
        guard let socket, ending == nil else { throw CancellationError() }
        let data = try JSONSerialization.data(withJSONObject: event)
        try await socket.send(.string(String(decoding: data, as: UTF8.self)))
    }
}
