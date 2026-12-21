# Architecture

SpeakWay is one Swift package. `SpeakWayCore` holds the rules that can run without AppKit. The `SpeakWay` executable is the menu bar app: microphone, network, Accessibility, Keychain, and windows.

`Package.swift` requires macOS 26 and Swift tools 6.2. The executable target depends on `SpeakWayCore`. `SpeakWayCoreTests` links only that core target. The tests build values and fakes. They do not open a window or contact a cloud provider. Transport tests open a loopback HTTP server.

## One turn

1. `FnKeyMonitor` installs a session event tap. `FnShortcut` chooses Dictate, Ask, or Translate on key release, and treats the next Fn press as finish. `RightOptionShortcut` treats a plain tap of the right Option key the same way for Dictate only, deciding on release so a hold with another key still types. Escape cancels. A left click on the menu bar icon calls `AppModel.toggle`, which starts a turn or finishes the one that is listening. The workspace Start/Send button uses that toggle. The capture bar's stop control calls `VoiceController.finish`.
2. `AppModel` gathers selected text for Ask and Translate, or an explicit Continue context, then calls `VoiceController.start`. Dictate does not upload the surrounding document. Translate starts only when there is a selection or Continue context.
3. In regular mode, `LiveSpeech` opens the OpenAI realtime transcription socket through `OpenAIRealtimeStream` and `AudioCapture` starts the microphone at the same time. `BufferedAudioSender` keeps up to 150 PCM chunks and sends them in order after the session is ready. A connection failure or an overflow fails the turn. With Only my voice enabled, `PersonalSpeech` requires a saved `VoiceProfile`, enables macOS voice processing, checks CoreAudio output routing (`SystemAudioPlayback`, treating active non-headphone outputs as potential mic bleed), and runs streaming `AcousticMonitor` during capture. When the local CoreML WeSpeaker ResNet293-LM model (`LocalVoiceMatcher`, SHA-256 verified and latency-checked on load) and per-language `EnrolledVoiceprints` are ready, `LocalSpeakerGate` verifies speech segments on the Apple Neural Engine during recording and streams ONLY verified user segments live over `OpenAIRealtimeStream` (with WebSocket ping keepalive) to `gpt-live-transcribe`; unverified raw microphone audio never leaves the Mac on this path. Always match starts in strict threshold mode; Adaptive starts at the quiet-room threshold and tightens to strict mode as soon as speaker playback or competing vocal interference appears. Pure `ProtectedSpeechRouting` decides the finish action: clean verified turns commit the live socket immediately, unmatched turns fail closed, and turns with ambiguous segments or a local verification timeout/overflow escalate full PCM to cloud `SpeakerTranscription.match` over a pooled `SpeechHTTPClient` with cached 16 kHz 48 kbps AAC-LC references and silence-trimmed 16 kHz AAC-LC uploads. While the local model is downloading or unavailable, Adaptive falls back to streaming `AcousticMonitor` (routing clean speech with no active speaker output to `gpt-transcribe`, where another person speaking clearly may pass). Missing matches, malformed labels, and provider failures never fall back to unrestricted transcription. Both paths stop listening after five minutes.
4. Finish commits the transcript. One-shot `SpeechEvent` signals wake readiness and completion waiters immediately, including failures, cancellation, and bounded timeouts. `TextProcessor` posts one streaming Responses API request built by `ProviderWire.responseBody`, using a shared ephemeral `TextHTTPClient` session to retain connection pooling across turns. Per-turn cancellation cancels only that request. `TextFallback` wraps the OpenAI call: if OpenAI has not accepted the request within 5 s, or fails with `SpeakWayError.providerUnavailable` (HTTP 429/5xx, transport failure, broken or failed stream), and a DeepSeek key is saved, the same request runs once against DeepSeek V4.1 Flash (`deepseek-flash`, chat completions, thinking disabled, no web search) and the result carries a `note`. The switch is reported through `ProcessingUpdate.fallback`, which clears OpenAI's partial preview and sets `VoiceController.fallbackProvider` so the capture bar reads “Switching to DeepSeek V4.1 Flash…”. Configuration errors (`SpeakWayError.message`, such as HTTP 401/404) and cancellation never retry. `VoiceController` bounds the model call (45 s for dictation and translation, 120 s for Ask); a slow or silent provider fails the turn, which cancels the request and shows the captured speech instead of an endless spinner. Ask may attach the `web_search` tool when that setting is on. The request body sets `store` to false. Dictation, Ask, and Translate each use the instructions in `TextRequest`. Ask also appends `AnswerStyle`.
5. `ResultPresentation` selects the full result or compact delivery indicator from Settings. Successful direct delivery keeps the indicator; blocked delivery expands for copying. Expansion and dismissal take precedence over a pending delivery callback. Dictate inserts through `TextAccess` only when automatic insertion is on and the original app, field, text, and selection still match. Live typing, when enabled, revises only the span `LiveDictation` inserted at an empty caret. cmux receives one line from `TerminalDictation.insertionText`, which flattens newlines and tabs and rejects other control characters.
6. `RecordingArchive` writes a 24 kHz mono WAV and `transcript.json` on a utility queue after the result is shown. Quit waits for that queue. Cancel drops the turn.

`VoiceController` keeps a generation id for the active turn. A late transcript, model response, or second Send cannot deliver an older turn.

Only my voice disables the controller's live-typing path regardless of the saved preference. The batch session publishes no provisional transcript; text processing sees the final output of the selected route. Native voice processing reduces noise and device playback before both enrollment and protected recording, with minimum other-audio ducking. Speaker attribution remains a model prediction; overlapping words can be lost, and matching can be wrong.

## App target

| File | Role |
| --- | --- |
| `AppMain.swift` | Menu bar process, status item, quit, and the debug commands below |
| `AppModel.swift` | Settings, keys, context, delivery, and history for the current turn |
| `FnKeyMonitor.swift` | Global Fn and right-Option event tap |
| `AudioCapture.swift` | Microphone tap, conversion to 24 kHz 16-bit mono PCM, level meter |
| `LiveSpeech.swift` | OpenAI realtime transcription (via `OpenAIRealtimeStream`), and the unused Cartesia socket path |
| `OpenAIRealtimeStream.swift` | Shared manually committed OpenAI Realtime transcription WebSocket transport |
| `PersonalSpeech.swift` | On-device speaker-gated live streaming and warm cloud fallback |
| `VoiceEnrollment.swift` | Eight-second microphone sample, with cancellation and no network transfer |
| `VoiceProfileView.swift` | Settings controls for enrollment, replacement, deletion, and voice filtering |
| `LocalSpeech.swift` | On-device `SpeechAnalyzer` path, used by the file command below |
| `TextProcessor.swift` | OpenAI Responses call with the DeepSeek fallback, plus unused Apple, Ollama, and Thinking Machines branches |
| `TextAccess.swift` | Selected text, focus checks, Accessibility writes, keyboard paste |
| `Keychain.swift` | API key storage for service `com.speakway.mac` |
| `PopoverController.swift` | Non-activating panel, bottom-center anchor, Escape |
| `PopoverViews.swift` | Launcher, capture bar, results, Continue chooser |
| `RichResults.swift` | Formatted result text and source cards |
| `ResultEditingView.swift` | Save and Cancel for a completed dictation |
| `HistoryView.swift` | Saved recordings in the secondary window |
| `Views.swift` | Optional workspace and Settings |
| `UsageView.swift` | Local cost totals, periods, breakdowns, and recent receipts |
| `OverlayPreview.swift` | Debug-only synthetic UI states |

## Core target

| File | Role |
| --- | --- |
| `Models.swift` | Modes, settings migration, prompts, the JSON user payload, errors |
| `AnswerStyle.swift` | Writing rules applied only to Ask |
| `FnShortcut.swift` | Chord resolution with no AppKit types |
| `VoiceController.swift` | Phase machine: idle, preparing, listening, processing, ready, failed |
| `PendingContext.swift` | Continue, clipboard, and Clear choices for one recording |
| `BufferedAudioSender.swift` | Ordered audio queue while the socket connects |
| `ResponseStream.swift` | Bounded SSE decoding, Unicode framing, previews, and terminal response receipts |
| `TextHTTPClient.swift` | Reusable HTTP session, incremental response reading, and per-request cancellation |
| `SpeechEvent.swift` | One-shot readiness/completion with timeout and cancellation |
| `TextFallback.swift` | Retry policy and start budget for the DeepSeek V4.1 Flash fallback |
| `ProviderWire.swift` | Request and response encoding for OpenAI, Cartesia, and Inkling |
| `SpeakerTranscription.swift` | Multipart speaker-reference request and conservative speaker-segment filtering |
| `UploadAudio.swift` | Silence-trimmed 16 kHz AAC-LC upload encoding, ALAC/WAV fallback, and `VoiceReferenceCache` |
| `SpeechHTTPClient.swift` | Reusable ephemeral `URLSession` retaining TCP/TLS pooling for speech HTTP requests |
| `QuietRoomAnalysis.swift` | Streaming `AcousticMonitor` (online SoundAnalysis, noise-floor SNR, key-up trim) and verdicts |
| `SystemAudioPlayback.swift` | CoreAudio default-output speaker-playback detector (treats active non-headphone outputs as leaking) |
| `LocalVoiceMatcher.swift` | Zero-dependency CoreML WeSpeaker ResNet293-LM engine, Kaldi Fbank, SHA-256 verified model store, and per-language voiceprints |
| `LocalSpeakerGate.swift` | Streaming adaptive VAD and sliding-window speaker gate with zero-pause switch guard and ambiguous-onset retry |
| `ProtectedSpeechRouting.swift` | Pure fail-closed finish routing matrix for local-gated and batch-fallback turns |
| `VoiceProfile.swift` | PCM reference validation, WAV encoding, and owner-only sample storage |
| `VoiceSamples.swift` | Independent language samples and one selected or combined speaker reference |
| `LiveDictation.swift` | Ownership of the provisional typed span |
| `TerminalDictation.swift` | Single-line cmux text |
| `TerminalFocus.swift` | Bounded, unambiguous terminal resolution when cmux reports window focus |
| `RichTextDocument.swift` | Markdown display, HTML copy, and plain text |
| `ResultPresentation.swift` | Completion choice and delivery presentation state |
| `PopoverLayout.swift` | Fixed bottom-center frames inside the visible display |
| `RecordingHistory.swift` | History folder, WAV assembly, edit writes |
| `APIUsage.swift` | Usage receipts, pinned USD rates, and period summaries |
| `UsageStore.swift` | Independent usage ledger and per-recording speech metering |

The user payload is JSON with separate `spoken_text`, `previous_transcription`, `selected_text`, and `default_target_language` fields. Each field is capped at 24,000 characters.

## Stored data

Settings live in UserDefaults under `settings`. The After dictation picker maps onto the existing `autoInsert` value: true is Paste directly, false is Show full popover. No preference reset is required. Decoding keeps language, models, insertion, and history choices. It forces the speech and text providers to OpenAI, and applies `gpt-6-luna` plus conditional Ask search once through `textPolicyVersion`. Later model and search edits stay as saved.

The OpenAI key is a generic Keychain password, account `openai`, available when the device is unlocked. The app binary does not contain a key.

`languagePolicyVersion` migrates earlier English-only and Korean-only choices to Korean + English once; subsequent language choices persist. The provider payload uses `languages: ["ko", "en"]` with modern transcription models and automatic detection with older single-language models. Dictation cleanup preserves Hangul and code-switching.

Usage receipts live separately under `~/Library/Application Support/SpeakWay/Usage/<request-id>.json`, even when history is disabled. `SpeechUsageMeter` persists a pending receipt before the first audio send and finishes it with provider duration or sent PCM bytes / 48,000. `TextProcessor` persists a pending receipt before POST and records response usage before cancellation/output validation, so incomplete answers retain costs. Cancellation and missing receipts remain visible. Local UUIDs deduplicate updates; atomic writes use a serial utility queue, and normal Quit drains it. Receipts contain no user content or credentials. Stored costs retain the pricing date and do not change when rates are later updated. Corrupt files remain intact and cause an incomplete-totals warning.

History files are under `~/Library/Application Support/SpeakWay/History/<recording-id>/`. The folder is owner-only, and the WAV and `transcript.json` are owner read and write. An edit writes `editedText` and leaves the original correction, raw transcript, and audio in place.

Voice samples live separately in `~/Library/Application Support/SpeakWay/VoiceProfile/voice-profile.json`, with directory mode 0700 and file mode 0600. The versioned collection has independent English and Korean slots; a legacy single sample loads into an original slot without guessing its language or rewriting the file. Enrollment lasts eight seconds and never uploads audio. Replacing or deleting a slot persists the updated collection before publishing it in memory, preserving all other slots. A failed or cancelled replacement preserves the prior samples. Deleting the last sample disables filtering only after successful deletion. Missing or corrupt samples block protected turns.

`VoiceSamples` selects the matching language sample for `en-US` or `ko-KR`, falling back to the original sample and then the other language. Other locales, bilingual mode, and automatic detection combine up to four seconds of audible audio from each language when both exist, or use an available sample. The resulting validated reference remains within the provider's two-to-ten-second limit and represents the single speaker `me`. A turn routed to speaker matching sends this reference and the recording to OpenAI. Adaptive's clean-speech route sends only the recording. Cancelling before finish sends neither. History retains the captured microphone audio when enabled, including any background voices; its transcript contains the accepted segments on matched turns and the full transcription on clean-speech turns.

On-device speaker matching downloads a pinned WeSpeaker ResNet293-LM CoreML model (55 MB, once) into `~/Library/Application Support/SpeakWay/Models/` with owner-only permissions and runs on the Apple Neural Engine. Per-language voiceprints stay in memory and are recomputed when samples change, avoiding blended cross-language degradation. When on-device verification is not yet ready or a short/overlapped turn is inconclusive, SpeakWay falls back to OpenAI's `gpt-4o-transcribe-diarize` (scheduled to retire on February 26, 2027) using compressed 16 kHz AAC-LC uploads and a cached reference over a pooled `SpeechHTTPClient`. Model unavailability must remain an error rather than falling back to unrestricted transcription.

## Provider code outside Settings

`SpeechProvider` and `TextProvider` still list on-device speech, Cartesia, Apple Intelligence, Ollama, and Thinking Machines. `LiveSpeech`, `LocalSpeech`, `TextProcessor`, and `ProviderWire` still contain those branches. The Settings form labels both providers as OpenAI and shows the OpenAI key field plus an optional DeepSeek fallback key. A stored choice from an earlier build decodes back to OpenAI.

These process arguments stay in `AppMain` for local checks:

- `--diagnostics` prints local speech availability, installed locales, Apple Intelligence availability, Accessibility trust, and Input Monitoring.
- `--transcribe-file <path>` runs `LocalSpeech` on a file.
- `--local-process <text>` runs the Apple Intelligence text branch. `--ask`, `--translate`, and `--selection` change that request.
- In debug builds, `--benchmark-capture` times microphone startup and exits; `--benchmark-voice-matching` benchmarks `VoiceReferenceCache`, 16 kHz AAC upload preparation, streaming `AcousticMonitor`, and CoreML WeSpeaker ANE gating. `--preview-overlay <state>` (including `streaming` and `streaming failure`) shows a synthetic popover and does not load keys or open the event tap.

## Tests

`swift test` runs `Tests/SpeakWayCoreTests`. The files match the core behaviors: shortcuts, the voice controller, context, provider payloads, the audio queue, history, presentation, and live typing. See the Tests section in the README for what that suite does not cover.
