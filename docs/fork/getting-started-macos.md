# Getting started on macOS

Use a named dev lane so experiments have their own app, database, and permission identity alongside Sam's daily app.
Commands below were checked against repository scripts; installation, compilation, permissions, and recording were **not executed** in this documentation pass.

## Prerequisites

| Requirement | Repository evidence |
|---|---|
| Apple Silicon Mac | Main supported app workflows; Intel is not a verified fork target |
| macOS 26 build host, Xcode 26.6 / Swift 6.3 | [CONTRIBUTING](../../CONTRIBUTING.md#requirements) and [CI](../../.github/workflows/ci.yml); the app's deployment target is still macOS 14.2 |
| Full Xcode selected, with its first-run setup completed | `dev-test.sh` defaults to `xcodebuild`; Command Line Tools alone are insufficient for this path |
| Git, Python 3, XcodeGen, CMake | Build scripts use Git/Python; XcodeGen generates the app target; CMake builds LocalVQE |
| Download access and free space | Swift packages, speech models, and build artifacts take multiple GB; the exact total was not measured |
| Write access to `/Applications` | The dev script installs and opens the selected app there |

From the repository root, inspect the toolchain before building:

```bash
uname -m
sw_vers
xcode-select -p
xcodebuild -version
xcrun swift --version
command -v git python3 xcodegen cmake
```

If using Homebrew, missing build helpers can be installed with `brew install xcodegen cmake`.
Select the intended full Xcode in Xcode Settings → Locations; the checked-in `swift-tools-version: 5.9` is not sufficient evidence that Swift 5.9 can build today's MLX dependencies.

## Build and launch lane B

Check that no other session owns lane B; substitute A or C throughout if needed.
The normal script stops/replaces the selected dev app, so finish any recording in that lane first.

Build the echo-cancellation runtime once per worktree, unless a complete validated runtime already exists:

```bash
LOCALVQE_REPO="$(mktemp -d)" ./scripts/build_localvqe.sh
MUESLI_SKIP_SIGN=1 MUESLI_REQUIRE_LOCALVQE=1 ./scripts/dev-test.sh --lane B --local-only
```

The first command uses a unique disposable source checkout to avoid races in the script's shared `/tmp/LocalVQE` default, and builds the gitignored libraries in `native/MuesliNative/LocalVQE/lib/`.
Do not run two LocalVQE builds into the same worktree's output directory.
The second builds Debug, packages the CLI and resources, installs `/Applications/MuesliDevB.app`, and opens it.
`MUESLI_SKIP_SIGN=1` skips upstream's Developer ID signing and normally **ad-hoc signs** the bundle; `MUESLI_REQUIRE_LOCALVQE=1` still makes an incomplete audio runtime fail on this contributor path.
Do not bypass missing libraries for normal testing.

Verify the installed runtime, not just the source folder:

```bash
bash -c 'source scripts/localvqe_runtime.sh; muesli_localvqe_runtime_is_complete /Applications/MuesliDevB.app/Contents/MacOS'
open /Applications/MuesliDevB.app
```

Ad-hoc signing changes the app's code identity on rebuild, so expect to reapprove privacy permissions after each build.
For stable local grants, the script supports an existing code-signing certificate via `MUESLI_SIGN_IDENTITY` even with `MUESLI_SKIP_SIGN=1`; certificate creation and grant persistence were not tested here.
Developer ID signing requires Sam's own available identity; `--local-only` omits iCloud/APNs entitlements, not signing by itself.
For cloud testing, follow the existing [signing/profile instructions](../../CONTRIBUTING.md#local-development-build) with a profile matching the selected lane; it is not needed for this local dictation/meeting setup.
The normal Xcode path includes Shortcuts metadata; `MUESLI_USE_XCODE_BUILD=0` is an emergency SwiftPM fallback that omits it.

## Keep daily use separate

| Identity | Installed app | Data directory under `~/Library/Application Support/` |
|---|---|---|
| Daily muesli, `com.muesli.app` | `/Applications/Muesli.app` | `Muesli/` |
| Dev B, `com.muesli.dev.b` | `/Applications/MuesliDevB.app` | `MuesliDevB/` |

The dev script preserves its existing config/database by default; `--reset` reruns onboarding for that lane and is not a clean-data reset.
Do not seed from production, reset daily-app permissions, or delete data to get started.
Model caches can be shared: deleting a model from the dev app can affect daily use.
Give concurrently running dictation apps distinct shortcuts, or quit the other one during testing, including Wispr Flow.

Debug scripts default to worktree-specific build caches under `~/Library/Caches/muesli-spm/`; use distinct scratch paths for concurrent direct builds and never attach the retired external cache volume.
For example, a later native test run can use:

```bash
swift test --package-path native/MuesliNative --scratch-path "$HOME/Library/Caches/muesli-spm/worktrees/sam-fork/test"
```

`dev-test.sh` builds/launches the app; despite its name, it does not replace `swift test`.
Use `--release` on the dev command when evaluating latency; Debug timings are not a release benchmark.
For concurrent Release builds, set a task-specific `MUESLI_SWIFTPM_SCRATCH_PATH` because their default SwiftPM `release` channel is shared.

## Permissions and initial settings

Complete onboarding in **MuesliDevB**, choosing dictation and meetings; permissions belong to each app/signing identity separately.
Use its permission prompts and System Settings → Privacy & Security, then relaunch if requested; do not reset the TCC database as routine setup.

| Permission | Needed for |
|---|---|
| Microphone | Sam's voice in dictation and the meeting's local side |
| Accessibility | Pasting at the cursor, app context, and optional correction observation |
| Input Monitoring | Global shortcut detection |
| System Audio Recording | Other participants through the default Core Audio tap; onboarding triggers a tap permission check/request |
| Screen Recording / Screen & System Audio Recording | Alternate ScreenCaptureKit audio backend, plus optional screen video/context; full screen access is not required for default tap-only audio |
| Calendar | Optional reminders/detection; not required to start a manual recording |

Pane names and restart behavior vary with macOS and signing; verify the lane shown in each prompt.
Do not treat a Screen Recording checkbox as proof that the separate tap permission was granted.
The current backend selection is in [MeetingSession.swift](../../native/MuesliNative/Sources/MuesliNativeApp/MeetingSession.swift), rather than the older ScreenCaptureKit-only description in `CLAUDE.md`.

In Models, download **Parakeet Unified** for an initial English dictation trial or **Parakeet v3** for supported multilingual speech, and explicitly select a downloaded meeting transcription model.
For a local-only trial, keep dictation on **Local**, leave hosted cleanup/summaries unconfigured or select a local provider, and leave iCloud off.
Enable meeting audio retention **before** recording if playback/retranscription is wanted; the fresh default is Never.
Optional live captions are under Settings → Meetings → Transcription and may need additional model assets.

## First acceptance checks — all pending

| Check | Pass condition |
|---|---|
| Dictation into a native note, browser field, and Sam's editor/terminal | Hold the configured shortcut (fresh default Right Option), speak, release; text reaches the intended field and existing clipboard content survives |
| Dictionary and cleanup | Test Sam's names/terms; compare raw recognition with optional local cleanup and check that corrections do not change meaning |
| Two-sided call, with participant permission | Record a short test call with Sam and a remote speaker; both sides appear after Stop, the meeting reopens, and Markdown export contains both |
| Retention and devices | With retention enabled, replay audio; repeat with headphones, speaker output, and Bluetooth/device changes, checking missing or duplicated speech |
| Offline | After all assets download, disable connectivity and repeat dictation and a local meeting transcript; verify any selected local AI separately |

The tap can also capture unrelated Mac playback; use a quiet test environment.
This guide does not establish compatibility with every conferencing app or with phone-only calls.

## Verification limits from this pass

- This Mac reports arm64, macOS 27.2.1, Xcode 27.2, and Swift 6.4.2; that newer toolchain was inspected but not built, and the CI-pinned Xcode 26.6 path was not verified locally.
- Python 3 and XcodeGen were found on PATH; CMake was not found, and installing it or downloading dependencies/models was not attempted.
- LocalVQE compilation, local signing/launch, `/Applications` installation, permission persistence, Shortcuts discovery, offline operation, and real dictation/call capture remain unverified.
