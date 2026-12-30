import AVFoundation
import Speech
import SpeakWayCore

/// Transcribes a file on this Mac. Useful for evaluating the system's speech model against saved, consented audio.
@MainActor final class LocalSpeech {
    private let locale: String

    init(locale: String) { self.locale = locale }

    func transcribeFile(_ url: URL) async throws -> String {
        guard SpeechTranscriber.isAvailable,
              let supported = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: locale)) else {
            throw SpeakWayError.message("Local speech does not support this language on this Mac.")
        }
        let transcriber = SpeechTranscriber(locale: supported, preset: .transcription)
        if let install = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await install.downloadAndInstall()
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        async let text = transcriber.results.reduce(into: "") { $0 += String($1.text.characters) }
        if let last = try await analyzer.analyzeSequence(from: AVAudioFile(forReading: url)) {
            try await analyzer.finalizeAndFinish(through: last)
        } else { await analyzer.cancelAndFinishNow() }
        return try await text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
