import AudioToolbox
import Foundation
import os

/// Encodes a recording or voice reference from mono, 24 kHz PCM16.
public struct UploadAudio: Sendable {
    public let data: Data
    public let mediaType: String
    public let fileExtension: String
    public let effectivePCMBytes: Int

    public init(pcm: Data, trimSilence: Bool = false) throws {
        guard !pcm.isEmpty, pcm.count.isMultiple(of: 2), pcm.count <= VoiceProfile.sampleRate * 2 * 310 else {
            throw SpeakWayError.message("Recording must be non-empty 24 kHz mono audio and no longer than 310 seconds.")
        }
        let trimmed = trimSilence ? Self.trimmingSilence(from: pcm) : pcm
        effectivePCMBytes = trimmed.count
        let compressed = Self.m4a(trimmed, codec: kAudioFormatMPEG4AAC)
            ?? Self.m4a(trimmed, codec: kAudioFormatAppleLossless)
        if let compressed, compressed.count < trimmed.count + 44 {
            (data, mediaType, fileExtension) = (compressed, "audio/mp4", "m4a")
        } else {
            (data, mediaType, fileExtension) = (try PCM24KMonoWAV.data(from: trimmed), "audio/wav", "wav")
        }
    }

    private static func trimmingSilence(from pcm: Data) -> Data {
        let frames = pcm.count / 2
        let window = 480 // 20 ms
        let padding = 4_800 // 200 ms
        let levels = pcm.withUnsafeBytes { bytes in
            stride(from: 0, to: frames, by: window).map { start in
                let end = min(start + window, frames)
                var energy = 0.0
                for frame in start..<end {
                    let sample = Double(bytes.loadUnaligned(fromByteOffset: frame * 2, as: Int16.self))
                    energy += sample * sample
                }
                return sqrt(energy / Double(end - start))
            }
        }
        let threshold = max(120, (levels.max() ?? 0) * 0.04)
        guard let first = levels.firstIndex(where: { $0 > threshold }),
              let last = levels.lastIndex(where: { $0 > threshold }) else { return pcm }
        let lower = max(0, first * window - padding) * 2
        let upper = min(frames, (last + 1) * window + padding) * 2
        guard upper - lower >= 9_600 else { return pcm }
        return pcm[(pcm.startIndex + lower)..<(pcm.startIndex + upper)]
    }

    /// Give Core Audio a seekable in-memory M4A file. Voice samples never need a temporary file.
    private static func m4a(_ pcm: Data, codec: AudioFormatID) -> Data? {
        let storage = NSMutableData()
        defer { withExtendedLifetime(storage) {} }
        var format = AudioStreamBasicDescription()
        format.mSampleRate = codec == kAudioFormatMPEG4AAC ? 16_000 : Double(VoiceProfile.sampleRate)
        format.mChannelsPerFrame = 1
        format.mFormatID = codec
        if codec == kAudioFormatAppleLossless { format.mFormatFlags = kAppleLosslessFormatFlag_16BitSourceData }
        var size = UInt32(MemoryLayout.size(ofValue: format))
        guard AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, nil, &size, &format) == noErr else { return nil }

        var file: AudioFileID?
        let status = AudioFileInitializeWithCallbacks(Unmanaged.passUnretained(storage).toOpaque(), { context, position, count, buffer, actual in
            let storage = Unmanaged<NSMutableData>.fromOpaque(context).takeUnretainedValue()
            let bytes = min(Int(count), max(0, storage.length - Int(position)))
            if bytes > 0 { storage.getBytes(buffer, range: NSRange(location: Int(position), length: bytes)) }
            actual.pointee = UInt32(bytes)
            return noErr
        }, { context, position, count, buffer, actual in
            let storage = Unmanaged<NSMutableData>.fromOpaque(context).takeUnretainedValue()
            let end = Int(position) + Int(count)
            if end > storage.length { storage.length = end }
            storage.mutableBytes.advanced(by: Int(position)).copyMemory(from: buffer, byteCount: Int(count))
            actual.pointee = count
            return noErr
        }, { context in
            Int64(Unmanaged<NSMutableData>.fromOpaque(context).takeUnretainedValue().length)
        }, { context, size in
            Unmanaged<NSMutableData>.fromOpaque(context).takeUnretainedValue().length = Int(size)
            return noErr
        }, kAudioFileM4AType, &format, [], &file)
        guard status == noErr, let file else { return nil }
        let written = write(pcm, to: file, codec: codec)
        let closed = AudioFileClose(file)
        guard written, closed == noErr, storage.length > 0 else { return nil }
        return storage as Data
    }

    private static func write(_ pcm: Data, to file: AudioFileID, codec: AudioFormatID) -> Bool {
        var encoder: ExtAudioFileRef?
        guard ExtAudioFileWrapAudioFileID(file, true, &encoder) == noErr, let encoder else { return false }
        var source = AudioStreamBasicDescription(mSampleRate: Double(VoiceProfile.sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, mBytesPerPacket: 2,
            mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        let setup = ExtAudioFileSetProperty(encoder, kExtAudioFileProperty_ClientDataFormat,
                                            UInt32(MemoryLayout.size(ofValue: source)), &source)
        let configured = setup == noErr && (codec != kAudioFormatMPEG4AAC || setAACBitRate(encoder))
        let written = configured && pcm.withUnsafeBytes { bytes in
            var buffers = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1,
                mDataByteSize: UInt32(bytes.count), mData: UnsafeMutableRawPointer(mutating: bytes.baseAddress)))
            return ExtAudioFileWrite(encoder, UInt32(bytes.count / 2), &buffers) == noErr
        }
        let finalized = ExtAudioFileDispose(encoder)
        return written && finalized == noErr
    }

    private static func setAACBitRate(_ encoder: ExtAudioFileRef) -> Bool {
        var converter: AudioConverterRef?
        var size = UInt32(MemoryLayout.size(ofValue: converter))
        guard ExtAudioFileGetProperty(encoder, kExtAudioFileProperty_AudioConverter, &size, &converter) == noErr,
              let converter else { return false }
        var bitRate: UInt32 = 48_000
        guard AudioConverterSetProperty(converter, kAudioConverterEncodeBitRate,
                                        UInt32(MemoryLayout.size(ofValue: bitRate)), &bitRate) == noErr else { return false }
        // Resynchronize the file format after changing the converter's bit rate.
        var config: Unmanaged<CFArray>?
        return ExtAudioFileSetProperty(encoder, kExtAudioFileProperty_ConverterConfig,
                                       UInt32(MemoryLayout.size(ofValue: config)), &config) == noErr
    }
}

public struct CachedVoiceReference: Equatable, Sendable {
    public let profile: VoiceProfile
    public let dataURL: String
    public let pcmBytes: Int

    public init(profile: VoiceProfile) throws {
        let audio = try UploadAudio(pcm: profile.pcm, trimSilence: false)
        self.profile = profile
        dataURL = "data:\(audio.mediaType);base64,\(audio.data.base64EncodedString())"
        pcmBytes = profile.pcm.count
    }
}

public final class VoiceReferenceCache: Sendable {
    private struct Entry: Sendable {
        let samples: VoiceSamples
        let locale: String
        let reference: CachedVoiceReference?
    }

    private let entry = OSAllocatedUnfairLock<Entry?>(initialState: nil)

    public init() {}

    public func reference(for samples: VoiceSamples, locale: String) throws -> CachedVoiceReference? {
        try entry.withLock { cached in
            if let cached, cached.locale == locale, cached.samples == samples { return cached.reference }
            let reference = try samples.reference(for: locale).map(CachedVoiceReference.init(profile:))
            cached = Entry(samples: samples, locale: locale, reference: reference)
            return reference
        }
    }

    public func invalidate() {
        entry.withLock { $0 = nil }
    }
}
