import Foundation

/// Pure routing decision for protected (`Only my voice`) turns.
/// Keeps all fail-closed invariants in `SpeakWayCore` where the full matrix is tested.
public enum ProtectedSpeechAction: Equatable, Sendable {
    /// Commit the already-streamed live WebSocket that received only verified speech.
    case finishGatedLiveStream
    /// Upload only the locally verified PCM to `gpt-transcribe` when the live WebSocket failed.
    case transcribeVerifiedPCMOverHTTP
    /// Upload the full recording and voice reference to `gpt-4o-transcribe-diarize`.
    case cloudSpeakerMatch(reason: String)
    /// Upload the recording to `gpt-transcribe` without a reference (batch Adaptive fallback only).
    case cloudCleanSpeech
    /// Fail closed with no unmatched transcription.
    case rejectUnmatched
}

public enum ProtectedSpeechRouting: Sendable {
    public static let minimumVerifiedBytes = 4_800 // 100 ms at 24 kHz mono PCM16

    public static func decideForLocalGate(outcome: LocalSpeakerGate.GateOutcome,
                                          streamHealthy: Bool,
                                          verifiedPCMBytes: Int) -> ProtectedSpeechAction {
        switch outcome {
        case .verified(let verifiedBytes, _, _, let hasAmbiguousSpeech, _):
            // Never silently drop a borderline segment that may be the user's own words.
            if hasAmbiguousSpeech {
                return .cloudSpeakerMatch(reason: "ambiguous segment in turn")
            }
            let availableBytes = min(verifiedBytes, verifiedPCMBytes)
            guard availableBytes >= minimumVerifiedBytes else {
                return .rejectUnmatched
            }
            return streamHealthy ? .finishGatedLiveStream : .transcribeVerifiedPCMOverHTTP

        case .ambiguousNeedsCloudMatch(let reason, _):
            return .cloudSpeakerMatch(reason: reason)

        case .noMatchedSpeech:
            return .rejectUnmatched
        }
    }

    public static func decideForBatchFallback(adaptive: Bool,
                                              playbackMayLeak: Bool,
                                              acoustic: AcousticVerdict) -> ProtectedSpeechAction {
        if adaptive && !playbackMayLeak && acoustic == .clean {
            return .cloudCleanSpeech
        }
        let reason = playbackMayLeak ? "active speaker output" : "acoustic check requires speaker matching"
        return .cloudSpeakerMatch(reason: reason)
    }
}
