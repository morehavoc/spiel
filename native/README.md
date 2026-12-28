# Spiel — developer notes

The native Swift app. For what Spiel is and how to get it, see the
[top-level README](../README.md). Releasing: [RELEASING.md](RELEASING.md).

## What it looks like

Press ⌘⇧D, talk, press it again. The text lands in whatever had focus. (Prefer
hold-to-talk? Settings → Dictation.)

![Spiel v2 listening panel — hold the hotkey, the menu bar mic goes orange, the panel shows the live waveform and the transcript as each segment lands](docs/media/spiel-v2-demo.gif)

Three moments from that clip:

| Idle | Mid-sentence | Done |
|---|---|---|
| ![Menu bar with the Spiel mic icon idle](docs/media/spiel-v2-still-1.png) | ![Panel with the first sentence landed while the waveform keeps moving](docs/media/spiel-v2-still-3.png) | ![Panel with the full paragraph before the hotkey is released](docs/media/spiel-v2-still-4.png) |

Everything in that panel ran on the laptop — Parakeet on the Neural Engine, no
network, no API key. (Yes, it heard "Claude Code" as "clawed code". Local models
have opinions.)

## First-run setup and the `spiel` command (2.5.0)

**Setup window.** A fresh install opens *Set up Spiel*: Microphone, Accessibility (named as this macOS does, `PrivacyPane`; so
Spiel can type into other apps; the step ticks itself within a second of the switch
going on), Notifications, the speech model (name, size, a real download bar from
FluidAudio's own byte count, then "Loading onto the Neural Engine"; on failure the
error and a Retry), and a "Try it" line with the current shortcut. It replaces the
launch-time permission prompts rather than adding to them; close it early and
whatever is still unanswered is asked then, before any dictation. An upgrade that
already has mic + Accessibility + an answered notification prompt + the model on disk
never sees it. Reopen any time: Help → **Setup…**.
While it is open Spiel has a Dock icon, which brings the window back from under System Settings.

**Messages.** `Notifier.post` shows a macOS notification, or, when notifications or their
banners are off, Spiel's own window (`NoticePanel`): never both. Give each message the button
that leads to the fix, and `solved`, which takes the window away by itself.

**`spiel` command.** Help → **Install Command Line Tool…** links
`~/.local/bin/spiel` to `Spiel.app/Contents/Helpers/spiel` (no sudo; `/usr/local/bin`
is offered only if it is writable and `~/.local/bin` is not on your PATH; an existing
file that is not a Spiel link is never overwritten). It uses the app's model cache,
vocabulary and settings.

```bash
spiel transcribe meeting.m4a                  # text to stdout
spiel transcribe talk.mp4 -f srt -o talk.srt  # also md, vtt, json
cat clip.wav | spiel transcribe - -f json     # stdin
spiel transcribe *.m4a -f vtt -o subs/        # several files → a folder
spiel transcripts                              # Listen transcripts, newest first
spiel transcripts show 1                       # print one
spiel history -n 5                             # recent dictations (read-only)
spiel doctor                                   # models, versions, paths
```

Files of any length go through the same VAD + 14 s segmenter as dictation (a 3-minute
file: 18 segments, 4.4 s on an M4). `--engine unified|v3|apple` (default: Settings, with
the app's fallback), `--vocab builtin|none|<file>` (default: your vocabulary over the
built-ins), `-q` quiet.

### For AI agents

- Run `spiel transcribe <file> -f json -q`. **stdout carries only the result**;
  progress and diagnostics go to stderr (errors still print with `-q`).
- JSON (one file → object, several → array of these), keys in this order:
  `{"file": str, "duration_s": num, "engine": str, "words": int,
  "segments": [{"start": num, "end": num, "text": str}], "text": str, "errors": [str]}`.
  Times are seconds from the start of the file (ms precision), monotonic. `text` is
  the segments joined, with `\n\n` at pauses ≥ 2 s. `errors` lists segments the engine
  failed on (non-empty = partial transcript).
- Exit codes: **0** ok · **1** usage · **2** file unreadable / missing / not audio ·
  **3** engine or model failure (also when some segments failed; output holds what did
  transcribe) · **4** no speech found (a valid, silent file — not a failure; json still
  prints, with empty `segments`). Several files: all attempted, exit = most severe of
  3 > 2 > 4. **5** no license: official build only, trial over or license revoked;
  one line on stderr, nothing transcribed. A source build never exits 5.
- Inputs: anything AVFoundation reads (wav aiff caf m4a mp3 aac mp4 mov), or `-` for
  stdin. The first run of an engine downloads its model (~615 MB unified) to
  `~/Library/Application Support/FluidAudio/Models`, progress on stderr.
- `spiel transcripts list --json` → `[{number, name, path, title, started,
  duration_s, words}]`; `spiel transcripts show <n|name>` prints the markdown;
  `spiel history --json` → `[{date, app, words, text}]`, newest first.

## Screenshots in Listen (2.7.0)

While Listen is recording or paused, **⌃⌥⌘S** (or the camera button in the Listen panel,
or menu → Take Screenshot) captures the display the mouse pointer is on, full screen.
Spiel's own windows are left out of the shot by ScreenCaptureKit's content filter, so
the panel does not flicker. Outside Listen the shortcut posts "Start Listen to add
screenshots." and does nothing else.

- The PNG goes in a folder beside the transcript, named after it:
  `2026-09-11 1400 Board review/screenshot-12-34.png` (`-2`, `-3`… for two in the same
  second). Mode 0600, folder 0700. Renaming the meeting moves the folder with the file.
- The transcript gets `![Screenshot 12:34](2026-09-11%201400%20Board%20review/screenshot-12-34.png)`
  at that offset, so any Markdown viewer shows it inline. The panel shows
  `[12:34] Screenshot`. A sentence that started before the shot but was transcribed
  after it still lands above it; a shot taken while paused is stamped with the pause
  counted, below the `[paused …]` line. Copy (plain text) leaves screenshots out.
- Needs Screen Recording (System Settings → Privacy & Security → Screen & System Audio Recording).
  The first shot asks for it; Setup has an optional step for it. macOS may
  want Spiel reopened after the switch goes on. Without it the shot fails with a
  notification and a menu line — it is never dropped silently.
- Rebind in Settings → General → Shortcuts → Screenshot, same rules as the other two.
  If Listen was already on ⌃⌥⌘S, Screenshot starts on ⌃⌥⌘2.
- Local files only. Send Diagnostics includes no screenshot and no screenshot path:
  log lines and report values that name one are blanked like transcript names.

## Settings, History, Diagnostics (2.4.0)

**Settings…** (menu, ⌘, while the menu is open) has two tabs:

- **General** — rebind the Dictation, Listen and Screenshot shortcuts (click the field, press the
  combo; ⎋ cancels). A shortcut needs ⌘, ⌥ or ⌃ unless it is an F-key; bare-⌘
  standards (⌘Q, ⌘C, ⌘V…) and another hotkey's combo are refused with the reason
  under the field; a combo Carbon will not register is refused with its reason and
  the previous one stays. Global hotkeys are released while a field is recording, so
  ⌘⇧D reaches the field instead of starting a dictation. "Use F5 Instead" in the menu
  saves F5 as the shortcut. Dictation mode: press-to-toggle (the default, and what
  every earlier build did) or hold-to-talk. Microphone: system default or a named
  input; a picked device that is unplugged falls back to the default and the menu
  says so (`⚠︎ Yeti isn't connected. Using the system default.`). Engine:
  Unified (default) / v3 / Apple, switched live (deferred to the end of a running
  session), falling back through the others as before. History on/off, Open at Login,
  Diagnostic Logging. **When Listen stops → Run Shortcut** (2.8): pick one of your
  Shortcuts and it runs automatically every time Listen stops, with the saved transcript
  file as its input (`shortcuts run <name> --input-path <file>`); a failure posts a
  notification. The iPhone app has the same setting in its ⋯ menu (it opens Shortcuts and
  comes back). User guide: [docs/shortcuts.md](../docs/shortcuts.md).
- **Vocabulary** — edits `vocabulary.txt` in place (Save ⌘S, Revert, Show in Finder).

**History…** keeps the last 50 dictations that produced text — inserted or not, since
a failed insert is exactly when you want it back — with time, target app and word
count, in `~/Library/Application Support/Spiel/history.json` (0600, atomic write).
Search box, double-click or Copy to put one on the clipboard, Clear History… with a
confirmation. **Copy Last Dictation** in the menu works with history off too (memory
only). Not kept: Listen transcripts (they have their own files) and any dictation
taken while Secure Input was on (it may be a password).

**Help → Send Diagnostics…** saves a zip (save panel, Desktop by default) and reveals
it: app/macOS/chip/RAM, permission states, hotkey registration, mode, chosen and
active engine, models on disk, chosen and resolved microphone, last dictation
outcome, Secure Input holder, and the last 2,000 lines of `Spiel.log` if logging was
on. **No transcript text, history or vocabulary terms**: log lines that quote
dictated text are tagged `[dictated-text]` since 2.4 and withheld whole; every quoted
span on other lines (boost terms, window titles, pre-2.4 transcript lines) and every
transcript file name is blanked. `selftest` plants secrets and asserts none reach the
zip's folder.

## Listen — whole-meeting transcription (2.1.0)

Press **⌘⇧L** (or menu → Start Listening). A tall panel appears at the right edge of
the screen with an editable title (pre-filled from the frontmost window — Teams puts
the meeting name there), a level meter, a running counter (`Listening · 47:12 ·
6,200 words`) and the transcript growing paragraph by paragraph, newest at the bottom.
It keeps going until you press ⌘⇧L again or click Stop. Pause is a button.

- The transcript is written to `~/Documents/Spiel/Transcripts/<date> <time> <title>.md`
  every 30 s and on every paragraph break (atomic temp-file + rename, mode 0600), so a
  crash at minute 58 loses at most the paragraph in progress. YAML frontmatter
  (`started`/`ended` ISO 8601 with offset, `words`, `input_device`, `engine`), then
  `[MM:SS]` paragraphs. Editing the title renames the file.
- Paragraphs split on a pause of 2 s or more (and every 90 s in a monologue). A pause
  that long also drops the engine's carried decoder context, so a sentence after a long
  silence does not inherit the previous one's state.
- Markers are their own lines: `[paused 4 min]`, `[input changed to AirPods at 31:07]`,
  `[missed ~8 s at 31:07]` (a segment the engine failed on — a gap, not a stop).
- Offsets come from the audio sample counter, never the wall clock, with pauses added
  back so `[31:07]` means 31 minutes into the meeting.
- Hears the microphone and, by default, system audio (2.11, `SystemAudio.swift`).
- **Speaker labels** (2.11; menu → Label Speakers, on by default) are added after Stop, and
  after Transcribe Audio File…. Both write the exact samples the transcript was made from to
  a temp CAF (`PCMTap`), save the plain transcript first, label in the background one at a
  time, save again, and delete the CAF. The finished panel shows "Labelling speakers…"
  (`LabellingHint`) while its own transcript is being labelled.
- ⌘⇧D during Listen is refused with a reason (one microphone, one session). Listen never
  pastes, never touches Secure Input, and keeps no audio: only the temp copy for
  speaker labels, deleted once they are added.
- When you stop, the panel shows the summary and Copy (plain text) / Open (the file) /
  Done. Nothing else happens with the file; it is yours.

**Also changed for dictation:** capture now restarts itself when the audio route changes
mid-run (AirPods connect, a USB mic unplugs, the default input is switched), instead of
going quiet.

## Why a rewrite rather than an engine swap

The three long-standing complaints about v1 are all **architecture**, not model
quality, so changing the transcription API inside the Electron app would have fixed
none of them:

| Symptom | v1 cause | v2 fix |
|---|---|---|
| "It doesn't always turn on" | `globalShortcut.register()` returning `false` was handled with a `console.error` and a `// Could show an alert` TODO. Registration is system-exclusive, so a conflict left a live-looking menu bar with a dead hotkey. | `HotkeyManager` surfaces every failure: warning icon in the menu bar, a notification, the reason in the menu, and a one-click "Try F5 instead". |
| "Doesn't work right in some apps" | `osascript … keystroke "v"` per insertion, refocus by app *display name*, clipboard restored on a flat 100 ms timer, and only `readText()` saved — so an image on the clipboard was destroyed. | Two-tier insert: Accessibility `kAXSelectedTextAttribute` **with read-back verification**, falling back to `CGEvent` Cmd+V. Refocus by `NSRunningApplication` (pid). All pasteboard flavors preserved. Secure Input detected and reported. |
| CPU | A `requestAnimationFrame` loop at ~60 Hz calling a Zustand setter every tick, re-rendering the whole React tree inside a transparent `backdrop-blur` always-on-top window. Plus a renderer process kept resident forever after first use. | No Electron. Plain `NSPanel`, one custom view, redraw throttled to 15 Hz, no blur. VAD moved off the render loop entirely. |

Two accuracy bugs are also fixed:

* **Out-of-order sentences.** v1 appended transcription results in *completion* order,
  so two concurrent segments could swap. `TranscriptAssembler` stamps each segment at
  capture time and only releases a contiguous prefix.
* **Stale audio on every segment.** v1 saved the session's first 100 ms WebM chunk and
  prepended it to every later segment so the file would decode — shipping a duplicated
  fragment of the session opening each time, with a non-monotonic timeline. It also
  cleared its chunk buffer the instant speech was detected, discarding the start of the
  word. v2 works in raw `[Float]` PCM, so there is no container to repair, and keeps a
  300 ms pre-roll so onsets survive.

## Layout

```
native/
├── Package.swift
├── Sources/
│   ├── SpielCore/          # engine-agnostic library
│   │   ├── Transcriber.swift          # protocol, TranscriptSegment, errors
│   │   ├── ParakeetTranscriber.swift  # FluidAudio / Parakeet TDT on the ANE
│   │   ├── AppleSpeechTranscriber.swift # macOS 26 SpeechAnalyzer
│   │   ├── AudioCapture.swift         # AVAudioEngine → 16 kHz mono float; CoreAudio input list + device pick
│   │   ├── AudioSink.swift            # order-preserving, re-armable audio handoff
│   │   ├── LevelMeter.swift           # level-bar height: a dB window that follows the input
│   │   ├── VoiceActivityDetector.swift # energy-based speech gate
│   │   ├── DictationSession.swift     # VAD → segment → transcribe → assemble (+ timing on events)
│   │   ├── TranscriptAssembler.swift  # speech-order reassembly
│   │   ├── TranscriptDocument.swift   # Listen transcript: paragraphs, markers, frontmatter (pure)
│   │   ├── RecordingTimeline.swift    # where a timestamp is in the recording, which skips pauses (pure)
│   │   ├── AudioRecorder.swift        # iPhone: meeting audio to disk, readable after a crash
│   │   ├── RecordingFile.swift        # iPhone: that recording → the .m4a beside the transcript
│   │   ├── TranscriptStore.swift      # ~/Documents/Spiel/Transcripts, atomic saves
│   │   ├── ScreenshotStore.swift      # Listen screenshots: folder beside the transcript, names, moves
│   │   ├── HotkeyManager.swift        # Carbon global hotkeys (press + release), suspend for the recorder, failure surfaced
│   │   ├── Settings.swift             # SpielSettings (defaults), key names, shortcut rules, engine choice
│   │   ├── DictationHistory.swift     # last 50 dictations, search, 0600 atomic JSON
│   │   ├── DiagnosticsBundle.swift    # Send Diagnostics: report + redacted log tail, ditto zip
│   │   ├── WindowTitle.swift          # frontmost window title via AX (default Listen title)
│   │   ├── Glossary.swift             # custom-vocabulary post-pass
│   │   ├── TextInserter.swift         # AX + CGEvent insertion
│   │   ├── DiagnosticLog.swift        # ~/Library/Logs/Spiel.log (off by default; menu → Diagnostic Logging)
│   │   ├── FileTranscription.swift    # file reader (AVAssetReader), file → session, text/md/srt/vtt/json
│   │   ├── ToolArguments.swift        # `spiel` argument parsing + exit codes
│   │   ├── ModelSetup.swift           # model download progress, models on disk, setup checklist
│   │   ├── PanelLine.swift            # a Listen panel line: time, speaker, words; reading position
│   │   ├── LabellingHint.swift        # when the Listen panel says "Labelling speakers…"
│   │   ├── ListenTranscripts.swift    # `spiel transcripts` listing
│   │   ├── CommandLineInstaller.swift # ~/.local/bin/spiel symlink
│   │   └── Version.swift              # the version (bundle.sh + spiel --version read it)
│   ├── SpielTool/main.swift  # the user-facing `spiel` command (product spiel-tool)
│   ├── SpielCLI/           # developer harness (spiel-cli)
│   │   ├── main.swift                 # selftest/doctor/glossary/transcribe/live/replay/boost-eval/meter-eval
│   │   ├── SelfTest.swift             # the only test harness (no XCTest here)
│   │   ├── SelfTest25.swift           # 2.5: spiel contract, formats, file pipeline, setup, installer
│   │   ├── SelfTest26.swift           # 2.6: license gate, release rules
│   │   ├── SelfTest27.swift           # 2.7: screenshot markers, files, shortcut, diagnostics
│   │   └── SelfTestMacLabels.swift    # Mac: labels for a transcribed file, the labelling hint
│   └── SpielApp/           # menu-bar app
│       ├── main.swift                 # AppDelegate, menu, dictation + Listen lifecycle
│       ├── RecordingPanel.swift       # floating level-meter panel (dictation)
│       ├── ListenPanel.swift          # the Listen sidebar
│       ├── SettingsWindow.swift       # SwiftUI Settings + the AppKit shortcut recorder field
│       ├── HistoryWindow.swift        # SwiftUI History list
│       ├── SetupWindow.swift          # first-run setup window
│       ├── ScreenCapture.swift        # ScreenCaptureKit: display under the pointer → PNG
│       └── Notifier.swift             # user-facing messages: notification or NoticePanel
└── scripts/bundle.sh       # → build/Spiel.app
```

The user-editable vocabulary file lives outside the repo, at
`~/Library/Application Support/Spiel/vocabulary.txt` (Settings → Vocabulary). It is
merged over the built-in `Glossary` terms.

## Building

Official signed releases (license gate, Developer ID, notarization, Sparkle
updates): see [RELEASING.md](RELEASING.md). A source build has no license gate.

```
swift build -c release
.build/release/spiel-cli selftest     # 718/718 expected
./scripts/bundle.sh release           # → build/Spiel.app (+ Contents/Helpers/spiel)
```

The `spiel` command builds as `.build/release/spiel-tool`: SwiftPM puts every
executable in one folder, and on case-insensitive APFS a product named `spiel` would be
the app's `Spiel`.

Two things bite on a fresh machine:

- **SwiftPM's artifact downloader has hung on jaws-mini**, fetching FluidAudio's
  binary xcframework over the network. The workaround is to point `Package.swift` at
  the vendored copy in `vendor/FluidAudio` for the build and restore the remote URL
  before committing — the committed manifest must keep the remote dependency.
- **Signing uses a self-signed "Spiel Dev Signing" identity** in
  `~/Library/Keychains/spiel-signing.keychain-db`, which gives a stable designated
  requirement so Accessibility and Microphone grants survive rebuilds. Export
  `SPIEL_SIGN_KEYCHAIN_PASSWORD` before running `bundle.sh` if that keychain is
  locked. Without the identity the script signs ad-hoc and says so loudly — grants
  then break on every rebuild.

There is no XCTest target; `spiel-cli selftest` is the whole harness. SwiftUI builds
under the Command Line Tools, but **its macros do not**: CLT ships no
`SwiftUIMacros` plugin, so `@State` (a macro now) fails to compile — keep view state
in an `ObservableObject` with `@Published` instead.

## Engine choice

Primary is **Parakeet TDT via FluidAudio** (Apache 2.0), running on the Neural Engine.
On Argmax's M4 Mac mini benchmark Parakeet-v2 measured 11.7% WER at a 359x speed
factor — the only engine there that beats Apple's `SpeechTranscriber` (14.0% / 70x) on
accuracy *and* speed at once. FluidAudio's own figure is ~190x realtime on an M4 Pro.

**Apple `SpeechAnalyzer`** (macOS 26+) is the fallback and needs no third-party
download. The app degrades to it automatically if Parakeet's weights can't be fetched.

Parakeet weights come from HuggingFace on first run (hundreds of MB) and are cached by
FluidAudio. They are never committed.

## Custom vocabulary

Argmax note that Apple's new `SpeechTranscriber` **dropped** the Custom Vocabulary
feature its older API had, and Parakeet has no biasing hook either. So `Glossary` is a
separate stage downstream of whichever engine ran, carrying ArcGIS, GeoJSON, Esri,
dymaptic, AGOL, Survey123, Whisperframe and friends.

It is deliberately **not** a regex over prose: matching is whole-token on a fixed alias
list, longest-span-first. Substring matching would turn "scarcity" into "scARcGISty".

## Build

```bash
cd native
swift build -c release          # library + CLI + app
./scripts/bundle.sh             # → build/Spiel.app
```

Command Line Tools are sufficient; no Xcode.app required.

## Developer harness (spiel-cli)

For users and scripts, use `spiel` (above). `spiel-cli` is the test/benchmark harness:

```bash
spiel-cli doctor                        # environment + permission report
spiel-cli transcribe file.wav           # file → text, with timing
spiel-cli transcribe file.wav --engine apple
spiel-cli glossary "publish the arc gis layer as geo json"
spiel-cli live --seconds 8              # mic → text (needs mic permission); prints [route change → device]
```

The CLI exists so transcription can be proven without a GUI, without the microphone,
and without anyone present to click a TCC prompt.
