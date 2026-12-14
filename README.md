# WhiskerFlow

WhiskerFlow is That Works' internal dictation tool for macOS. It requires signing in
with a That Works Atlas account before it will dictate. The repository is public
because installed copies read their updates from it.

Push-to-talk dictation: hold a key, speak, release — WhiskerFlow transcribes on your
Mac and pastes the text wherever your cursor is.

**Privacy:** see [PRIVACY.md](PRIVACY.md) for what stays on your Mac, what is sent to
Atlas and others, and what the app reads.

- **On-device dictation** — dictation uses Parakeet TDT v3 on your Mac by default;
  dictation audio and transcripts stay on the Mac. Meeting recordings and their
  transcripts are uploaded to Atlas, and the team leaderboard on Atlas shows colleagues
  your name and daily counts (never text). No telemetry or crash reports are sent;
  diagnostics stay on this Mac (2.1.1 and earlier still send them; see
  [PRIVACY.md](PRIVACY.md)).
- **Nothing else to install** — no Python, no Homebrew. The model downloads itself on first use.
- **Works offline too** — once you are signed in, a built-in Apple Speech engine needs no
  download, for the languages macOS can recognise on this Mac. It never sends audio to Apple.
- **Styles by app category** — dictation into Messages, Slack, Mail, code editors, AI chats and documents
  is written in that category's tone (Formal, Casual, Very casual or Literal). Browsers are sorted by the
  website you're on. Change tones, or move individual apps, in **Assistant → Styles**; all rules run on this Mac.
- **Floating HUD** with a live level meter, a rich menu-bar popover, searchable/editable
  history, Corrections that learn names and fixes from the words you fix (and can hint them to the recogniser), configurable hotkey, and hold-to-talk or tap-to-toggle modes.

## Requirements

- A That Works Atlas account.
- macOS 26 (Tahoe) or later on an Apple Silicon Mac. WhiskerFlow 0.8.7 remains
  available for macOS 14 and 15. The release is arm64-only:
  FluidAudio, which runs the default Parakeet engine, does not build for Intel yet.

## Install

**One-line installer** (recommended — downloads and installs the latest notarized release):

```sh
curl -fsSL https://raw.githubusercontent.com/jw29247/WhiskerFlow/main/script/install.sh | bash
```

The installer checks the app's signature and asks Gatekeeper to approve it before
installing. If WhiskerFlow is already running, it asks it to quit and reopens it
afterwards; if WhiskerFlow doesn't quit (for example while it saves a recording),
nothing is changed — quit it yourself and run the installer again.

**Manual** — download `WhiskerFlow-x.y.z.dmg` from [Releases](https://github.com/jw29247/WhiskerFlow/releases/latest),
open it, and drag the app to Applications. Builds are Developer-ID signed and notarized,
so they open normally — no right-click → Open needed.

**Homebrew cask** — modern Homebrew no longer installs casks from a raw URL, so use the tap:

```sh
brew tap jw29247/whiskerflow https://github.com/jw29247/WhiskerFlow
brew install --cask jw29247/whiskerflow/whiskerflow   # Homebrew may first ask you to `brew trust` the tap
```

Once installed, WhiskerFlow checks for new releases daily and offers to install them in
place (Sparkle), so the install step above is one-time.

After launching, sign in with Atlas. The onboarding screen walks you through Microphone and
Accessibility permissions (Accessibility is what lets WhiskerFlow paste at the cursor).

## Usage

1. Hold **fn** (configurable) anywhere.
2. Speak. A floating HUD shows the live input level.
3. Release. The transcript is pasted at your cursor (or copied — your choice).

For a **voice note**, focus a message box that accepts files. Hold **Right Shift**
on its own until you see "Recording voice note", then speak. Release to paste the
WAV file. You decide when to send it. Press Esc while holding the key to discard it.

Voice notes always use hold-to-record, even when dictation uses tap mode. Choose a
different key (a modifier on its own, a function key or a key combination) or turn
voice notes off in **Settings → Dictation**. If dictation or another WhiskerFlow
shortcut already uses that key, it takes priority. The **Copy to clipboard only**
setting also applies to voice notes. If an app ignores the paste, open **Dictate**
to copy the latest file again or show it in Finder.

Open the main window for searchable history, inline editing, retry of failed runs,
and Insights (lifetime words, speaking speed, streaks and activity). Choose how long
history is kept — forever, a year, 90 days (the default), 30 days, 7 days, 24 hours,
or not at all — in **Settings → History** or from the History screen. Insights keep
counts only, never transcript text, and survive any retention setting; their daily
totals feed the team leaderboard. The menu-bar
icon gives quick access to recent transcripts.

### Engines

| Engine | Download | Offline | Notes |
| --- | --- | --- | --- |
| Parakeet TDT v3 (default) | model on first use | after download | Fast on-device dictation and meeting transcripts, Apple Silicon |
| Apple Speech | none | always | Built into macOS; the fallback. On-device only: a language macOS can't recognise on this Mac is refused, not sent to Apple |

Dictation in a language Parakeet doesn't cover uses Apple's on-device dictation model,
which macOS downloads from Apple the first time you use that language.

Pick the engine in **Settings → Advanced** and the language in **Settings → Dictation**. Whisper (WhisperKit and the
Whisper CLI) was removed; a build that finds its downloaded models deletes them.

## Build from source

```sh
swift build          # build
swift test           # run the test suites
swift run WhiskerFlow # run (or use script/build_and_run.sh to run as a .app bundle)
```

Package a distributable DMG + zip:

```sh
script/package_release.sh   # outputs dist/WhiskerFlow-<version>.dmg and .zip
```

Regenerate the app icon:

```sh
swift script/make_icon.swift Resources/AppIcon.iconset && \
  iconutil -c icns Resources/AppIcon.iconset -o Resources/AppIcon.icns
```

## Architecture

- **`WhiskerFlowCore`** — pure, dependency-free (system SQLite only), unit-tested: the
  transcript store (`transcripts.sqlite`, migrated from the older `transcripts.json`,
  which is removed once imported so retention covers all history), retention, Insights aggregates, search, vocabulary, transcription request/result models, and shared value types.
- **`WhiskerFlow`** (app target) — SwiftUI/AppKit UI plus the engines
  (`ParakeetTDTv3Engine`, `AppleSpeechEngine`, `AppleDictationEngine`) behind a
  `TranscriptionService` coordinator, audio capture, paste, and hotkey services.

## Source compatibility in 0.8.6

This is a breaking source release for packages importing `WhiskerFlowCore` or
`WhiskerFlowAppSupport`. The macOS app's saved data and settings remain compatible.

Removed APIs: `TranscriptionEngine`, `TranscriptionRequest.initialPrompt` (including
its initializer argument), `AudioCapturing`, `SampleTranscribing`,
`AudioDeviceCataloging`, `AudioTapFormatPolicy`, `MicrophoneSelection.reconcile`,
`MicrophonePermissionController.refreshForApplicationActivation`,
`AgencyVocabularyPolicy.initialVocabulary`, `MeetingCoverageStatus`, and
`MeetingRecordingSessionManifest.isCompleteLocally`.

Source integrations should call their engine implementations directly, omit the
unused prompt, retain the selected microphone UID, and use `refresh()` for
permission refresh. Audio taps use the input node's hardware input format.

## Notes on signing

Local builds use ad-hoc signing. Public releases use `script/notarize.sh` with
Developer ID signing, Apple notarization, and a signed Sparkle update archive.
See [AGENTS.md](AGENTS.md) for the complete release and appcast publishing steps.
