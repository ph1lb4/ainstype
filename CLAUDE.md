# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What is ainstype

A macOS menubar app for speech-to-text. Hold a hotkey, speak, release — your words are transcribed fully locally using WhisperKit (CoreML on Apple Silicon) and pasted into the focused app. No cloud, no network calls beyond the one-time model download.

## Commands

```bash
swift build                    # debug build
swift run                      # run debug build
swift test                     # unit tests (Tests/AinstypeAppTests)
swift build -c release --product ainstype-eval   # offline transcription eval, see Eval/README.md
swift build -c release         # release build
./build_app.sh                 # build .app bundle + sign + DMG + notarize
```

## Architecture

The pipeline flows: **hotkey → record → transcribe → dictionary replacements → clipboard/paste**.

### Targets

- `AinstypeCore` (library): everything between captured audio and the text to type, shared by the app and the eval tool. `Transcriber` (batch: gate, decode, filters, returns a `TranscriptOutcome`), `LiveSession` + `LiveTextAssembler` (live mode), `TranscriptionTuning` (`.baseline` = frozen 0.8 behaviour for comparison, `.veto` = what ships: the 0.8 decode, output only dropped when Silero heard no speech and the text looks invented; `.improved` = older energy gate + trim + fallback cap, behind config), `SpeechDetector` (bundled Silero VAD v6 CoreML model, MIT, `Sources/AinstypeCore/Resources/silero-vad.mlmodelc`; `build_app.sh` copies it to Contents/Resources), `VoiceActivity` (frame energy gate, trailing-silence trim), `HallucinationFilter` (subtitle credits, sound annotations, weak polite closers), `PromptBuilder` (dictionary terms as Whisper prompt), plus `AudioRecorder`, `AudioGate`, `DictionaryManager`, `Logger`.
- `AinstypeApp` (executable, product name used by `build_app.sh`): UI, hotkey, clipboard, model loading.
- `AinstypeEval` (`ainstype-eval`): runs eval clips through the core in batch and simulated live mode (`Eval/gate.py` checks a variant against baseline per dataset), `record` for the user's own clips, `verify-baseline`. Data and per-clip results are gitignored (`Eval/data`, `Eval/results/raw`). `Eval/build_dataset.py` builds the public set (FLEURS, VoxPopuli, ESC-50, `say`, noise), `Eval/voicememos.py` plus `Eval/apple_transcribe.swift` build a private real-voice set from the user's Voice Memos (never commit anything from it but aggregates).

### Source files (`Sources/AinstypeApp/`, some now in `Sources/AinstypeCore/`)

- `App.swift` — `@main` entry point, `NSApplicationDelegate`, sleep/wake handling.
- `StatusMenuController.swift` — `NSStatusItem` menu bar UI, state machine (setup/downloading/loading/idle/recording/processing), first-run setup dialog, Start at Login toggle, Copy Latest. Surfaces all failures through `RecoveryBubble`.
- `HotkeyMonitor.swift` — `NSEvent.addGlobalMonitorForEvents(.flagsChanged)` for modifier key hotkeys. Requires Input Monitoring permission.
- `AudioRecorder.swift` — input-only CoreAudio HAL unit capture (`InputCapture`; opens only the selected input device, never the output device), outputs 16kHz mono Float32 array. Pins the capture device (`InputDeviceSelection`; defaults to system default, user can pick "builtin") via CoreAudio so recording needn't force Bluetooth headphones into the low-quality call profile; `AudioDevices` enumerates input devices for the Settings picker.
- `Pipeline.swift` — Orchestrates: WhisperKit transcribe → dictionary replacements → `Clipboard.typeText` (direct accessibility insert, clipboard untouched; ⌘V paste only as fallback, with the full clipboard restored). The clipboard hold applies to the finished text here; in live mode `StatusMenuController` applies it to the finished transcript on release (never per chunk — that trampled the user's clipboard mid-dictation). Two-phase warmUp: fast GPU load (~5-10s), then background ANE specialization.
- `ModelState.swift` — Persists downloaded model path and ANE specialization state to `~/.config/ainstype/model_state.json`.
- `Dictionary.swift` — Reads `dictionary.toml`, applies spoken→written replacements. `[terms]` words/names can feed the Whisper prompt via `PromptBuilder` (capped at 40 tokens) when `TranscriptionTuning.usePrompt` is on. It is off. WhisperKit 0.17.0 to 1.0.0 returned empty transcriptions with `promptTokens`; 1.1.x fixed that, but on the eval test split the prompt raised hallucination on non-speech from 1.8% to 13.5% and added about 270 ms (`Eval/results/test-1.1.1-report.md`). The eval variant `improved-prompt` measures it.
- `Clipboard.swift` — `NSPasteboard` + `CGEvent` Cmd+V paste (no osascript). Requires Accessibility permission. `RestoreLedger` handles restoring the user's clipboard after a synthetic paste; `copyAndHold` implements the `clipboard_hold_seconds` setting and `copyPinned` leaves text on the clipboard for good (cancelling any pending restore). `FocusSnapshot`/`PasteOutcome` verify delivery: a posted ⌘V returns nothing, so the focused element's character count and caret are compared before/after (never its text — privacy). `.failed` is deliberately conservative (no focused element, or a non-text target that didn't change) so editors that don't update those attributes don't produce false failures.
- `RecoveryBubble.swift` — Non-activating floating panel shown bottom-center when a transcription can't be delivered (paste/insert failed, transcription errored) or on "Copy Latest". Shows the text with a Copy button, auto-dismisses after 6s (hard cap 20s, hover suspends the countdown), never steals keyboard focus so ⌘V still goes to the user's app. Timers run in `.common` run loop modes so an open menu can't stall them. Replaces the previous `UNUserNotification` error path.
- `Config.swift` — TOMLKit-based config, reads `~/.config/ainstype/` files.
- `LaunchAgent.swift` — Manages `~/Library/LaunchAgents/com.ainstype.menubar.plist` for auto-start at login.
- `Updater.swift` — Sparkle auto-update (`SUFeedURL` = latest GitHub release `appcast.xml`, key in login Keychain account `ainstype`). Scheduled updates use gentle reminders: never pops a window while recording or unfocused, the menu item turns into "Install Update x.y.z…" instead. Off when `SUPublicEDKey` is missing (`swift run`). Updates ship the slim DMG; `Pipeline` copies a bundled model out of the app (`~/Library/Application Support/ainstype/Models`) so it survives the update.
- `Logger.swift` — Writes to `os_log` and `~/Library/Logs/ainstype/app.log`.

## Configuration

Config dir: `~/.config/ainstype/`.

Files:
- `config.toml` — User overrides (hotkey, language, `languages` (e.g. `["de", "en"]`: limits auto-detection), `recording.input_device`, `clipboard_hold_seconds`, `transcription.hallucination_filter` (default on; `false` restores the 0.8 transcription behaviour), `transcription.tuning` (`"veto"` default; `"veto-retry"`, `"veto-lang"`, `"improved"`, `"baseline"`: see `TranscriptionTuning.named`))
- `dictionary.toml` — Custom terms for Whisper biasing + spoken→written replacements
- `model_state.json` — Cached WhisperKit model path and ANE specialization state

## Build & Distribution

The app is built and distributed as a signed/notarized `.app` bundle in a DMG.

- Code signing identity: override via the `SIGN_IDENTITY` env var (e.g. `Developer ID Application: Your Name (TEAMID)`); team id via `TEAM_ID`. Defaults in `build_app.sh` are the maintainer's.
- Notarization keychain profile: `ainstype-notary`
- Build script: `build_app.sh` (prompts to bundle WhisperKit model; set `BUNDLE_MODEL=yes|no` to skip prompt)
- WhisperKit model: `openai_whisper-large-v3-v20240930_turbo_632MB` (~616MB). Bundled in DMG or downloaded on first run.

## Key conventions

- Targets macOS 14+ (Sonoma), Apple Silicon only.
- SPM dependencies: WhisperKit (pinned to exactly 1.1.1: decoding changes between releases, so bump on purpose and re-run the eval), TOMLKit (0.6.0+).
- Two-phase model loading: GPU-first for fast startup (~5-10s), then background ANE specialization for optimal inference.
