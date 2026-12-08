# ChapReel Implicit Invariants & Formal Verification Audit

This ledger catalogs every implicit invariant discovered across all 7 ChapReel modules (`ChapReelCore`, `ChapReelPersistence`, `ChapReelJobs`, `ChapReelAI`, `ChapReelASR`, `ChapReelPlayer`, `ChapReelApp`), records whether each invariant held before the audit (**PROVEN** or **REFUTED** with a minimal counterexample), documents the exact fix, gives the post-fix proof sketch, and links directly to the deterministic Swift Testing property test enforcing it.

---

## 1. `ChapReelCore`

### `INV-CORE-01`: `TimestampFormatter` Round-Trip & Non-Negative Output
- **Formal Statement**: For every `ms` in `0...(Int64.max / 2)` and separator `sep ∈ {",", "."}`, `parseSubtitle(formatSubtitle(ms, decimalSeparator: sep)) == ms`; for any `ms < 0`, `formatSubtitle(ms) == "00:00:00,000"` and `formatDisplay(ms) == "00:00"`.
- **Pre-Fix Verdict**: **REFUTED** (weak `String(format: "%02d", ...)` + negative clamping ok, but `parseSubtitle` had unchecked integer multiplication overflow).
- **Counterexample**: `parseSubtitle("9999999999999999:00:00,000")` trapped (`EXC_BREAKPOINT`) on `hours * 3_600` signed `Int64` overflow.
- **Fix**: Rewrote `formatSubtitle` / `formatDisplay` with branchless UTF-8 byte formatting and guarded `parseSubtitle` with checked `multipliedReportingOverflow` / `addingReportingOverflow` returning `TimestampParseError.invalidFormat`.
- **Post-Fix Proof Sketch**: `ms ≥ 0` is enforced by `max(0, milliseconds)`; hours/minutes/seconds/ms biject to decimal digits in `Int64` without exceeding `Int64.max / 2`, while checked arithmetic aborts before overflow on parse.
- **Test**: `Tests/ChapReelCoreTests/PropertyAndInvariantTests.swift` (`timestampProperties`).

### `INV-CORE-02`: Strict ASCII Digit Acceptance in `TimestampFormatter.parseSubtitle`
- **Formal Statement**: Only ASCII `'0'...'9'` digits are accepted in hours, minutes (`0..<60`), seconds (`0..<60`), and fractional fields; signed prefixes and Unicode digits throw `TimestampParseError.invalidFormat`.
- **Pre-Fix Verdict**: **REFUTED**.
- **Counterexample**: `Int("+01")` and Unicode numeric scalars (`"½"`, `"Ⅳ"`, `"０"`) were accepted by Foundation/Swift `Int(...)` or `isNumber`.
- **Fix**: Implemented `parseASCIIDigits` checking every UTF-8 byte satisfies `0x30 <= b && b <= 0x39`.
- **Post-Fix Proof Sketch**: Direct byte-range guard rejects `+`, `-`, fullwidth digits, Roman/fraction scalars, and letters before any arithmetic runs.
- **Test**: `Tests/ChapReelCoreTests/PropertyAndInvariantTests.swift` (`timestampProperties`).

### `INV-CORE-03`: `SRTCodec` Parse/Export Canonicalization & Blank-Line Safety
- **Formal Statement**: For any non-empty `[SubtitleCue]`, `SRTCodec.parse(SRTCodec.export(cues))` succeeds and returns cues with monotonic `seq == 1...N`, `0 <= startMs <= endMs`, and non-decreasing `startMs`, even when input cues contain `\r`, `\r\n`, `\u{FEFF}` BOM, shuffled `seq`, `endMs < startMs`, or internal whitespace-only lines.
- **Pre-Fix Verdict**: **REFUTED**.
- **Counterexample**: Exporting a cue containing `"\n   \n"` emitted an internal blank line, splitting one cue into two blocks on re-parse where the second fragment failed `SRTParseError.invalidTimingLine`. Additionally Swift `Character` coalescing of `"\r\n"` caused single-`Character` line splitters to mis-handle `\r` vs `\r\n`.
- **Fix**: Added `sanitizeCueText` dropping whitespace-only internal lines on export and switched `SRTCodec.parse` to a single-pass UTF-8 scanner (`0x0A` / `0x0D` handling).
- **Post-Fix Proof Sketch**: Every emitted cue block contains non-empty non-whitespace text lines separated strictly by single `\n\n` boundaries; UTF-8 scanning treats `0x0D 0x0A`, standalone `0x0D`, and `0x0A` uniformly without grapheme coalescing.
- **Test**: `Tests/ChapReelCoreTests/PropertyAndInvariantTests.swift` (`srtCodecProperties`).

### `INV-CORE-04`: WebVTT Timing Settings Parsing
- **Formal Statement**: `SRTCodec.parse` parses end timestamps followed by space- OR tab-delimited cue settings (`--> HH:MM:SS.mmm\talign:start`).
- **Pre-Fix Verdict**: **REFUTED**.
- **Counterexample**: Tab-separated cue settings (`"00:00:01.000 --> 00:00:02.000\tposition:50%"`) failed to split on tab when only space `' '` was checked.
- **Fix**: Split `endToken` using `drop(while: \.isWhitespace).prefix(while: { !$0.isWhitespace })`.
- **Post-Fix Proof Sketch**: Whitespace scanning strips arbitrary spaces/tabs before reading the timestamp token and terminates cleanly at any trailing whitespace.
- **Test**: `Tests/ChapReelCoreTests/PropertyAndInvariantTests.swift` (`srtCodecProperties`).

### `INV-CORE-05`: `SubtitleTimelineIndex` Lookup Exactness & No Lookback Horizon Bug
- **Formal Statement**: Across arbitrary overlapping, nested (>16 cues), unsorted, and equal-`startMs` cues, `activeCue`, `nextCue`, and `previousCue` match the sorted timeline semantics, never loop when multiple cues share `startMs`, and always return strictly earlier `startMs < positionMs` on `previousCue` (with `previousCue(beforeMs: 0) == nil`).
- **Pre-Fix Verdict**: **REFUTED**.
- **Counterexample**: A long outer cue `(0...200_000 ms)` followed by `>16` short inner cues caused the hardcoded `16`-cue backward scan in `activeCueIndex` to miss the outer cue and return `nil`; `previousCue(beforeMs: 0)` returned an active cue at `startMs == 0`; equal `startMs` cues repeated indefinitely on backward navigation.
- **Fix**: Precomputed `prefixMaxEndMs[i] = max_{j <= i} cues[j].endMs` to prune exact backward scan in O(1) amortized time without any fixed horizon; fixed `previousCue` to partition strictly at `< activeStart`.
- **Post-Fix Proof Sketch**: If `prefixMaxEndMs[idx] < positionMs`, then `∀ j ≤ idx: cues[j].endMs < positionMs`, so no earlier cue can contain `positionMs` — exactness is preserved with zero false negatives.
- **Test**: `Tests/ChapReelCoreTests/PropertyAndInvariantTests.swift` (`timelineIndexDifferentialOracle`).

### `INV-CORE-06`: `FileFingerprint` Error Propagation & Multi-Region Hashing
- **Formal Statement**: `FileFingerprint.compute(for:)` throws `FileFingerprintError.unreadableFile` for missing paths or directories and reflects single-byte mutations in head, midpoint, and tail windows on large (>128 KB) files.
- **Pre-Fix Verdict**: **REFUTED**.
- **Counterexample**: Unreadable handles swallowed errors via `try?` and hashed empty `Data()`, assigning identical fingerprints to different missing files.
- **Fix**: Replaced `try?` with typed `do/catch` throwing `FileFingerprintError.unreadableFile`, added `readExact` short-read loop, and pre-allocated 64-byte ASCII hex table.
- **Post-Fix Proof Sketch**: File size + up to 3×64 KB regions are read through `readExact`; any I/O failure exits via thrown `FileFingerprintError`.
- **Test**: `Tests/ChapReelCoreTests/PropertyAndInvariantTests.swift` (`fileFingerprintInvariants`).

### `INV-CORE-07`: `VideoWatchStatus.currentChapter` Overflow-Safe Matching
- **Formal Statement**: Matches the latest chapter covering `positionMs` (or latest started fallback) without signed `Int64` overflow even when `chapter.startMs == Int64.max`.
- **Pre-Fix Verdict**: **REFUTED** (`max(chapter.startMs + 1, chapter.endMs)` trapped when `startMs == Int64.max`).
- **Fix**: Guarded `upper = chapter.startMs < Int64.max ? max(chapter.startMs + 1, chapter.endMs) : chapter.endMs`.
- **Test**: `Tests/ChapReelCoreTests/PropertyAndInvariantTests.swift` (`presentationAndResumeInvariants`).

### `INV-CORE-08`: `HomeSections.build` Disjointness & Single-Item Non-Duplication
- **Formal Statement**: No video appears in both `continueWatching` and `recentlyPlayed`; a 1-video played library does not duplicate the card into `recentlyImported`.
- **Pre-Fix Verdict**: **REFUTED**.
- **Fix**: Built `inProgressIDs` from ALL in-progress videos before filtering `recentlyPlayed` and gated `recentlyImported` when `videos.count == 1 && (!continueWatching.isEmpty || !recentlyPlayed.isEmpty)`.
- **Test**: `Tests/ChapReelCoreTests/PropertyAndInvariantTests.swift` (`presentationAndResumeInvariants`).

### `INV-CORE-09`: `MediaFileTypes.resumePositionMs` Clamping & Short-Clip Survival
- **Formal Statement**: Returns a position in `0...max(0, durationMs)`, resetting to `0` near EOF while preserving positions in short clips (`durationMs <= 3_000`).
- **Pre-Fix Verdict**: **REFUTED** (fixed 3s threshold reset non-trivial progress in <=3s videos).
- **Fix**: Clamped target to `[0, durationMs]` and scaled EOF threshold proportionally for clips shorter than 3s.
- **Test**: `Tests/ChapReelCoreTests/PropertyAndInvariantTests.swift` (`presentationAndResumeInvariants`).

---

## 2. `ChapReelPersistence`

### `INV-DB-01`: Batched Badge Read Consistency (`GRDBLibraryBadgeRepository`)
- **Formal Statement**: Single-transaction `fetchAll()` returns `hasSubtitles`, sorted `chapters`, `hasSummary`, and `latestFailedJob` identical to `fetch(videoId:)` for every persisted video.
- **Fix**: Added `GRDBLibraryBadgeRepository` reading all 4 tables in one snapshot transaction (`dbWriter.read`). Note: `fetchAll()` returns sparse entries (omitting videos with empty badges; callers treat missing keys as empty `LibraryVideoBadgeSnapshot()`).
- **Test**: `Tests/ChapReelPersistenceTests/PersistencePropertyTests.swift` (`batchBadgesMatchOracle`).

### `INV-DB-02`: Positive Unique Timeline-Consistent `seq` & Safe Active Track Switching
- **Formal Statement**: `saveTrack` guarantees `seq` is positive (`>= 1`), unique, and non-decreasing in timeline order; `setActiveTrack` leaves the current active track untouched if `targetTrackId` does not exist.
- **Pre-Fix Verdict**: **REFUTED** (`setActiveTrack` cleared `is_active = 0` on all siblings before updating the non-existent target, leaving 0 active tracks; duplicate `seq` values corrupted ordering).
- **Fix**: Added `PersistenceHelpers.normalizedSeqs` and pre-update existence verification in `GRDBSubtitleRepository.setActiveTrack`.
- **Test**: `Tests/ChapReelPersistenceTests/PersistencePropertyTests.swift` (`repositoryInvariants`).

### `INV-DB-03`: `VideoRepository` Limit, Playback Rate & Content-Hash Upsert Safety
- **Formal Statement**: Negative limits in `listRecent` return `[]`; non-finite/non-positive `playbackRate` sanitizes to `1.0`; `upsert` handles `content_hash` collision cleanly.
- **Pre-Fix Verdict**: **REFUTED** (negative SQL `LIMIT` and invalid `NaN` rates/collisions could fail constraints or pollute UI state).
- **Test**: `Tests/ChapReelPersistenceTests/PersistencePropertyTests.swift` (`repositoryInvariants`).

### `INV-DB-04`: `JobRepository` Terminal State Immutability, `[0, 1]` Progress & Retry Reset
- **Formal Statement**: `progress` is clamped to `[0, 1]`; late `.queued`/`.running` writes never overwrite `.completed`/`.failed`/`.cancelled` (`WHERE status IN ('queued', 'running')`); `incrementRetry` resets `progress = 0.0`, `stage_label = NULL`, and `status = 'queued'`.
- **Pre-Fix Verdict**: **REFUTED** (fire-and-forget worker progress updates could overwrite a terminal job row back to `.running`).
- **Test**: `Tests/ChapReelPersistenceTests/PersistencePropertyTests.swift` (`repositoryInvariants`).

### `INV-DB-05`: `.manual` Chapter Preservation on AI Regeneration
- **Formal Statement**: `replaceChapters(videoId:, source: .ai, ...)` deletes only `.ai` chapters and preserves all `.manual` chapters intact; `upsertChapter` enforces `seq >= 1` and `endMs >= startMs`.
- **Pre-Fix Verdict**: **PROVEN** for manual preservation; strengthened `upsertChapter` bounds.
- **Test**: `Tests/ChapReelPersistenceTests/PersistencePropertyTests.swift` (`repositoryInvariants`).

### `INV-DB-06`: Canonical Symlink Deduplication in `LibraryFolderRepository`
- **Formal Statement**: Adding two paths resolving to the same physical directory via symlinks produces only one row in `library_folders`.
- **Pre-Fix Verdict**: **REFUTED** (`/var/...` vs `/private/var/...` created duplicate rows).
- **Test**: `Tests/ChapReelPersistenceTests/PersistencePropertyTests.swift` (`repositoryInvariants`).

---

## 3. `ChapReelJobs`

### `INV-JOB-01`: Bounded Heavy & Light Worker Concurrency
- **Formal Statement**: At every instant, active heavy jobs (`.asr`) ≤ `maxConcurrentHeavyJobs` (default 1) and active light jobs ≤ `maxConcurrentLightJobs` (default 2).
- **Fix**: O(N) scheduling using maintained `runningHeavyCount` and `runningLightCount` counters inside actor `JobQueue`.
- **Test**: `Tests/ChapReelJobsTests/JobQueuePropertyTests.swift` (`concurrencyLimitsCancelRetryAndUnknownWait`).

### `INV-JOB-02`: Terminal Monotonicity, Cancellation Persistence & No Progress Regression
- **Formal Statement**: Emitted and persisted job progress stays in `[0, 1]` and never decreases within a run; terminal writes execute in uncancelled `Task.detached` after draining `inFlightProgressWrites` so SQLite cancellation never drops `.cancelled`/`.failed` status.
- **Pre-Fix Verdict**: **REFUTED** (GRDB threw `CancellationError` inside cancelled task during terminal DB update; late `handleProgressUpdate` overwrote terminal status).
- **Test**: `Tests/ChapReelJobsTests/JobQueuePropertyTests.swift` (`randomizedBurstConcurrencyAndProgressMonotonicity`).

### `INV-JOB-03`: Pre-Start Cancellation Emits No Spurious `.running`
- **Formal Statement**: Cancelling a queued job before execution begins never emits a `.running` event.
- **Pre-Fix Verdict**: **REFUTED** (`execute` emitted `.running` unconditionally before checking `cancelledIds` / `Task.isCancelled`).
- **Test**: `Tests/ChapReelJobsTests/JobQueuePropertyTests.swift` (`concurrencyLimitsCancelRetryAndUnknownWait`).

### `INV-JOB-04`: `waitUntilFinished` Deadlock Freedom & Bounded Terminal Cache
- **Formal Statement**: `waitUntilFinished(jobId:)` always terminates — returning `.failed` for unknown/deleted IDs and persisted terminal status if evicted from `terminalStatuses` cache; `deinit` resumes any remaining waiters.
- **Pre-Fix Verdict**: **REFUTED** (waiting on an already-finished evicted or non-existent job suspended forever).
- **Test**: `Tests/ChapReelJobsTests/JobQueuePropertyTests.swift` (`concurrencyLimitsCancelRetryAndUnknownWait`).

### `INV-JOB-05`: Active/Finalizing Retry Idempotency
- **Formal Statement**: Calling `retry(jobId:)` while the job is queued, running, or finalizing returns the existing record without launching a duplicate concurrent task.
- **Pre-Fix Verdict**: **REFUTED** (duplicate retry corrupted counts and started parallel duplicate execution).
- **Test**: `Tests/ChapReelJobsTests/JobQueuePropertyTests.swift` (`concurrencyLimitsCancelRetryAndUnknownWait`).

---

## 4. `ChapReelAI`

### `INV-AI-01`: Strict Local vs Cloud Endpoint Classification (`LLMConfiguration.isLocalEndpoint`)
- **Formal Statement**: Only localhost, `[::1]`, `0.0.0.0`, `.local`, loopback IPv4 `127.0.0.0/8`, and RFC1918 IPv4 (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`) classify as local; arbitrary hostnames sharing numeric prefixes (`10.evil.com`, `127.attacker.org`, `172.32.0.1`) return `false`.
- **Pre-Fix Verdict**: **REFUTED** (`host.hasPrefix("10.")`, `"172.16."`, etc. allowed DNS-spoofed external hosts to bypass `CRCloudConsentSheet`).
- **Fix**: Parsed strict 4-octet decimal IPv4 bounds (`0...255`).
- **Test**: `Tests/ChapReelAITests/AIPropertyTests.swift` (`localEndpointHostProperties`).

### `INV-AI-02`: `LLMJSONExtractor` Resilience to `<think>`, Internal Code Fences, and `>100` Citations
- **Formal Statement**: Handles closed/unclosed `<think>` blocks, JSON strings containing Markdown `` ``` `` fences, and arbitrary prose `[#seq MM:SS]` citations exceeding 100 entries prior to the JSON payload.
- **Pre-Fix Verdict**: **REFUTED** (unclosed `<think>` kept garbage; Markdown fence splitter broke JSON string literals containing code blocks; 100-candidate limit exhausted on prose citation lists).
- **Fix**: Added fast-path direct JSON decoding, closed+unclosed `<think>` stripping, and single-pass UTF-8 stack scanner skipping invalid `[` prose arrays without an arbitrary candidate cap.
- **Test**: `Tests/ChapReelAITests/AIPropertyTests.swift` (`jsonExtractorAndFlexibleIntProperties`).

### `INV-AI-03`: `TranscriptChunker` Window Bounds
- **Formal Statement**: For every chunk produced from overlapping cues, `chunk.endMs == chunk.cues.map(\.endMs).max() >= chunk.startMs`.
- **Pre-Fix Verdict**: **REFUTED** (`endMs` used `selected.last.endMs`, which could be less than an earlier longer overlapping cue's `endMs`).
- **Test**: `Tests/ChapReelAITests/AIPropertyTests.swift` (`pipelineInvariants`).

### `INV-AI-04`: `FlexibleInt64` Safe Number Coercion
- **Formal Statement**: Accepts `Int64`, trimmed `#12`/`"12"` strings, and finite in-range `Double`s; yields `nil` without trapping for overflowing finite doubles (`1e30`), `NaN`, or malformed strings.
- **Pre-Fix Verdict**: **REFUTED** (`Int64(d)` trapped when finite double exceeded `Int64.max`).
- **Test**: `Tests/ChapReelAITests/AIPropertyTests.swift` (`jsonExtractorAndFlexibleIntProperties`).

### `INV-AI-05`: Pipeline Grounding, Q&A Determinism, and Empty Chapter Guard
- **Formal Statement**: Duplicate `.seq` cues never trap (`buildCueMap`); `normalizeChapters` drops zero-duration slices; failed/empty chapter generation preserves existing DB `.ai` chapters; `selectCuesForQuestion` is deterministic, respects `maxCharacters` budget, and tokenizes 2-char ASCII, CJK bigrams, Kana, and Hangul.
- **Pre-Fix Verdict**: **REFUTED** (`Dictionary(uniqueKeysWithValues:)` crashed on duplicate `.seq`; zero-duration trailing chapters persisted).
- **Test**: `Tests/ChapReelAITests/AIPropertyTests.swift` (`pipelineInvariants`).

---

## 5. `ChapReelASR`

### `INV-ASR-01`: Bounded Line Log Buffer Memory & UTF-8 Boundary Safety
- **Formal Statement**: `BoundedLineLogBuffer` emits the exact same lines as a full-stream splitter across arbitrary byte chunk boundaries while bounding retained tail size strictly to `<= maxTailBytes` valid UTF-8 bytes.
- **Pre-Fix Verdict**: **REFUTED** (O(K²) front-shift AND `tailData.removeFirst` could cut a multi-byte UTF-8 character such as Chinese text mid-sequence, causing `String(decoding:as:UTF8.self)` to inflate bytes via `U+FFFD` beyond `maxTailBytes`).
- **Fix**: Replaced front-shifts with O(1) `lineCursor` and trimmed orphaned UTF-8 continuation bytes (`(b & 0xC0) == 0x80`) after tail eviction.
- **Test**: `Tests/ChapReelASRTests/ASRPropertyTests.swift` (`boundedLineBufferDifferentialTest`).

### `INV-ASR-02`: `WhisperOutputParser` Token Stripping, Progress Validation, and Overflow Safety
- **Formal Statement**: Strips complete `<|...|>` tokens cleanly without corrupting partial `<|` text; accepts only `0...100%` progress values (rejecting `>100%`, `-5%`, timestamps, and word-attached `foo50%`); safely drops `safeMillis` overflowing segments without trapping.
- **Pre-Fix Verdict**: **REFUTED** (`250%` clamped to `1.0`; extreme doubles overflowed `Int64`).
- **Test**: `Tests/ChapReelASRTests/ASRPropertyTests.swift` (`whisperOutputParserInvariants`).

### `INV-ASR-03`: ASR Pipeline Monotonic `[0, 1]` Progress Reporting
- **Formal Statement**: Reported progress stays finite, within `0.0...1.0`, and monotonically non-decreasing under out-of-order engine callbacks.
- **Fix**: `MonotonicProgressReporter` actor.
- **Test**: `Tests/ChapReelASRTests/ASRPropertyTests.swift` (`pipelineMonotonicProgressAndPresetCache`).

### `INV-ASR-04`: Transcription Cache Keyed by Model Preset
- **Formal Statement**: Cached tracks only satisfy cache hits when `track.modelName` matches the requested `ASROptions.modelPreset` (upgrading `.tiny` -> `.small` runs fresh inference).
- **Pre-Fix Verdict**: **REFUTED** (cache lookup ignored preset differences).
- **Test**: `Tests/ChapReelASRTests/ASRPropertyTests.swift` (`pipelineMonotonicProgressAndPresetCache`).

---

## 6. `ChapReelPlayer`

### `INV-PLY-01` & `INV-PLY-02`: Incremental Library Scan, Symlink Dedup, Unreadable Skipping & Thumbnail Repair
- **Formal Statement**: `MediaImportService.importURLs` deduplicates symlink aliases by resolved physical path, skips unreadable/broken symlinks when `skipUnreadable == true`, skips SHA-256 re-hashing on unchanged files (`fileSize > 0` & `mtime <= updatedAt`), and `MediaLibraryService.refresh()` regenerates deleted/missing thumbnail files even when video metadata scan skips hashing.
- **Pre-Fix Verdict**: **REFUTED** (full folder scans re-hashed every file sequentially and deleted missing-file thumbnails stayed broken on subsequent refreshes).
- **Test**: `Tests/ChapReelPlayerTests/PlayerPropertyTests.swift` (`importAndLibraryIncrementalInvariants`).

### `INV-PLY-03` & `INV-PLY-04`: Thumbnail Target Clamping & `DirectoryWatcher` Lifecycle Safety
- **Formal Statement**: Capture timestamp stays finite inside `[0, duration]` for clips `<1s`, `0s`, `.nan`, and `.infinity`; rapid start/stop/deinit cycles on `DirectoryWatcher` never race or crash.
- **Pre-Fix Verdict**: **REFUTED** (`min(max(dur*0.1, 1.0), dur-0.5)` produced negative or post-EOF timestamps on `<1s` clips).
- **Test**: `Tests/ChapReelPlayerTests/PlayerPropertyTests.swift` (`thumbnailTargetAndWatcherLifecycle`).

### `INV-PLY-05` & `INV-PLY-06`: `libmpv` Thread/Lock Hygiene & Shutdown Safety
- **Formal Statement**: All `@convention(c)` wakeup/render callbacks are top-level `nonisolated` functions; `MPVOpenGLLayer` serializes `mpv_render_context_render` and `mpv_render_context_free` under `renderLock` + `CGLLockContext`; `MPV_END_FILE_REASON_STOP` avoids spurious play/pause churn.
- **Verification**: Verified via C-interop release build (`swift build -c release`) and headless `LibMPVEngineTests`.

---

## 7. `ChapReelApp`

### `INV-APP-01`: Zero SwiftUI `@State` / `@FocusState` Macro Usage (CommandLineTools Constraint)
- **Formal Statement**: Zero occurrences of `@State` or `@FocusState` exist in `Sources/ChapReelApp/`; all view state resides in `@MainActor @Observable` models and `CRHoverFlag` / `CRTextFieldCoordinator`.
- **Verification**: Static grep guard (`grep -rnE '@(State|FocusState)\b' Sources/ChapReelApp/`) + clean CLI `swift build`.

### `INV-APP-02`: Stale Async Video Selection Guard (`selectionGeneration`)
- **Formal Statement**: Rapidly switching videos increments `selectionGeneration`; stale `loadSubtitles` / `loadAnalysis` continuations from an earlier video abort before overwriting active UI state.
- **Verification**: Inspected `AppState.selectVideo` and `AppState.returnToLibrary` (`Sources/ChapReelApp/AppState.swift`).

### `INV-APP-03`: Deadlock-Free Synchronous Termination Flush
- **Formal Statement**: App termination flushes current playback progress synchronously on `@MainActor` (`updatePlaybackProgressSync`) without dispatching a semaphore wait onto an async actor/Task queue.
- **Pre-Fix Verdict**: **REFUTED** (previous termination path blocked `MainActor` waiting on an async DB Task needing `MainActor` / GRDB).
- **Verification**: Inspected `AppDelegate.applicationWillTerminate` -> `AppState.handleAppWillTerminateSync()` -> `PlayerViewModel.persistProgressSynchronously()`.

### `INV-APP-04`: Live Cloud Privacy Banner & Host Consent Scoping
- **Formal Statement**: Settings sheet privacy status reflects live unsaved `baseURLText` (`previewIsLocalEndpoint`), and cloud consent persistence (`consentedCloudHosts`) scopes strictly per `(host, port)` rather than trusting arbitrary non-local endpoints.
- **Pre-Fix Verdict**: **REFUTED** (banner read saved `llmConfig` instead of draft URL, and cloud consent ignored host changes).
- **Verification**: Inspected `AnalysisViewModel.previewIsLocalEndpoint`, `AnalysisViewModel.consentHostKey`, and `CRSettingsSheet`.
