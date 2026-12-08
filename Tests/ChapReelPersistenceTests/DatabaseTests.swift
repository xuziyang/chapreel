@testable import ChapReelCore
@testable import ChapReelPersistence
import Foundation
import GRDB
import Testing

@Suite("ChapReelPersistence Database Tests")
struct DatabaseTests {
    private func withTempDirectory(_ body: (URL) async throws -> Void) async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChapReelDBTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try await body(tempDir)
    }

    @Test("On-disk WAL mode and migration idempotency")
    func onDiskWALAndMigrationIdempotency() async throws {
        try await withTempDirectory { tempDir in
            let dbPath = tempDir.appendingPathComponent("chapreel.sqlite").path
            let db1 = try AppDatabase.onDisk(at: dbPath)
            let journalMode = try await db1.dbWriter.read { db in
                try String.fetchOne(db, sql: "PRAGMA journal_mode")
            }
            #expect(journalMode?.lowercased() == "wal")

            // Re-opening on the same file should run migrator idempotently without errors.
            let db2 = try AppDatabase.onDisk(at: dbPath)
            let tables = try await db2.dbWriter.read { db in
                try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'")
            }
            #expect(tables.contains("videos"))
            #expect(tables.contains("subtitle_tracks"))
            #expect(tables.contains("subtitle_cues"))
            #expect(tables.contains("video_summaries"))
            #expect(tables.contains("chapters"))
            #expect(tables.contains("ai_jobs"))
            #expect(tables.contains("library_folders"))

            let cueColumns = try await db2.dbWriter.read { db in
                try Row.fetchAll(db, sql: "PRAGMA table_info(subtitle_cues)").map { $0["name"] as String }
            }
            #expect(!cueColumns.contains("translated_text"))

            let videoColumns = try await db2.dbWriter.read { db in
                try Row.fetchAll(db, sql: "PRAGMA table_info(videos)").map { $0["name"] as String }
            }
            #expect(videoColumns.contains("is_removed"))
        }
    }

    @Test("Video repository CRUD, progress update, and cascade delete")
    func videoRepositoryCRUDProgressAndCascadeDelete() async throws {
        let db = try AppDatabase.inMemory()
        let videoRepo = GRDBVideoRepository(database: db)
        let subRepo = GRDBSubtitleRepository(database: db)
        let analysisRepo = GRDBAnalysisRepository(database: db)
        let jobRepo = GRDBJobRepository(database: db)

        let older = VideoItem(
            contentHash: "hash-older",
            filePath: "/tmp/older.mp4",
            title: "Older Video",
            durationMs: 120_000,
            lastPlayedAt: Date(timeIntervalSince1970: 1_000)
        )
        let newer = VideoItem(
            contentHash: "hash-newer",
            filePath: "/tmp/newer.mkv",
            title: "Newer Video",
            durationMs: 240_000,
            lastPlayedAt: Date(timeIntervalSince1970: 2_000)
        )
        try await videoRepo.upsert(older)
        try await videoRepo.upsert(newer)

        let fetchedByHash = try await videoRepo.fetch(contentHash: "hash-newer")
        #expect(fetchedByHash?.id == newer.id)

        try await videoRepo.updatePlaybackProgress(
            videoId: older.id,
            positionMs: 45_000,
            rate: 1.5,
            playedAt: Date(timeIntervalSince1970: 5_000)
        )

        let recent = try await videoRepo.listRecent(limit: 10)
        #expect(recent.map(\.id) == [older.id, newer.id])
        #expect(recent.first?.lastPositionMs == 45_000)
        #expect(recent.first?.playbackRate == 1.5)

        // Attach children to `older` and verify cascade delete removes everything.
        let track = SubtitleTrack(
            videoId: older.id,
            sourceType: .aiASR,
            language: "en",
            label: "Whisper Small",
            isActive: true
        )
        let cue = SubtitleCue(trackId: track.id, seq: 1, startMs: 0, endMs: 1_000, text: "Hello")
        try await subRepo.saveTrack(track, cues: [cue])

        let summary = VideoSummary(
            videoId: older.id,
            trackId: track.id,
            language: "zh",
            providerId: "ollama",
            modelName: "qwen2.5",
            overviewMarkdown: "Summary"
        )
        try await analysisRepo.saveSummary(summary)

        let chapter = Chapter(
            videoId: older.id,
            source: .ai,
            seq: 1,
            title: "Intro",
            startMs: 0,
            endMs: 30_000
        )
        try await analysisRepo.upsertChapter(chapter)

        let job = AIJob(videoId: older.id, jobType: .asr, status: .completed, progress: 1.0)
        try await jobRepo.create(job)

        try await videoRepo.delete(id: older.id)

        #expect(try await videoRepo.fetch(id: older.id) == nil)
        #expect(try await subRepo.fetchTracks(videoId: older.id).isEmpty)
        #expect(try await subRepo.fetchCues(trackId: track.id).isEmpty)
        #expect(try await analysisRepo.fetchLatestSummary(videoId: older.id) == nil)
        #expect(try await analysisRepo.fetchChapters(videoId: older.id).isEmpty)
        #expect(try await jobRepo.list(videoId: older.id).isEmpty)
    }

    @Test("Subtitle repository batch insert (2000 cues), active track switch, and cue edit")
    func subtitleRepositoryBatchInsertActiveSwitchAndCueEdit() async throws {
        let db = try AppDatabase.inMemory()
        let videoRepo = GRDBVideoRepository(database: db)
        let subRepo = GRDBSubtitleRepository(database: db)

        let video = VideoItem(contentHash: "hash-sub", filePath: "/tmp/lecture.mp4", title: "Lecture")
        try await videoRepo.upsert(video)

        let track1 = SubtitleTrack(
            videoId: video.id,
            sourceType: .aiASR,
            language: "en",
            label: "ASR v1",
            isActive: true
        )
        let batchCues = (1...2_000).map { i in
            SubtitleCue(
                trackId: track1.id,
                seq: i,
                startMs: Int64(i * 1_000),
                endMs: Int64(i * 1_000 + 800),
                text: "Line \(i)"
            )
        }
        try await subRepo.saveTrack(track1, cues: batchCues)

        let fetchedCues = try await subRepo.fetchCues(trackId: track1.id)
        #expect(fetchedCues.count == 2_000)
        #expect(fetchedCues.first?.seq == 1)
        #expect(fetchedCues.last?.seq == 2_000)

        let firstCueId = try #require(fetchedCues.first?.id)
        try await subRepo.updateCueText(cueId: firstCueId, text: "Edited Line 1")
        let updatedCues = try await subRepo.fetchCues(trackId: track1.id)
        #expect(updatedCues.first?.text == "Edited Line 1")
        #expect(updatedCues.first?.isEdited == true)

        // Saving a second active track should deactivate the first.
        let track2 = SubtitleTrack(
            videoId: video.id,
            sourceType: .external,
            language: "zh",
            label: "External SRT",
            isActive: true
        )
        try await subRepo.saveTrack(track2, cues: [])

        let active = try await subRepo.fetchActiveTrack(videoId: video.id)
        #expect(active?.id == track2.id)
        let allTracks = try await subRepo.fetchTracks(videoId: video.id)
        #expect(allTracks.first(where: { $0.id == track1.id })?.isActive == false)

        // Switching active track back to track1 should persist and include edited cue in exports.
        try await subRepo.setActiveTrack(videoId: video.id, trackId: track1.id)
        let switched = try await subRepo.fetchActiveTrack(videoId: video.id)
        #expect(switched?.id == track1.id)

        let reloadedCues = try await subRepo.fetchCues(trackId: track1.id)
        let exportedSRT = SRTCodec.export(reloadedCues)
        let exportedVTT = VTTExporter.export(reloadedCues)
        #expect(exportedSRT.contains("Edited Line 1"))
        #expect(exportedVTT.contains("Edited Line 1"))
    }

    @Test("Analysis repository summary history and selective AI chapter replacement")
    func analysisRepositorySummaryAndSelectiveChapterReplacement() async throws {
        let db = try AppDatabase.inMemory()
        let videoRepo = GRDBVideoRepository(database: db)
        let analysisRepo = GRDBAnalysisRepository(database: db)

        let video = VideoItem(contentHash: "hash-ana", filePath: "/tmp/talk.mkv", title: "Talk")
        try await videoRepo.upsert(video)

        let s1 = VideoSummary(
            videoId: video.id,
            language: "zh",
            providerId: "ollama",
            modelName: "qwen2.5",
            overviewMarkdown: "First draft",
            keyPoints: [SummaryKeyPoint(title: "P1", detail: "D1", startMs: 10_000)],
            createdAt: Date(timeIntervalSince1970: 100)
        )
        let s2 = VideoSummary(
            videoId: video.id,
            language: "zh",
            providerId: "openai",
            modelName: "gpt-4o-mini",
            overviewMarkdown: "Latest summary",
            keyPoints: [SummaryKeyPoint(title: "P2", detail: "D2", startMs: 25_000)],
            createdAt: Date(timeIntervalSince1970: 200)
        )
        try await analysisRepo.saveSummary(s1)
        try await analysisRepo.saveSummary(s2)

        let latest = try await analysisRepo.fetchLatestSummary(videoId: video.id)
        #expect(latest?.id == s2.id)
        #expect(latest?.keyPoints == s2.keyPoints)

        let manualChapter = Chapter(
            videoId: video.id,
            source: .manual,
            seq: 1,
            title: "Manual Bookmark",
            startMs: 5_000,
            endMs: 15_000,
            isEdited: true
        )
        try await analysisRepo.upsertChapter(manualChapter)

        let oldAI = Chapter(
            videoId: video.id,
            source: .ai,
            seq: 1,
            title: "Old AI Chapter",
            startMs: 0,
            endMs: 10_000
        )
        try await analysisRepo.replaceChapters(videoId: video.id, source: .ai, chapters: [oldAI])

        let newAI1 = Chapter(videoId: video.id, source: .ai, seq: 1, title: "New AI 1", startMs: 0, endMs: 20_000)
        let newAI2 = Chapter(videoId: video.id, source: .ai, seq: 2, title: "New AI 2", startMs: 20_000, endMs: 50_000)
        try await analysisRepo.replaceChapters(videoId: video.id, source: .ai, chapters: [newAI1, newAI2])

        let chapters = try await analysisRepo.fetchChapters(videoId: video.id)
        #expect(chapters.count == 3)
        #expect(chapters.contains(where: { $0.id == manualChapter.id }))
        #expect(!chapters.contains(where: { $0.id == oldAI.id }))
        #expect(chapters.map(\.startMs) == [0, 5_000, 20_000])
    }

    @Test("Job repository lifecycle, retry increment, and interrupted recovery")
    func jobRepositoryLifecycleRetryAndInterruptedRecovery() async throws {
        let db = try AppDatabase.inMemory()
        let videoRepo = GRDBVideoRepository(database: db)
        let jobRepo = GRDBJobRepository(database: db)

        let video = VideoItem(contentHash: "hash-job", filePath: "/tmp/job.mp4", title: "Job Video")
        try await videoRepo.upsert(video)

        let queuedJob = AIJob(videoId: video.id, jobType: .asr, status: .queued)
        let runningJob = AIJob(videoId: video.id, jobType: .summarize, status: .running, progress: 0.4)
        let completedJob = AIJob(videoId: video.id, jobType: .chapters, status: .completed, progress: 1.0)

        try await jobRepo.create(queuedJob)
        try await jobRepo.create(runningJob)
        try await jobRepo.create(completedJob)

        let activeBefore = try await jobRepo.listActive()
        #expect(activeBefore.count == 2)

        try await jobRepo.updateProgress(
            jobId: queuedJob.id,
            status: .running,
            stageLabel: "语音识别",
            progress: 0.75,
            errorMessage: nil
        )
        let updated = try await jobRepo.fetch(id: queuedJob.id)
        #expect(updated?.status == .running)
        #expect(updated?.stageLabel == "语音识别")
        #expect(updated?.progress == 0.75)

        try await jobRepo.markInterruptedJobsAsFailed()

        let activeAfter = try await jobRepo.listActive()
        #expect(activeAfter.isEmpty)

        let recoveredQueued = try await jobRepo.fetch(id: queuedJob.id)
        let recoveredRunning = try await jobRepo.fetch(id: runningJob.id)
        let unchangedCompleted = try await jobRepo.fetch(id: completedJob.id)
        #expect(recoveredQueued?.status == .failed)
        #expect(recoveredRunning?.status == .failed)
        #expect(unchangedCompleted?.status == .completed)

        try await jobRepo.incrementRetry(jobId: queuedJob.id)
        let retried = try await jobRepo.fetch(id: queuedJob.id)
        #expect(retried?.retryCount == 1)
        #expect(retried?.status == .queued)
        #expect(retried?.errorMessage == nil)
    }

    @Test("Library folder repository add, dedupe by path, scan mark, and remove")
    func libraryFolderRepositoryLifecycle() async throws {
        let db = try AppDatabase.inMemory()
        let folderRepo = GRDBLibraryFolderRepository(database: db)

        let folder = LibraryFolder(path: "/tmp/lectures", bookmarkData: Data([1, 2, 3]))
        try await folderRepo.add(folder)

        var folders = try await folderRepo.list()
        #expect(folders.count == 1)
        #expect(folders.first?.path == "/tmp/lectures")

        // Adding the same path again refreshes the bookmark instead of duplicating.
        var refreshed = folder
        refreshed.bookmarkData = Data([9, 9])
        try await folderRepo.add(refreshed)
        folders = try await folderRepo.list()
        #expect(folders.count == 1)
        #expect(folders.first?.bookmarkData == Data([9, 9]))

        let scannedAt = Date(timeIntervalSince1970: 2_000)
        try await folderRepo.markScanned(id: folder.id, at: scannedAt)
        folders = try await folderRepo.list()
        #expect(folders.first?.lastScannedAt == scannedAt)

        try await folderRepo.remove(id: folder.id)
        #expect(try await folderRepo.list().isEmpty)
    }

    @Test("Video repository list all, favorite toggle, and thumbnail update")
    func videoRepositoryLibraryOperations() async throws {
        let db = try AppDatabase.inMemory()
        let videoRepo = GRDBVideoRepository(database: db)

        let video = VideoItem(
            contentHash: "hash-lib",
            filePath: "/tmp/lib.mp4",
            title: "Library Video",
            durationMs: 60_000
        )
        try await videoRepo.upsert(video)

        try await videoRepo.setFavorite(videoId: video.id, isFavorite: true)
        try await videoRepo.updateThumbnail(videoId: video.id, thumbnailPath: "/tmp/thumb.jpg")

        let all = try await videoRepo.listAll()
        #expect(all.count == 1)
        #expect(all.first?.isFavorite == true)
        #expect(all.first?.thumbnailPath == "/tmp/thumb.jpg")

        try await videoRepo.setFavorite(videoId: video.id, isFavorite: false)
        let reverted = try await videoRepo.fetch(id: video.id)
        #expect(reverted?.isFavorite == false)
    }

    @Test("Subtitle repository replaceAllTracks removes all old tracks and preserves video summary")
    func subtitleRepositoryReplaceAllTracksOverwritesOldSubtitles() async throws {
        let db = try AppDatabase.inMemory()
        let videoRepo = GRDBVideoRepository(database: db)
        let subRepo = GRDBSubtitleRepository(database: db)
        let analysisRepo = GRDBAnalysisRepository(database: db)

        let video = VideoItem(contentHash: "hash-replace", filePath: "/tmp/replace.mp4", title: "Replace")
        try await videoRepo.upsert(video)

        let oldASRTrack = SubtitleTrack(videoId: video.id, sourceType: .aiASR, language: "en", label: "ASR", isActive: false)
        try await subRepo.saveTrack(oldASRTrack, cues: [
            SubtitleCue(trackId: oldASRTrack.id, seq: 1, startMs: 0, endMs: 1_000, text: "Old ASR line")
        ])

        let oldExtTrack = SubtitleTrack(videoId: video.id, sourceType: .external, language: "zh", label: "Old Ext", isActive: true)
        try await subRepo.saveTrack(oldExtTrack, cues: [
            SubtitleCue(trackId: oldExtTrack.id, seq: 1, startMs: 0, endMs: 1_000, text: "Old External line")
        ])

        let summary = VideoSummary(
            videoId: video.id,
            trackId: oldExtTrack.id,
            language: "zh",
            providerId: "ollama",
            modelName: "qwen2.5",
            overviewMarkdown: "Summary kept"
        )
        try await analysisRepo.saveSummary(summary)

        let newTrack = SubtitleTrack(videoId: video.id, sourceType: .external, language: "auto", label: "imported.vtt", isActive: true)
        let newCues = [
            SubtitleCue(trackId: newTrack.id, seq: 1, startMs: 500, endMs: 1_500, text: "New Line 1"),
            SubtitleCue(trackId: newTrack.id, seq: 2, startMs: 2_000, endMs: 3_000, text: "New Line 2")
        ]
        try await subRepo.replaceAllTracks(for: video.id, with: newTrack, cues: newCues)

        let remainingTracks = try await subRepo.fetchTracks(videoId: video.id)
        #expect(remainingTracks.count == 1)
        #expect(remainingTracks.first?.id == newTrack.id)
        #expect(remainingTracks.first?.isActive == true)

        #expect(try await subRepo.fetchCues(trackId: oldASRTrack.id).isEmpty)
        #expect(try await subRepo.fetchCues(trackId: oldExtTrack.id).isEmpty)

        let storedNewCues = try await subRepo.fetchCues(trackId: newTrack.id)
        #expect(storedNewCues.map(\.text) == ["New Line 1", "New Line 2"])
        #expect(storedNewCues.map(\.seq) == [1, 2])

        let fetchedSummary = try await analysisRepo.fetchLatestSummary(videoId: video.id)
        #expect(fetchedSummary?.overviewMarkdown == "Summary kept")
        #expect(fetchedSummary?.trackId == nil)
    }

    @Test("Soft-remove hides video from library queries while preserving subtitles, chapters, and summaries")
    func softRemovePreservesChildDataAndRestoresCleanly() async throws {
        let db = try AppDatabase.inMemory()
        let videoRepo = GRDBVideoRepository(database: db)
        let subRepo = GRDBSubtitleRepository(database: db)
        let analysisRepo = GRDBAnalysisRepository(database: db)
        let badgeRepo = GRDBLibraryBadgeRepository(database: db)

        let video = VideoItem(
            contentHash: "hash-soft-remove",
            filePath: "/tmp/soft.mp4",
            title: "Soft Remove",
            durationMs: 90_000,
            lastPositionMs: 12_000,
            lastPlayedAt: Date(timeIntervalSince1970: 3_000)
        )
        try await videoRepo.upsert(video)

        let track = SubtitleTrack(videoId: video.id, sourceType: .aiASR, language: "zh", label: "ASR", isActive: true)
        let cues = [
            SubtitleCue(trackId: track.id, seq: 1, startMs: 0, endMs: 2_000, text: "First cue"),
            SubtitleCue(trackId: track.id, seq: 2, startMs: 2_500, endMs: 4_000, text: "Second cue")
        ]
        try await subRepo.saveTrack(track, cues: cues)
        try await analysisRepo.saveSummary(VideoSummary(
            videoId: video.id,
            trackId: track.id,
            language: "zh",
            providerId: "ollama",
            modelName: "qwen2.5",
            overviewMarkdown: "Preserved summary"
        ))
        try await analysisRepo.upsertChapter(Chapter(
            videoId: video.id,
            source: .manual,
            seq: 1,
            title: "Preserved Chapter",
            startMs: 0,
            endMs: 10_000
        ))

        try await videoRepo.setRemoved(videoId: video.id, isRemoved: true)

        #expect(try await videoRepo.listAll().isEmpty)
        #expect(try await videoRepo.listRecent(limit: 10).isEmpty)
        #expect(try await badgeRepo.fetchAll().isEmpty)

        let hiddenById = try #require(try await videoRepo.fetch(id: video.id))
        let hiddenByHash = try #require(try await videoRepo.fetch(contentHash: "hash-soft-remove"))
        #expect(hiddenById.isRemoved == true)
        #expect(hiddenByHash.isRemoved == true)

        #expect(try await subRepo.fetchTracks(videoId: video.id).count == 1)
        #expect(try await subRepo.fetchCues(trackId: track.id).map(\.text) == ["First cue", "Second cue"])
        #expect(try await analysisRepo.fetchLatestSummary(videoId: video.id)?.overviewMarkdown == "Preserved summary")
        #expect(try await analysisRepo.fetchChapters(videoId: video.id).map(\.title) == ["Preserved Chapter"])

        try await videoRepo.setRemoved(videoId: video.id, isRemoved: false)

        #expect(try await videoRepo.listAll().map(\.id) == [video.id])
        #expect(try await videoRepo.listRecent(limit: 10).map(\.id) == [video.id])
        let badges = try await badgeRepo.fetchAll()
        #expect(badges[video.id]?.hasSubtitles == true)
        #expect(badges[video.id]?.hasSummary == true)
        #expect(badges[video.id]?.chapters.map(\.title) == ["Preserved Chapter"])
    }

    @Test("ReferenceMaterialRepository upserts, deduplicates by sourceLocation, deletes, and cascades on video delete; batch subtitle update preserves timestamps")
    func referenceMaterialAndBatchSubtitleUpdates() async throws {
        let db = try AppDatabase.inMemory()
        let videoRepo = GRDBVideoRepository(database: db)
        let subRepo = GRDBSubtitleRepository(database: db)
        let refRepo = GRDBReferenceMaterialRepository(database: db)

        let video = VideoItem(contentHash: "ref-hash", filePath: "/tmp/ref.mp4", title: "Ref Video")
        try await videoRepo.upsert(video)

        let first = ReferenceMaterial(
            videoId: video.id,
            kind: .markdown,
            title: "Notes v1",
            sourceLocation: "/tmp/notes.md",
            extractedText: "Initial text"
        )
        try await refRepo.upsert(first)
        #expect(try await refRepo.fetch(videoId: video.id).count == 1)

        // Upserting another ReferenceMaterial with the same (videoId, sourceLocation) updates instead of duplicating.
        let duplicateLocation = ReferenceMaterial(
            videoId: video.id,
            kind: .markdown,
            title: "Notes v2",
            sourceLocation: "/tmp/notes.md",
            extractedText: "Updated text"
        )
        try await refRepo.upsert(duplicateLocation)

        let webpage = ReferenceMaterial(
            videoId: video.id,
            kind: .webpage,
            title: "Docs",
            sourceLocation: "https://example.com/docs",
            extractedText: "Web body"
        )
        try await refRepo.upsert(webpage)

        let storedRefs = try await refRepo.fetch(videoId: video.id)
        #expect(storedRefs.count == 2)
        #expect(storedRefs.first { $0.sourceLocation == "/tmp/notes.md" }?.title == "Notes v2")
        #expect(storedRefs.first { $0.sourceLocation == "/tmp/notes.md" }?.extractedText == "Updated text")

        try await refRepo.delete(id: webpage.id)
        #expect(try await refRepo.fetch(videoId: video.id).count == 1)

        // Batch cue update edits only target cues and preserves timestamps.
        let track = SubtitleTrack(videoId: video.id, sourceType: .aiASR, language: "en", label: "ASR", isActive: true)
        let cues = [
            SubtitleCue(trackId: track.id, seq: 1, startMs: 1_000, endMs: 2_000, text: "Helo world"),
            SubtitleCue(trackId: track.id, seq: 2, startMs: 2_500, endMs: 4_000, text: "Keep unchanged")
        ]
        try await subRepo.saveTrack(track, cues: cues)
        let persistedCues = try await subRepo.fetchCues(trackId: track.id)
        let firstCueId = try #require(persistedCues[0].id)

        try await subRepo.updateCuesText([(cueId: firstCueId, text: "Hello world")])
        let reloadedCues = try await subRepo.fetchCues(trackId: track.id)
        #expect(reloadedCues[0].text == "Hello world")
        #expect(reloadedCues[0].isEdited == true)
        #expect(reloadedCues[0].startMs == 1_000 && reloadedCues[0].endMs == 2_000)
        #expect(reloadedCues[1].text == "Keep unchanged")
        #expect(reloadedCues[1].isEdited == false)

        // Cascade delete when parent video is deleted.
        try await videoRepo.delete(id: video.id)
        #expect(try await refRepo.fetch(videoId: video.id).isEmpty)
    }
}
