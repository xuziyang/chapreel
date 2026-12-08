# AGENTS.md — ChapReel Engineering Guide

Instructions for AI coding agents working in `/Users/xuziyang/code/github/xzygh/chapreel`.
See [README.md](README.md) for user setup and [PROGRESS.md](PROGRESS.md) for milestone status and Phase 2/3 backlog.

## 1. Project Overview

ChapReel is an open-source (MIT) native macOS 14.0+ (Apple Silicon priority) AI video player written in Swift 6 using SwiftPM, SwiftUI/AppKit, `libmpv` (LGPL-2.1+ dynamic linking), `FFmpeg`, `WhisperKit` (`whisperkit-cli`), and `GRDB.swift` (SQLite WAL).

## 2. Module Map & Boundaries

Keep dependencies acyclic and business logic decoupled from SwiftUI views:

- `Sources/CLibmpv/`: C `systemLibrary` (`pkgConfig: "mpv"`) bridging `libmpv.2.dylib`.
- `Sources/ChapReelCore/`: Pure domain models (`VideoItem`, `SubtitleTrack`, `SubtitleCue`, `VideoSummary`, `Chapter`, `AIJob`), repository/engine/provider protocols, `SubtitleTimelineIndex`, `FileFingerprint`, `TimestampFormatter`, and `SRTCodec`/`VTTExporter`/`TXTExporter`/`MarkdownSummaryExporter`. No UI or database dependencies.
- `Sources/ChapReelPersistence/`: `AppDatabase` (GRDB WAL mode, `PRAGMA foreign_keys = ON`, migrations), `PersistenceRecords`, and `GRDB*Repository` implementations.
- `Sources/ChapReelPlayer/`: `LibMPVEngine` (`vo=libmpv` embedded + headless modes), `MPVVideoView.swift`, and `MediaImportService`.
- `Sources/ChapReelASR/`: `FFmpegAudioExtractor`, `ASRModelManager`, `WhisperOutputParser`, `WhisperKitCLIEngine`, `WhisperCppEngine`, and `TranscriptionPipeline`.
- `Sources/ChapReelAI/`: `LLMConfiguration`, `HTTPTransport`, `FileSecretStore` / `InMemorySecretStore`, `OpenAICompatibleProvider`, `AnthropicProvider`, `LLMProviderFactory`, `TranscriptChunker` / `LLMJSONExtractor`, and `VideoAnalysisPipeline`.
- `Sources/ChapReelJobs/`: Actor-isolated `JobQueue` (heavy limit = 1, light limit = 2) with broadcast `AsyncStream<JobProgressEvent>`, cooperative cancellation, and crash recovery.
- `Sources/ChapReelApp/`: macOS SwiftUI + AppKit shell (`ChapReelApp`, `AppState`, `PlayerViewModel`, `SubtitleViewModel`, `AnalysisViewModel`, `JobHUDViewModel`, `KeyboardShortcutMonitor`, `Views/`).

## 3. Build, Run & Test Commands

Always export `PKG_CONFIG_PATH` for Homebrew `mpv` / `libarchive`:

```bash
# Debug build
PKG_CONFIG_PATH=/opt/homebrew/lib/pkgconfig:/opt/homebrew/opt/libarchive/lib/pkgconfig swift build

# Release build
PKG_CONFIG_PATH=/opt/homebrew/lib/pkgconfig:/opt/homebrew/opt/libarchive/lib/pkgconfig swift build -c release

# Launch app
PKG_CONFIG_PATH=/opt/homebrew/lib/pkgconfig:/opt/homebrew/opt/libarchive/lib/pkgconfig swift run ChapReelApp

# Run all tests (pass Swift Testing plugin path when building with Apple Command Line Tools)
PKG_CONFIG_PATH=/opt/homebrew/lib/pkgconfig:/opt/homebrew/opt/libarchive/lib/pkgconfig \
  swift test -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
```

- **Do NOT run `swift package reset`** unless intentionally updating `Package.resolved`: `.build/checkouts/GRDB.swift` is cached locally.
- In restricted sandboxes, add `--disable-sandbox` and `CLANG_MODULE_CACHE_PATH=/tmp/chapreel-clang-cache TMPDIR=/tmp` if SwiftPM/Clang cache directories are unwritable.

## 4. Critical Tooling & Swift 6 Rules

1. **No `@State` or `@FocusState` in SwiftUI Views (CommandLineTools Constraint)**:
   - Apple Command Line Tools omits `SwiftUIMacros` (and `XCTest.framework`). Using `@State` or `@FocusState` fails `swift build` when full `Xcode.app` is absent.
   - Store all view state in `@MainActor @Observable` classes (`AppState`, `*ViewModel`) and bind via `@Bindable` (`let appState` on the `ChapReelApp` root).
2. **Testing Framework**:
   - Write all unit/integration tests using Swift Testing (`import Testing`, `@Suite`, `@Test`, `#expect`, `#require`), never `XCTest`.
   - Keep `ChapReelAITests`, `ChapReelJobsTests`, `ChapReelPersistenceTests`, and `ChapReelCoreTests` 100% offline using `AppDatabase.inMemory()`, mock `HTTPTransport`, `InMemorySecretStore`, and stub `LLMProvider`s.
3. **Swift 6 Concurrency & macOS Pitfalls**:
   - C callbacks passed to `libmpv` (`@convention(c)`) must be top-level `nonisolated` functions—inline closures inside `@MainActor` types inherit actor isolation and trap (`SIGTRAP`) when invoked from mpv threads.
   - Terminal DB writes in cancelled `Task`s abort under GRDB cancellation (`CancellationError`): run final status persistence inside `Task.detached` (see `JobQueue.execute`).
   - Protect against late progress writes and actor-reentrancy races across `await`: `JobQueue` tracks `finalizingJobIds` and `terminalStatuses` to guarantee `waitUntilFinished(jobId:)` never overwrites terminal state or deadlocks.
   - Normalize temporary test paths on macOS with `.resolvingSymlinksInPath()` (`/var` -> `/private/var`).
   - Do not send `Notification` across actor boundaries in `NSViewRepresentable` `Coordinator` delegates; extract weak view references cleanly on main actor.

## 5. Privacy, Persistence & License Guardrails

- **License Hygiene**: Keep ChapReel strictly **MIT** with dynamically linked `libmpv` (**LGPL-2.1+**). Never introduce GPL-licensed dependencies or code.
- **Privacy by Default**: Never upload local video or audio files. Only subtitle text is sent to LLMs, and remote endpoints (`!LLMConfiguration.isLocalEndpoint`) must remain gated by explicit user consent (`CloudConsentSheet` / `isCloudConsentRemembered`).
- **Secrets**: Store API keys in a user-only (`0600`) local file via `FileSecretStore` (`~/Library/Application Support/ChapReel/secrets.json`), never in SQLite or `UserDefaults`.
- **Database Evolution**: Add new schema changes strictly via additive `DatabaseMigrator` migrations in `AppDatabase.swift` (do not mutate shipped `v1_initial`). Preserve `.manual` chapters whenever regenerating `.ai` chapters.

## 6. Verification Checklist

Before finishing any milestone or code change:
1. Run debug build (`swift build`) and full test suite (`swift test ...`) and verify all targets pass with 0 failures.
2. Run release build (`swift build -c release`) when touching concurrency, C interop, or release-sensitive code.
3. Update [PROGRESS.md](PROGRESS.md) when completing features or changing project status.
