import SwiftUI
import SpeakWayCore

struct VoiceProfileView: View {
    @ObservedObject var model: AppModel

    private let englishPassage = "Hello. It's a sunny day, so I'll take a short walk. Before I leave, I'll open the window and write down a few things I need from the market. Afterward, I'll make some coffee, check yesterday's notes, and finish one small task before lunch. I can take my time, call a friend on the way home, and enjoy the rest of the afternoon."

    private let koreanPassage = "안녕하세요. 오늘은 날씨가 맑아서 잠깐 산책하려고 해요. 나가기 전에 창문을 열어 방 안의 공기를 바꾸고, 장을 볼 목록도 적어 둘게요. 돌아오면 커피 한 잔 마시고 어제 남겨 둔 메모를 읽어 보려고 합니다. 점심 전에는 작은 일 하나를 끝내고, 오후에는 친구에게 전화를 걸어 천천히 이야기를 나눌 거예요. 서두르지 않고 차분히 보내면 기분 좋은 하루가 될 것 같아요."

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Speak alone in a quiet room and use your usual microphone. Pause videos and other speech while recording.")
                .font(.caption).foregroundStyle(.secondary)

            Text("Each sample records for 8 seconds. Read naturally until recording stops; you do not need to finish the passage.")
                .font(.caption).foregroundStyle(.secondary)

            sampleSection(kind: .english, title: "English", passage: englishPassage)
            Divider()
            sampleSection(kind: .korean, title: "Korean", passage: koreanPassage, heading: "Korean · 한국어")

            if let existing = model.voiceSamples[.original] {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Existing sample").font(.headline)
                    Text("This sample is kept as a fallback. Its language is not identified.")
                        .font(.caption).foregroundStyle(.secondary)
                    Label(sampleDetails(existing), systemImage: "checkmark.circle.fill")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Delete existing sample", role: .destructive) {
                        model.deleteVoiceSample(kind: .original)
                    }
                    .disabled(mutationsDisabled)
                }
            }

            if model.voiceSamplesUnreadable {
                Label("Saved samples could not be read. Record a new language sample or delete the unusable samples.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Delete unusable samples", role: .destructive) {
                    model.deleteUnusableVoiceSamples()
                }
                .disabled(mutationsDisabled)
            }

            if !model.voiceSampleError.isEmpty && !model.microphoneUnavailableInPreview {
                Label(model.voiceSampleError, systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }

            if model.microphoneUnavailableInPreview {
                Label("Voice samples are not loaded in preview. Microphone setup is disabled.", systemImage: "mic.slash")
                    .font(.caption).foregroundStyle(.secondary)
            }

            if !model.voiceSamples.isEmpty || model.settings.onlyMyVoice {
                onDeviceMatcherStatus
            }

            Text("English prefers the English sample; Korean prefers the Korean sample. Korean + English and Auto match against every saved language sample on this Mac and combine both when cloud fallback runs.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            Text("When the on-device voice matcher is ready, SpeakWay verifies your voice on Apple Silicon and streams only your verified speech to OpenAI. If the matcher is still downloading, or cannot decide on some of your speech, the whole recording and your sample go to OpenAI for matching.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            if model.settings.saveHistory {
                Text("Local history saves the original microphone audio, which may still contain other voices.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }

            Link("OpenAI plans to retire this speech model on February 26, 2027",
                 destination: URL(string: "https://developers.openai.com/api/docs/guides/speech-to-text")!)
                .font(.caption)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var mutationsDisabled: Bool {
        model.voice.busy || model.voiceEnrollmentBusy || model.microphoneUnavailableInPreview
    }

    @ViewBuilder
    private func sampleSection(kind: VoiceSampleKind, title: String, passage: String, heading: String? = nil) -> some View {
        let sample = model.voiceSamples[kind]
        let recordingThisSample = model.voiceEnrollmentBusy && model.voiceEnrollmentKind == kind

        VStack(alignment: .leading, spacing: 7) {
            Text(heading ?? title).font(.headline)
            Text(passage)
                .font(.body).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            if let sample {
                Label(sampleDetails(sample), systemImage: "checkmark.circle.fill")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Label("No \(title.lowercased()) sample saved.", systemImage: "waveform")
                    .font(.caption).foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                if recordingThisSample {
                    if model.voiceEnrollmentListening {
                        Text("Recording your 8-second \(title) sample…")
                            .font(.caption).foregroundStyle(.secondary)
                        LevelMeter(level: model.voiceEnrollmentLevel, barCount: 9)
                            .frame(width: 60, height: 22)
                    } else {
                        ProgressView().controlSize(.small)
                        Text("Waiting for microphone access…")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Button("Cancel") { model.cancelVoiceEnrollment() }
                } else {
                    Button(sample == nil ? "Record \(title) sample" : "Replace \(title) sample",
                           systemImage: "mic.fill") {
                        model.recordVoiceSample(kind: kind)
                    }
                    .disabled(mutationsDisabled)

                    Button("Delete \(title) sample", role: .destructive) {
                        model.deleteVoiceSample(kind: kind)
                    }
                    .disabled(mutationsDisabled || sample == nil)
                }
            }
        }
    }

    @ViewBuilder
    private var onDeviceMatcherStatus: some View {
        switch model.voiceMatcherStatus {
        case .ready:
            Label("On-device voice matcher ready (Apple Neural Engine).", systemImage: "checkmark.shield.fill")
                .font(.caption).foregroundStyle(.secondary)
        case .downloading:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Downloading on-device voice matcher (55 MB, one time)…")
                    .font(.caption).foregroundStyle(.secondary)
            }
        case .compiling:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Optimizing on-device voice matcher for this Mac…")
                    .font(.caption).foregroundStyle(.secondary)
            }
        case .failed(let message):
            HStack(spacing: 8) {
                Label("On-device voice matcher unavailable: \(message)", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("Retry") { model.prepareLocalVoiceMatcher() }
                    .controlSize(.small)
            }
        case .notDownloaded:
            Label("On-device voice matcher will download when Only my voice is enabled.", systemImage: "arrow.down.circle")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func sampleDetails(_ sample: VoiceProfile) -> String {
        "Saved · \(String(format: "%.1f", sample.duration)) sec · \(sample.createdAt.formatted(date: .abbreviated, time: .shortened))"
    }
}
