# Sam's muesli fork

muesli already implements local dictation and two-sided meeting transcription; this fork aims to make those workflows dependable enough for Sam to replace Wispr Flow.

Reviewed on 8 December 2026 against `96592525112df668a8858f57da198cbff96ca49c`.
“Implemented” below means supported by source, not manually tested in this documentation pass.

## Start here

| Guide | Use it for |
|---|---|
| [Getting started on macOS](getting-started-macos.md) | Build an isolated dev app, grant permissions, and check both workflows |
| [Wispr Flow gap and roadmap](wispr-flow-gap.md) | Separate existing features, missing conveniences, and unmeasured reliability |
| [Fork workflow](fork-workflow.md) | Keep Sam's changes separate and bring in `upstream` updates |

Keep the existing [README](../../README.md), [agent instructions](../../AGENTS.md), [CLAUDE.md](../../CLAUDE.md), and [contribution guide](../../CONTRIBUTING.md) as the shared project references; these pages add fork-specific orientation.

## What is built today

A native Apple Silicon macOS menu-bar app uses Swift, AppKit, and SwiftUI, with no Electron or Python inference service.
SwiftPM owns the packages; the dev/release scripts generate an Xcode application target so Shortcuts metadata is extracted, then assemble the app bundle and bundled CLI.
Python is used by development scripts, not required as a speech runtime.

| Component | Responsibility and starting point |
|---|---|
| App shell and UI | [MuesliNativeAppShell](../../native/MuesliNative/Sources/MuesliNativeAppShell), [MuesliController.swift](../../native/MuesliNative/Sources/MuesliNativeApp/MuesliController.swift), and `AppState` coordinate shortcuts, recording, settings, and presentation |
| Speech runtime | [TranscriptionRuntime.swift](../../native/MuesliNative/Sources/MuesliNativeApp/TranscriptionRuntime.swift) routes recognition, model preparation, voice activity detection, and speaker separation |
| Dictation input/output | `HotkeyMonitor`, `BufferedMicrophoneCapture`, and [PasteController.swift](../../native/MuesliNative/Sources/MuesliNativeApp/PasteController.swift) capture speech and insert the result |
| Meeting pipeline | [MeetingSession.swift](../../native/MuesliNative/Sources/MuesliNativeApp/MeetingSession.swift), `StreamingMicRecorder`, `CoreAudioSystemRecorder`, and `MeetingNeuralAec` own capture, echo cancellation, chunks, and finalization |
| Local records | [MuesliCore](../../native/MuesliNative/Sources/MuesliCore), especially `DictationStore`, owns SQLite records; see the [database guide](../../database-schema.md) before persistence work |
| AI and export | `MeetingSummaryClient`, `TranscriptCleanupClient`, `MeetingExporter`, and [Ask Meetings](../meeting-chat-architecture.md) handle optional cleanup, notes, questions, and Markdown/PDF export |
| Other packages | [AIElementsSwift](../../native/AIElementsSwift) supplies chat UI; [MuesliCLI](../../native/MuesliNative/Sources/MuesliCLI) exposes local records and transcription to agents |

[Package.swift](../../native/MuesliNative/Package.swift) declares dependencies and [Package.resolved](../../native/MuesliNative/Package.resolved) records resolved versions/revisions; packaging starts at [build_native_app.sh](../../scripts/build_native_app.sh) and [project.yml](../../native/MuesliXcode/project.yml).

## Dictation: shortcut to cursor

1. A global shortcut starts microphone capture; hold/release, double-tap hands-free, and combination-key toggle modes exist.
2. The selected local recognizer transcribes the audio, optionally with live text; dictionary replacements and optional AI cleanup process the result.
3. Per-app formatting can adjust capitalization and the final period; a clipboard transaction dispatches paste and attempts to restore the previous clipboard.
4. History saves the text; failed recognition can preserve audio and partial text for retry, while successful-audio retention is a separate opt-in.

The fresh-config shortcut is **Right Option** and the local English model is **Parakeet Unified**.
Cleanup and buffered live dictation are off by default; existing configurations may differ.
Paste dispatch cannot prove the receiving app inserted the text, so test Sam's actual editors and browser fields; see [paste ownership](../dictation-paste-pipeline.md).

## Meetings: microphone plus Mac output

1. Start manually, through a shortcut, or through optional calendar/app detection; a bot does not join the call.
2. The microphone and system output feed separate local streams; the default `useCoreAudioTap = true` selects a **Core Audio process tap**, with ScreenCaptureKit available as the alternate backend.
3. Audio is normalized to 16 kHz mono, microphone echo cancellation uses the system feed, and chunks are transcribed during recording and finalized at stop.
4. The transcript distinguishes the local microphone (normally “You”) and remote speakers, with best-effort system-audio speaker separation; splitting several people on the room microphone is optional and off by default.
5. SQLite retains transcripts and notes; Markdown/PDF export and optional local audio/video playback are available.

The system tap captures Mac-wide output excluding muesli itself, rather than just one selected call app; unrelated playback can enter the transcript.
This covers calls whose remote sound plays on the Mac, not a standalone phone call that never reaches it.
Dictation can run during a meeting, but deliberately excludes that interval from the meeting's microphone track while system capture continues.

**Transcript storage and audio storage are different:** fresh configs use `meetingRecordingSavePolicy = .never`, so enable retention before recording if playback or later retranscription matters.
Live captions are off by default and have their own model choices.
Optional screen video is described in the existing [meeting recording guide](../meeting-screen-recording.md).

## Which recognition runs locally?

All selectable local speech families below infer on the Mac after their model/language assets are installed; the catalog and OS gates live in [Models.swift](../../native/MuesliNative/Sources/MuesliNativeApp/Models.swift).

| Speech family | Runtime / intended use |
|---|---|
| Parakeet Unified, v2/v3/Redux; Phonon-2.5 | Core ML / FluidAudio integrations; English or multilingual recognition depending on model |
| Whisper Tiny/Small, Medium English, Large Turbo | WhisperKit with Core ML; the implementation is historically named `WhisperCppBackend.swift` |
| Nemotron 3.5 | Local Core ML streaming recognition for dictation and meetings, macOS 15+ |
| Cohere Transcribe, SenseVoice Small, Qwen3 ASR, MedASR | Local Core ML adapters; Cohere here is a downloaded model, not a Cohere API request; Cohere and Qwen3 require macOS 15+ |
| Bodhan Core/Flex, FP16/INT8 | Core ML encoder and native MLX decoder; Indic languages/English, macOS 15+ |
| Apple Speech | On-device `SpeechAnalyzer`, OS-managed assets, macOS 26+ and compatible hardware |
| Gemma 4 E2B/E4B | Experimental native Swift/MLX audio encoder and MLX generation, macOS 15+; legacy `LiteRT` names remain in code but LiteRT is no longer packaged |
| Live-caption helpers | Local Apple Speech, Nemotron, Parakeet Realtime EOU, or buffered previews from a compatible selected model; the EOU English preview can use a separate final meeting model |

Meeting model pickers support Parakeet, Whisper, Bodhan, Phonon-2.5, Apple Speech, and Nemotron; the full dictation catalog is broader.

Optional **OpenAI** or **OpenRouter** dictation sends audio to a hosted provider; these are explicit alternatives to local recognition.
Cleanup, meeting summaries, and chat have separate provider settings: local Gemma, Ollama, or LM Studio can keep processing on the Mac, whereas hosted providers receive task content.
The fresh meeting-summary default is ChatGPT, so selecting local speech alone does not establish an entirely local AI workflow.
Model/helper downloads need connectivity initially; validate offline operation after installation.

App configuration and `muesli.db` live under the app identity's Application Support folder; models may be shared across identities.
Optional iCloud sync transfers text and metadata, not audio; dev builds use a separate telemetry channel, so “local speech” also does not mean “no network activity.”
