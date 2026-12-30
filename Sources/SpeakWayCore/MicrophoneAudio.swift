import AVFoundation

/// Configures conversion of the microphone channel into the speech input format.
public enum MicrophoneAudio {
    public static func converter(from input: AVAudioFormat, to output: AVAudioFormat) -> AVAudioConverter? {
        guard let converter = AVAudioConverter(from: input, to: output) else { return nil }
        // macOS voice processing adds auxiliary channels. Automatic mapping of
        // that layout can select -1 (silence); use the microphone channel, also
        // used by the level meter, rather than mixing in the auxiliary channels.
        converter.channelMap = Array(repeating: 0, count: Int(output.channelCount))
        return converter
    }

    /// The converter always holds back the newest audio, up to 0.2 seconds of it. The `last` buffer of a
    /// recording brings that audio out, so the final word is complete.
    public static func convert(_ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter, last: Bool) throws -> AVAudioPCMBuffer {
        let frames = Double(buffer.frameLength) * converter.outputFormat.sampleRate / converter.inputFormat.sampleRate
        guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: AVAudioFrameCount(frames) + (last ? 8_192 : 32)) else {
            throw SpeakWayError.message("Audio capture ran out of memory. Stop and try again.")
        }
        var supplied = buffer.frameLength == 0
        var failure: NSError?
        converter.convert(to: output, error: &failure) { _, state in
            if supplied { state.pointee = last ? .endOfStream : .noDataNow; return nil }
            supplied = true; state.pointee = .haveData; return buffer
        }
        if let failure { throw failure }
        return output
    }
}
