import AudioToolbox
import Foundation

/// The recording and reference have the same mono, 24 kHz PCM16 format.
struct LosslessUploadAudio {
    let data: Data
    let mediaType: String
    let fileExtension: String

    init(pcm: Data) throws {
        if let compressed = Self.appleLossless(pcm), compressed.count < pcm.count + 44 {
            (data, mediaType, fileExtension) = (compressed, "audio/mp4", "m4a")
        } else {
            (data, mediaType, fileExtension) = (try PCM24KMonoWAV.data(from: pcm), "audio/wav", "wav")
        }
    }

    /// Give Core Audio a seekable in-memory M4A file. Voice samples never need a temporary file.
    private static func appleLossless(_ pcm: Data) -> Data? {
        let storage = NSMutableData()
        defer { withExtendedLifetime(storage) {} }
        var format = AudioStreamBasicDescription()
        format.mSampleRate = Double(VoiceProfile.sampleRate)
        format.mChannelsPerFrame = 1
        format.mFormatID = kAudioFormatAppleLossless
        format.mFormatFlags = kAppleLosslessFormatFlag_16BitSourceData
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
        let written = write(pcm, to: file)
        let closed = AudioFileClose(file)
        guard written, closed == noErr, storage.length > 0 else { return nil }
        return storage as Data
    }

    private static func write(_ pcm: Data, to file: AudioFileID) -> Bool {
        var encoder: ExtAudioFileRef?
        guard ExtAudioFileWrapAudioFileID(file, true, &encoder) == noErr, let encoder else { return false }
        var source = AudioStreamBasicDescription(mSampleRate: Double(VoiceProfile.sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, mBytesPerPacket: 2,
            mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        let setup = ExtAudioFileSetProperty(encoder, kExtAudioFileProperty_ClientDataFormat,
                                            UInt32(MemoryLayout.size(ofValue: source)), &source)
        let written = setup == noErr && pcm.withUnsafeBytes { bytes in
            var buffers = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1,
                mDataByteSize: UInt32(bytes.count), mData: UnsafeMutableRawPointer(mutating: bytes.baseAddress)))
            return ExtAudioFileWrite(encoder, UInt32(bytes.count / 2), &buffers) == noErr
        }
        let finalized = ExtAudioFileDispose(encoder)
        return written && finalized == noErr
    }
}
