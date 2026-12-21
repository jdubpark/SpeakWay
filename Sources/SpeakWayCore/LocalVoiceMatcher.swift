import Accelerate
import AVFAudio
import CoreML
import CryptoKit
import Foundation

// Kaldi Fbank and the WeSpeaker ResNet293-LM CoreML interface adapted from
// saalse/wespeaker-coreml (MIT, Copyright (c) 2026 Alex Samson).

public protocol SpeakerEmbeddingEngine: Sendable {
    func embedding(for16kHz samples: [Float]) async throws -> [Float]
}

public struct WeSpeakerModelSource: Equatable, Sendable {
    public let repo: String
    public let revision: String
    public let endpoint: URL
    /// Optional SHA-256 hex digests keyed by relative file path inside the `.mlpackage`.
    /// When present, every downloaded file must match its pinned digest before compilation.
    public let sha256ByFile: [String: String]

    public init(repo: String, revision: String, endpoint: URL = URL(string: "https://huggingface.co")!,
                sha256ByFile: [String: String] = [:]) {
        self.repo = repo
        self.revision = revision
        self.endpoint = endpoint
        self.sha256ByFile = sha256ByFile
    }

    public static let pinnedDefault = WeSpeakerModelSource(
        repo: "saalse/wespeaker-resnet293-lm-coreml",
        revision: "093934abfaf2b6d4d661608c472a7e0423e8b3a8",
        sha256ByFile: [
            "Manifest.json": "d3469c837139b84802f21c9e186a64539a80c2bb8de27015be66ecee1963b62e",
            "Data/com.apple.CoreML/model.mlmodel": "5451dbeba743b071bd2f70f249f12b0d1ede28c35471dcaecc2fe05be5ae6fa0",
            "Data/com.apple.CoreML/weights/weight.bin": "23b5689221a7cfa9b6aaad195af7aeeb34c46d981be2d08453cf03afcba9bf5d"
        ]
    )
    public static let packageName = "WeSpeakerResNet293LM.mlpackage"
    public static let requiredFiles = [
        "Manifest.json",
        "Data/com.apple.CoreML/model.mlmodel",
        "Data/com.apple.CoreML/weights/weight.bin"
    ]
}

public enum VoiceMatcherModelStatus: Equatable, Sendable {
    case notDownloaded, downloading, compiling, ready, failed(String)
}

public enum AudioResampler: Sendable {
    public static func pcm24kInt16To16kFloat(_ pcm: Data) -> [Float] {
        let count = pcm.count / MemoryLayout<Int16>.size
        guard count > 0, let frames = AVAudioFrameCount(exactly: count),
              let source = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000,
                                         channels: 1, interleaved: true),
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                         channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source, to: target),
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: frames),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount((count * 2 + 2) / 3)),
              let inputSamples = input.int16ChannelData?[0],
              let outputSamples = output.floatChannelData?[0] else { return [] }

        input.frameLength = frames
        _ = pcm.copyBytes(to: UnsafeMutableBufferPointer(start: inputSamples, count: count))
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            if supplied {
                state.pointee = .endOfStream
                return nil
            }
            supplied = true
            state.pointee = .haveData
            return input
        }
        guard status != .error, output.frameLength > 0 else { return [] }
        let samples = UnsafeBufferPointer(start: outputSamples, count: Int(output.frameLength))
        return vDSP.clip(samples, to: -1...1)
    }
}

enum WeSpeakerFbank {
    static let frameLength = 400
    static let frameShift = 160
    static let numFFTBins = 256
    static let numBins = 80
    static let numFrames = 1 + (WeSpeakerEngine.windowSamples - frameLength) / frameShift

    private static let hamming = (0..<frameLength).map { index in
        Float(0.54 - 0.46 * cos(2 * .pi * Double(index) / Double(frameLength - 1)))
    }
    private static let dftCos = dftBasis(cos)
    private static let dftSin = dftBasis(sin)

    // The last 112 input samples of every 512-point transform are zero.
    private static func dftBasis(_ function: (Double) -> Double) -> [Float] {
        (0..<(frameLength * numFFTBins)).map { index in
            let sample = index / numFFTBins
            let bin = index % numFFTBins
            return Float(function(-Double.pi * Double(sample * bin) / Double(numFFTBins)))
        }
    }

    private static let melBanks: [Float] = {
        func mel(_ hz: Double) -> Double { 1127 * log(1 + hz / 700) }
        let low = mel(20)
        let step = (mel(8000) - low) / Double(numBins + 1)
        var weights = [Float](repeating: 0, count: numFFTBins * numBins)
        for bin in 0..<numFFTBins {
            let position = (mel(8000 * Double(bin) / Double(numFFTBins)) - low) / step
            for band in 0..<numBins {
                weights[bin * numBins + band] = Float(max(0, 1 - abs(position - Double(band + 1))))
            }
        }
        return weights
    }()

    /// Frame-major log energies. The model performs cepstral mean normalization.
    static func compute(_ window: [Float]) -> [Float] {
        precondition(window.count == WeSpeakerEngine.windowSamples)
        let scaled = vDSP.multiply(32_768, window)
        var frames = [Float](repeating: 0, count: numFrames * frameLength)
        var centered = [Float](repeating: 0, count: frameLength)
        var preEmphasis: Float = -0.97
        frames.withUnsafeMutableBufferPointer { buffer in
            for frame in 0..<numFrames {
                let offset = frame * frameShift
                let samples = scaled[offset..<(offset + frameLength)]
                vDSP.add(-vDSP.mean(samples), samples, result: &centered)
                let row = buffer.baseAddress! + frame * frameLength
                row[0] = 0.03 * centered[0]
                centered.withUnsafeBufferPointer { values in
                    let x = values.baseAddress!
                    vDSP_vsma(x, 1, &preEmphasis, x + 1, 1, row + 1, 1, vDSP_Length(frameLength - 1))
                }
                vDSP_vmul(row, 1, hamming, 1, row, 1, vDSP_Length(frameLength))
            }
        }

        let real = project(frames, onto: dftCos, columns: numFFTBins)
        let imaginary = project(frames, onto: dftSin, columns: numFFTBins)
        let power = vDSP.add(multiplication: (real, real), multiplication: (imaginary, imaginary))
        let energies = project(power, onto: melBanks, columns: numBins)
        return vForce.log(vDSP.threshold(energies, to: Float.ulpOfOne, with: .clampToThreshold))
    }

    private static func project(_ frames: [Float], onto basis: [Float], columns: Int) -> [Float] {
        var result = [Float](repeating: 0, count: numFrames * columns)
        vDSP_mmul(frames, 1, basis, 1, &result, 1,
                  vDSP_Length(numFrames), vDSP_Length(columns), vDSP_Length(frames.count / numFrames))
        return result
    }
}

public actor WeSpeakerEngine: SpeakerEmbeddingEngine {
    public static let sampleRate = 16_000
    public static let windowSamples = 48_000
    public static let dimension = 256

    private let model: MLModel
    private let temporaryModel: URL?

    public init(modelURL: URL, computeUnits: MLComputeUnits = .cpuAndNeuralEngine) throws {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = computeUnits
        let compiled = modelURL.pathExtension == "mlpackage" ? try MLModel.compileModel(at: modelURL) : nil
        do {
            model = try MLModel(contentsOf: compiled ?? modelURL, configuration: configuration)
            temporaryModel = compiled
        } catch {
            if let compiled { try? FileManager.default.removeItem(at: compiled) }
            throw error
        }
    }

    deinit {
        if let temporaryModel { try? FileManager.default.removeItem(at: temporaryModel) }
    }

    public func embedding(for16kHz samples: [Float]) async throws -> [Float] {
        guard !samples.isEmpty else {
            throw SpeakWayError.message("No audio samples were available for speaker verification.")
        }
        let length = Self.windowSamples
        if samples.count <= length {
            var window = samples
            window.reserveCapacity(length)
            while window.count < length {
                window.append(contentsOf: samples.prefix(length - window.count))
            }
            return try predict(window)
        }

        let lastStart = samples.count - length
        var start = 0
        var sum = [Float](repeating: 0, count: Self.dimension)
        while true {
            try Task.checkCancellation()
            let vector = try predict(Array(samples[start..<(start + length)]))
            sum = vDSP.add(sum, vector)
            if start == lastStart { break }
            start = min(start + length / 2, lastStart)
        }
        // Normalizing the sum gives the same unit vector as normalizing the mean.
        return try Self.normalized(sum)
    }

    private func predict(_ window: [Float]) throws -> [Float] {
        let features = MLShapedArray(scalars: WeSpeakerFbank.compute(window),
                                     shape: [1, WeSpeakerFbank.numFrames, WeSpeakerFbank.numBins])
        let input = try MLDictionaryFeatureProvider(dictionary: ["fbank": MLFeatureValue(shapedArray: features)])
        let prediction = try model.prediction(from: input)
        guard let output = prediction.featureValue(for: "embedding")?.multiArrayValue,
              output.count == Self.dimension else {
            throw SpeakWayError.message("The speaker model returned an unexpected embedding.")
        }
        return try Self.normalized((0..<Self.dimension).map { output[$0].floatValue })
    }

    fileprivate static func normalized(_ vector: [Float]) throws -> [Float] {
        let norm = vector.isEmpty ? 0 : sqrt(vDSP.sumOfSquares(vector))
        guard norm > 0, norm.isFinite else {
            throw SpeakWayError.message("The speaker embedding has no usable signal.")
        }
        return vDSP.divide(vector, norm)
    }

    public static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, let x = try? normalized(a), let y = try? normalized(b) else { return 0 }
        return min(1, max(-1, vDSP.dot(x, y)))
    }
}

public actor VoiceMatcherModelStore {
    private let source: WeSpeakerModelSource
    private let modelURL: URL
    private let maxWindowLatencyMilliseconds: Double
    private var engine: WeSpeakerEngine?
    private var status: VoiceMatcherModelStatus = .notDownloaded
    private var inFlight: Task<WeSpeakerEngine, Error>?
    private var observers: [@Sendable (VoiceMatcherModelStatus) -> Void] = []

    public init(baseDirectory: URL? = nil, source: WeSpeakerModelSource = .pinnedDefault,
                maxWindowLatencyMilliseconds: Double = 250) {
        self.source = source
        self.maxWindowLatencyMilliseconds = maxWindowLatencyMilliseconds
        let base = baseDirectory ?? URL.applicationSupportDirectory.appending(path: "SpeakWay/Models")
        func slug(_ value: String) -> String {
            if value.isEmpty || value == "." || value == ".." { return "_" + value }
            return value.replacingOccurrences(of: "/", with: "--")
        }
        modelURL = base.appending(component: slug(source.repo), directoryHint: .isDirectory)
            .appending(component: slug(source.revision), directoryHint: .isDirectory)
            .appending(component: "WeSpeakerResNet293LM.mlmodelc", directoryHint: .isDirectory)
    }

    public func cachedEngineIfReady() -> WeSpeakerEngine? { engine }
    public func isCachedOnDisk() -> Bool { FileManager.default.fileExists(atPath: modelURL.path) }
    public func currentStatus() -> VoiceMatcherModelStatus { status }

    public func prepare(onStatus: (@Sendable (VoiceMatcherModelStatus) -> Void)? = nil) async throws -> WeSpeakerEngine {
        if let engine {
            onStatus?(.ready)
            return engine
        }
        if let onStatus { observers.append(onStatus) }
        if let inFlight {
            if status == .downloading || status == .compiling { onStatus?(status) }
            return try await inFlight.value
        }

        let cached = isCachedOnDisk()
        if !cached { update(.downloading) }
        let task = Task {
            do {
                try Task.checkCancellation()
                if !cached { try await downloadAndCompile() }
                try Task.checkCancellation()
                let loaded: WeSpeakerEngine
                do {
                    loaded = try WeSpeakerEngine(modelURL: modelURL)
                    try await verifyRealTimeSpeed(of: loaded)
                } catch {
                    // Remove broken caches, but leave valid caches intact if this Mac is simply too slow.
                    if !(error is SpeakWayError) { try? FileManager.default.removeItem(at: modelURL) }
                    throw error
                }
                engine = loaded
                complete(.ready)
                return loaded
            } catch {
                // Deletion cancels this flight. A new one may already own the observers.
                if !Task.isCancelled { complete(.failed(error.localizedDescription)) }
                throw error
            }
        }
        inFlight = task
        return try await task.value
    }

    public func deleteCachedModel() throws {
        inFlight?.cancel()
        engine = nil
        complete(.notDownloaded)
        if isCachedOnDisk() { try FileManager.default.removeItem(at: modelURL) }
    }

    private func update(_ value: VoiceMatcherModelStatus) {
        status = value
        for observer in observers { observer(value) }
    }

    private func complete(_ value: VoiceMatcherModelStatus) {
        update(value)
        observers.removeAll()
        inFlight = nil
    }

    private func downloadAndCompile() async throws {
        let files = FileManager.default
        let directory = modelURL.deletingLastPathComponent()
        let staging = directory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        let package = staging.appending(component: WeSpeakerModelSource.packageName, directoryHint: .isDirectory)
        try files.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: staging) }
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)

        let remote = source.endpoint.appending(path: source.repo).appending(component: "resolve")
            .appending(component: source.revision).appending(component: WeSpeakerModelSource.packageName)
        for path in WeSpeakerModelSource.requiredFiles {
            let (temporary, response) = try await URLSession.shared.download(from: remote.appending(path: path))
            defer { try? files.removeItem(at: temporary) }
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw SpeakWayError.message("Could not download the speaker model file \(path).")
            }
            if let expectedDigest = source.sha256ByFile[path] {
                let actualDigest = try Self.sha256Hex(of: temporary)
                guard actualDigest == expectedDigest.lowercased() else {
                    throw SpeakWayError.message("The downloaded speaker model file \(path) failed integrity verification.")
                }
            }
            let target = package.appending(path: path)
            try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try files.moveItem(at: temporary, to: target)
        }

        update(.compiling)
        let compiled = try await MLModel.compileModel(at: package)
        defer { try? files.removeItem(at: compiled) }
        try Task.checkCancellation()
        // Publish from the same volume even when the cache is on an external disk.
        let stagedModel = staging.appending(component: modelURL.lastPathComponent)
        try files.moveItem(at: compiled, to: stagedModel)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stagedModel.path)
        try files.moveItem(at: stagedModel, to: modelURL)
    }

    private func verifyRealTimeSpeed(of loaded: WeSpeakerEngine) async throws {
        // Warm up the Neural Engine and measure one steady-state 3 s prediction so
        // SpeakWay falls back to cloud matching if this hardware cannot keep up live.
        let probe = (0..<WeSpeakerEngine.windowSamples).map { Float(sin(2 * .pi * 220 * Double($0) / 16_000) * 0.1) }
        _ = try await loaded.embedding(for16kHz: probe)
        let start = ContinuousClock.now
        _ = try await loaded.embedding(for16kHz: probe)
        let elapsed = start.duration(to: .now)
        let ms = Double(elapsed.components.seconds) * 1_000 + Double(elapsed.components.attoseconds) / 1e15
        guard ms <= maxWindowLatencyMilliseconds else {
            throw SpeakWayError.message("On-device voice matching took \(Int(ms.rounded())) ms per window on this Mac, which is too slow for live gating.")
        }
    }

    private static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

public struct EnrolledVoiceprints: Equatable, Sendable {
    public let sourceSamples: VoiceSamples
    public let embeddings: [VoiceSampleKind: [Float]]
    public var isEmpty: Bool { embeddings.isEmpty }

    public init(sourceSamples: VoiceSamples, embeddings: [VoiceSampleKind: [Float]]) {
        self.sourceSamples = sourceSamples
        self.embeddings = embeddings
    }

    public init(samples: VoiceSamples, engine: any SpeakerEmbeddingEngine) async throws {
        var vectors: [VoiceSampleKind: [Float]] = [:]
        for kind in VoiceSampleKind.allCases {
            guard let profile = samples[kind] else { continue }
            let audio = AudioResampler.pcm24kInt16To16kFloat(profile.pcm)
            let vector = try await engine.embedding(for16kHz: audio)
            vectors[kind] = try WeSpeakerEngine.normalized(vector)
        }
        self.init(sourceSamples: samples, embeddings: vectors)
    }

    public func similarity(to candidate: [Float]) -> Float {
        embeddings.values.map { WeSpeakerEngine.cosineSimilarity(candidate, $0) }.max() ?? -1
    }
}
