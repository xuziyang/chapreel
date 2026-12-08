# ChapReel

A modern, open-source (MIT) native macOS AI video player built with Swift 6, SwiftUI, AppKit, `libmpv`, WhisperKit, FFmpeg, and SQLite (`GRDB.swift`). Designed for watching lectures, technical tutorials, interviews, and long-form local videos with local playback, offline AI transcription, AI summaries, and smart chapter navigation.

## MVP Features

- **Native Multi-Format Playback (`ChapReelPlayer`)**:
  - Hardware-accelerated playback for MP4, MKV, MOV, AVI, and WebM via dynamically linked `libmpv`.
  - Drag-and-drop file/folder import, playlists, recent watch history, automatic resume-from-last-position, variable speed (`0.25x–4.0x`) with customizable `X` / `C` / `Z` speed shortcuts, audio track switching, a one-click subtitle display toggle, subtitle overlay font & offset styling, fullscreen, and floating always-on-top mini-player (PiP).
- **Offline Local ASR Subtitles (`ChapReelASR`)**:
  - Extracts 16kHz mono PCM audio via FFmpeg and transcribes locally on Apple Silicon (ANE / CoreML) via `whisperkit-cli` (with `whisper.cpp` adapter support).
  - Content-hash-based subtitle caching (avoids re-transcribing renamed or relocated copies), inline subtitle cue editing, real-time `O(log N)` timeline synchronization, keyword search, and export to `.srt`, `.vtt`, and `.txt`.
- **Pluggable AI Summary & Smart Chapters (`ChapReelAI`)**:
  - Supports local LLM servers (Ollama / LM Studio via OpenAI-compatible `/v1/chat/completions`) as well as cloud OpenAI-compatible (OpenAI, DeepSeek, etc.) and Anthropic (`/v1/messages`) providers.
  - Handles long transcripts with overlapping Map-Reduce chunking, grounds key takeaways and chapter boundaries to real subtitle `cue_seq` timestamps, supports inline manual chapter creation/editing/deletion (preserving `.manual` chapters across AI regenerations), renders chapter markers & hover previews on the scrub bar, and copies/exports structured Markdown (`.md`).
- **Async Job Queue & Persistence (`ChapReelJobs` + `ChapReelPersistence`)**:
  - SQLite WAL database (`GRDB.swift`), heavy/light concurrency scheduling, cooperative task cancellation, failure retry from the toolbar Job HUD, and interrupted-job recovery on launch.
- **Privacy & Appearance**:
  - API keys are stored in a user-only (`0600`) local file (`~/Library/Application Support/ChapReel/secrets.json`) via `FileSecretStore`, never in SQLite or `UserDefaults`.
  - Local video and audio files are never uploaded; sending subtitle text to non-local cloud LLM endpoints requires explicit user confirmation.
  - Supports System, Light, and Dark appearance modes (`外观主题`).

## Architecture Modules

- `ChapReelCore`: Domain models (`VideoItem`, `SubtitleTrack`, `SubtitleCue`, `VideoSummary`, `Chapter`, `AIJob`), service protocols, fast content fingerprinting, `SubtitleTimelineIndex`, and `SRT`/`VTT`/`TXT`/`Markdown` codecs.
- `ChapReelPersistence`: SQLite database (`WAL` mode, foreign keys, `v1_initial` migrations) and GRDB repositories.
- `ChapReelPlayer`: `LibMPVEngine` (`vo=libmpv` embedded + headless modes), `MPVOpenGLLayer` (`CAOpenGLLayer`), and `MediaImportService`.
- `ChapReelASR`: `FFmpegAudioExtractor`, `WhisperKitCLIEngine`, `WhisperCppEngine`, `ASRModelManager`, and `TranscriptionPipeline`.
- `ChapReelAI`: `OpenAICompatibleProvider`, `AnthropicProvider`, `LLMProviderFactory`, `FileSecretStore`, `TranscriptChunker`, `LLMJSONExtractor`, and `VideoAnalysisPipeline`.
- `ChapReelJobs`: Actor-isolated `JobQueue` with heavy/light concurrency limits and live `AsyncStream` progress events.
- `ChapReelApp`: macOS 14.0+ native three-column SwiftUI + AppKit window shell.

## Prerequisites

Install native dependencies via Homebrew on Apple Silicon macOS (macOS 14.0+):

```bash
brew install mpv ffmpeg whisperkit-cli
# Optional for 100% offline summaries & chapters:
brew install ollama
```

## Build, Run & Test

With Command Line Tools or Xcode installed:

```bash
# Debug build
PKG_CONFIG_PATH=/opt/homebrew/lib/pkgconfig:/opt/homebrew/opt/libarchive/lib/pkgconfig \
  swift build

# Release build
PKG_CONFIG_PATH=/opt/homebrew/lib/pkgconfig:/opt/homebrew/opt/libarchive/lib/pkgconfig \
  swift build -c release

# Launch the app from SwiftPM
PKG_CONFIG_PATH=/opt/homebrew/lib/pkgconfig:/opt/homebrew/opt/libarchive/lib/pkgconfig \
  swift run ChapReelApp
```

Run all test suites (when building with Apple Command Line Tools without full `Xcode.app`, pass the Swift Testing plugin path):

```bash
PKG_CONFIG_PATH=/opt/homebrew/lib/pkgconfig:/opt/homebrew/opt/libarchive/lib/pkgconfig \
  swift test -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
```

## Keyboard Shortcuts

| Shortcut | Action |
| --- | --- |
| `Space` | Play / Pause |
| `←` / `→` | Seek `-5s` / `+5s` |
| `⇧←` / `⇧→` | Previous / Next Chapter |
| `[` / `]` | Playback speed `-0.25x` / `+0.25x` |
| `Backspace` | Reset speed to `1.0x` |
| `M` | Mute / Unmute |
| `F` | Toggle Fullscreen |
| `⌘O` | Open video file or folder |
| `⌘⇧O` | Load external subtitle |
| `⌘F` | Focus subtitle search |
| `⌘⌥S` | Toggle left sidebar |
| `⌘\` | Toggle right AI inspector |
| `⌘⇧P` | Toggle floating mini-player (PiP) |
| `⌘,` | Open Settings (ASR, LLM & Appearance) |

## License Hygiene

- **ChapReel**: [MIT License](LICENSE)
- **GRDB.swift**: MIT License
- **libmpv (dynamically linked via `pkg-config`)**: LGPL-2.1+
- **WhisperKit (`whisperkit-cli`)**: MIT License
