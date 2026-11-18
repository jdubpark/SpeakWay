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
}
