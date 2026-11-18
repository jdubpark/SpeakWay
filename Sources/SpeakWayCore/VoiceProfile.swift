import Foundation
import CoreFoundation

/// A validated mono 24 kHz signed 16-bit little-endian voice sample.
public struct VoiceProfile: Equatable, Sendable {
    public static let sampleRate = 24_000
    public static let enrollmentTargetSeconds = 8
    public static let minimumSeconds = 2
    public static let maximumSeconds = 10

    public let createdAt: Date
    public let pcm: Data
    public var duration: Double { Double(pcm.count) / Double(Self.sampleRate * 2) }
    public var wavData: Data { PCM24KMonoWAV.make(from: pcm) }

    public init(pcm: Data, createdAt: Date = .now) throws {
        guard !pcm.isEmpty else {
            throw SpeakWayError.message("Record a voice sample before turning on Only my voice.")
        }
        guard pcm.count.isMultiple(of: 2) else {
            throw SpeakWayError.message("The voice sample is incomplete. Record it again.")
        }
        let seconds = Double(pcm.count) / Double(Self.sampleRate * 2)
        guard seconds >= Double(Self.minimumSeconds) else {
            throw SpeakWayError.message("Record at least 2 seconds of your voice.")
        }
        guard seconds <= Double(Self.maximumSeconds) else {
            throw SpeakWayError.message("Keep the voice sample to 10 seconds or less.")
        }

        var sum = 0.0
        var sumSquares = 0.0
        var clipped = 0
        let count = pcm.count / 2
        for offset in stride(from: 0, to: pcm.count, by: 2) {
            let lowIndex = pcm.index(pcm.startIndex, offsetBy: offset)
            let highIndex = pcm.index(after: lowIndex)
            let bits = UInt16(pcm[lowIndex]) | (UInt16(pcm[highIndex]) << 8)
            let sample = Int32(Int16(bitPattern: bits))
            let value = Double(sample)
            sum += value
            sumSquares += value * value
            if abs(sample) >= 32_760 { clipped += 1 }
        }
        let mean = sum / Double(count)
        let centeredRMS = sqrt(max(0, sumSquares / Double(count) - mean * mean))
        guard centeredRMS >= 64 else {
            throw SpeakWayError.message("The sample is too quiet or has no usable voice variation. Record it again while speaking clearly.")
        }
        guard Double(clipped) / Double(count) <= 0.005 else {
            throw SpeakWayError.message("The sample is badly distorted. Lower your microphone level and record it again.")
        }
        self.pcm = pcm
        self.createdAt = createdAt
    }
}

/// Writes the one PCM format used for enrollment references and recordings.
public enum PCM24KMonoWAV {
    public static func data(from pcm: Data) throws -> Data {
        guard !pcm.isEmpty, pcm.count.isMultiple(of: 2), pcm.count <= 24_000 * 2 * 310 else {
            throw SpeakWayError.message("Audio must be non-empty 24 kHz mono PCM and no longer than 310 seconds.")
        }
        return make(from: pcm)
    }

    fileprivate static func make(from pcm: Data) -> Data {
        var data = Data(); data.reserveCapacity(44 + pcm.count)
        func text(_ value: String) { data.append(contentsOf: value.utf8) }
        func number<T: FixedWidthInteger>(_ value: T) {
            var littleEndian = value.littleEndian
            Swift.withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
        }
        text("RIFF"); number(UInt32(36 + pcm.count)); text("WAVEfmt ")
        number(UInt32(16)); number(UInt16(1)); number(UInt16(1))
        number(UInt32(24_000)); number(UInt32(48_000)); number(UInt16(2)); number(UInt16(16))
        text("data"); number(UInt32(pcm.count)); data.append(pcm)
        return data
    }
}

/// Stores the owner-only voice sample library below Application Support by default.
public struct VoiceProfileStore: Sendable {
    private struct StoredProfile: Codable {
        let createdAt: Date
        let pcm: Data
    }

    private struct VersionedRecord: Codable {
        let version: Int
        let samples: [String: StoredProfile]
    }

    private static let currentVersion = 1

    private let directory: URL
    private var profileURL: URL { directory.appendingPathComponent("voice-profile.json") }

    public init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SpeakWay/VoiceProfile", isDirectory: true)
    }

    public func save(_ samples: VoiceSamples) throws {
        guard !samples.isEmpty else {
            try delete()
            return
        }
        try prepareDirectory()
        let storedProfiles = Dictionary(uniqueKeysWithValues: VoiceSampleKind.allCases.compactMap { kind in
            samples[kind].map { (kind.rawValue, StoredProfile(createdAt: $0.createdAt, pcm: $0.pcm)) }
        })
        let data = try JSONEncoder().encode(VersionedRecord(version: Self.currentVersion, samples: storedProfiles))
        try data.write(to: profileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: profileURL.path)
    }

    public func load() throws -> VoiceSamples {
        guard FileManager.default.fileExists(atPath: profileURL.path) else { return VoiceSamples() }
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: profileURL.path)
            let data = try Data(contentsOf: profileURL)
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw SpeakWayError.message("invalid saved voice sample")
            }

            if Set(root.keys) == Set(["createdAt", "pcm"]) {
                let record = try JSONDecoder().decode(StoredProfile.self, from: data)
                let original = try VoiceProfile(pcm: record.pcm, createdAt: record.createdAt)
                var samples = VoiceSamples()
                samples[.original] = original
                return samples
            }

            guard Set(root.keys) == Set(["version", "samples"]),
                  let version = root["version"] as? NSNumber,
                  CFGetTypeID(version) != CFBooleanGetTypeID(),
                  version.doubleValue == Double(Self.currentVersion),
                  let rawSamples = root["samples"] as? [String: Any] else {
                throw SpeakWayError.message("invalid or unsupported saved voice samples")
            }

            var samples = VoiceSamples()
            for (slot, value) in rawSamples {
                guard let kind = VoiceSampleKind(rawValue: slot),
                      let object = value as? [String: Any],
                      Set(object.keys) == Set(["createdAt", "pcm"]) else {
                    throw SpeakWayError.message("invalid saved voice sample slot")
                }
                let profileData = try JSONSerialization.data(withJSONObject: object)
                let record = try JSONDecoder().decode(StoredProfile.self, from: profileData)
                samples[kind] = try VoiceProfile(pcm: record.pcm, createdAt: record.createdAt)
            }
            return samples
        } catch {
            throw SpeakWayError.message("The saved voice sample is unreadable. Record a new sample in Settings.")
        }
    }

    public func delete() throws {
        guard FileManager.default.fileExists(atPath: profileURL.path) else { return }
        try FileManager.default.removeItem(at: profileURL)
    }

    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }
}
