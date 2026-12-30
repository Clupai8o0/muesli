# Replacing Wispr Flow

The main work is proving muesli reliable in Sam's daily apps; system-wide dictation and local two-sided meeting transcription already exist.
This is a source-based comparison, not a measured head-to-head trial.

Wispr's current [feature page](https://wisprflow.ai/features) advertises dictation across apps, cleanup, correction learning, snippets, app-aware styles, and editor file tagging; its [Notetaker guide](https://docs.wisprflow.ai/articles/3665250541-getting-started-with-notetaker-beta) also describes meeting transcripts and summaries stored in its cloud.
Those sources were checked on 8 December 2026; meeting recording is no longer a feature unique to muesli.

## Coverage and remaining gaps

| Need | muesli today | Remaining gap for Sam |
|---|---|---|
| Speak into any Mac app | Global hold/toggle shortcuts, hands-free mode, paste at cursor, history, failed-recording recovery | Test focus, clipboard, IME, terminal/editor fields, and repeated use; sending Cmd+V is not confirmation of insertion |
| Clean, accurate writing | Local recognition, optional filler/AI cleanup, app/screen context, manual prompt presets, optional live text | Compare latency, self-corrections, lists, punctuation, and meaning preservation against Sam's Flow baseline; parity is unmeasured |
| Names and technical terms | Dictionary phrases/replacements, JSON import/export, optional reviewable correction suggestions | Correction prompts are off by default and depend on accessible text; do not assume Flow's automatic learning behavior |
| App-specific voice/style | Reusable per-app capitalization/final-period rules and general cleanup context | Current formatting rules explicitly do not infer tone; rich per-app tone/style controls would need additional work |
| Spoken shortcuts for longer text | Dictionary replacements can substitute a phrase | No dedicated formatted-snippet manager found; rich expansion, preview, and undo need a defined contract |
| Local meetings/calls, both sides | Mic plus Mac output, echo cancellation, speaker labels, pause/resume, saved transcripts, export | Validate real call apps, Bluetooth handoffs, long sessions, and interrupted recording; this is not a missing capture implementation |
| Playback and named speakers | Optional retained audio/video, speaker management, retranscription when audio exists | Audio retention defaults to Never; speaker separation is best-effort, and transcript-linked video seeking is not implemented |
| Notes and questions | Summaries/templates, local or hosted providers, cited Ask Meetings, CLI access | Configure the desired local provider; selecting local recognition does not make hosted summaries local |
| Offline/privacy | Local speech families, local records, optional local AI; audio stays off iCloud | Confirm all helper assets are installed and disable/avoid hosted processing; no whole-app network audit was performed |
| Other devices and editor integrations | This repository targets the Mac; it includes iCloud text sync integration | No Windows/Android dictation clients or Flow-like editor file tagging found here; an iPhone companion is outside this checkout |

Implementation anchors: [model/config defaults](../../native/MuesliNative/Sources/MuesliNativeApp/Models.swift), [formatting rules](../../native/MuesliNative/Sources/MuesliNativeApp/DictationAppFormatting.swift), [correction observation](../../native/MuesliNative/Sources/MuesliNativeApp/DictationCorrectionMonitor.swift), [paste pipeline](../dictation-paste-pipeline.md), and [meeting video limits](../meeting-screen-recording.md).
“Not found” records the scope of this investigation, not proof that no external companion or integration exists.

## Prioritized roadmap

Sizes are rough focused engineering time for one developer: **S = 1–2 days, M = 3–5 days, L = 1–2 weeks, XL = multiple weeks**; model retraining and broad platform support can exceed these estimates.
The first two items can begin independently; use their failures to decide what code actually needs changing.

| Priority | Work | Size | Completion evidence |
|---|---|---|---|
| 1 — P0 | Establish daily dictation reliability and fix observed failures | M | Release-mode trial in Sam's actual apps covers repeated hold/toggle, focus changes, clipboard preservation, undo, cancel, and failed-audio recovery without lost text |
| 2 — P0 | Prove two-sided call capture, retention, and recovery | L | Saved/exported transcripts contain both sides across Sam's call apps, a long call, headphones/speakers, route changes, and interruption/relaunch; retained audio is playable when requested |
| 3 — P1 | Measure and close recognition/cleanup quality gaps | M–L | A consented or synthetic sample set covers Sam's accent, names, technical prompts, self-corrections, and lists; compare correction effort and median/tail latency with Flow, then tune existing models/prompts only where needed |
| 4 — P1 | Add a dedicated snippet workflow if replacements are insufficient | M | Spoken cues expand predictable multi-line text with preview, conflict handling, literal insertion, and working undo |
| 5 — P2 | Extend per-app style controls if Sam needs them | M | Explicit app-specific style choices preserve meaning and work consistently for final paste and buffered live dictation |
| 6 — P2 | Add transcript-linked playback navigation | M–L | Selecting a transcript passage seeks retained media, including multi-clip meetings and missing-media handling |
| Later | Native editor file tagging or additional operating systems | L / XL | Pursue only after the Mac replacement checks pass; these are outside the initial use case |

Do not start with a new ASR service, recorder, dictionary, summary system, or meeting bot: those would duplicate existing capabilities.
Keep experimental Gemma transcription, Computer Use, and Cotypist outside the initial daily-use acceptance gate.
Run relevant existing native regression suites for any later code fix and register new tests in the CI shards, following [AGENTS.md](../../AGENTS.md).
