import Foundation
import os
import SpeakWayCore

/// Manages one manually committed OpenAI Realtime transcription WebSocket turn.
/// Shared by `LiveSpeech` and `PersonalSpeech` so streaming, buffering, metering,
/// and cancellation obey one transport implementation.
@MainActor final class OpenAIRealtimeStream {
    private let key: String
    private let model: String
    private let locale: String
    private let usage: SpeechUsageMeter?
    private var socket: URLSessionWebSocketTask?
    private var networkSession: URLSession?
    private var receiveTask: Task<Void, Never>?
    private var keepaliveTask: Task<Void, Never>?
    private var sender: BufferedAudioSender?
    private nonisolated let activeSender = OSAllocatedUnfairLock<BufferedAudioSender?>(initialState: nil)
    private var transcript = RealtimeTranscript()
    private let ready = SpeechEvent()
    private let completed = SpeechEvent()
    private var cancelled = false
    private var failed = false
    private(set) var sentBytes = 0

    init(key: String, model: String, locale: String, usage: SpeechUsageMeter? = nil) {
        self.key = key
        self.model = model
        self.locale = locale
        self.usage = usage
    }

    func start(onText: @escaping (String) -> Void = { _ in },
               onFailure: @escaping (Error) -> Void = { _ in }) {
        guard !cancelled, socket == nil else { return }
        var request = URLRequest(url: URL(string: "wss://api.openai.com/v1/realtime?intent=transcription")!)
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
                guard let self, !self.cancelled, !self.failed, let activeSocket = self.socket else { return }
                activeSocket.sendPing { _ in }
            }
        }

        receiveTask = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    let message = try await socket.receive()
                    guard let self, !self.cancelled else { return }
                    let data: Data
                    switch message {
                    case .string(let value): data = Data(value.utf8)
                    case .data(let value): data = value
                    @unknown default: continue
                    }
                    guard let event = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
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
                guard let self, !self.cancelled, !Task.isCancelled else { return }
                self.fail(error)
                onFailure(error)
            }
        }

        let buffered = BufferedAudioSender(prepare: { [weak self] in
            guard let self else { throw CancellationError() }
            try await self.send(ProviderWire.transcriptionConfiguration(model: self.model, locale: self.locale))
            try await self.ready.wait(timeout: .seconds(15),
                                      message: "OpenAI live timed out. Check your connection and model access in Settings.")
        }, send: { [weak self] data in
            guard let self else { throw CancellationError() }
            self.usage?.willSendAudio()
            try await self.send(["type": "input_audio_buffer.append", "audio": data.base64EncodedString()])
            self.sentBytes += data.count
            self.usage?.didSendAudio(bytes: data.count)
        }, onFailure: { [weak self] error in
            guard let self, !self.cancelled else { return }
            self.fail(error)
            onFailure(error)
        })
        sender = buffered
        activeSender.withLock { $0 = buffered }
    }

    var hasFailed: Bool { failed }

    nonisolated func append(_ data: Data) {
        guard !data.isEmpty else { return }
        activeSender.withLock { $0 }?.append(data)
    }

    func finish() async throws -> String {
        guard !cancelled else { throw CancellationError() }
        let watchdog = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard let self, !Task.isCancelled else { return }
            self.fail(SpeakWayError.message("OpenAI timed out while finishing your recording."))
            self.socket?.cancel(with: .goingAway, reason: nil)
        }
        defer { watchdog.cancel(); cancel() }
        try await sender?.finish()
        guard sentBytes >= 4_800 else {
            throw SpeakWayError.message("The recording was too short. Speak for at least a moment, then press Fn again.")
        }
        try await send(["type": "input_audio_buffer.commit"])
        try await completed.wait(timeout: .seconds(25),
                                 message: "OpenAI live timed out. Check your connection and model access in Settings.")
        return transcript.text
    }

    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        activeSender.withLock { $0 = nil }
        fail(CancellationError())
        sender?.cancel()
        keepaliveTask?.cancel()
        keepaliveTask = nil
        receiveTask?.cancel()
        socket?.cancel(with: .normalClosure, reason: nil)
        networkSession?.invalidateAndCancel()
        usage?.finish(providerSeconds: transcript.audioSeconds, completed: transcript.completed)
    }

    private func send(_ event: [String: Any]) async throws {
        guard let socket, !cancelled else { throw CancellationError() }
        let data = try JSONSerialization.data(withJSONObject: event)
        try await socket.send(.string(String(decoding: data, as: UTF8.self)))
    }

    private func fail(_ error: Error) {
        failed = true
        activeSender.withLock { $0 = nil }
        ready.resolve(.failure(error))
        completed.resolve(.failure(error))
    }
}
