@testable import ChapReelCore
@testable import ChapReelPersistence
@testable import ChapReelPlayer
import Foundation
import Testing

@Suite("MediaImportService Tests")
struct MediaImportServiceTests {
    private func withTempDirectory(_ body: (URL) async throws -> Void) async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChapReelImportTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try await body(tempDir)
    }

    @Test("Import new video persists fingerprint and file size")
    func importNewVideoPersistsMetadata() async throws {
        try await withTempDirectory { tempDir in
            let db = try AppDatabase.inMemory()
            let repo = GRDBVideoRepository(database: db)
            let service = MediaImportService(videoRepository: repo)

            let fileURL = tempDir.appendingPathComponent("Swift Concurrency.mp4")
            try Data(repeating: 0x42, count: 65_536).write(to: fileURL)

            let imported = try await service.importVideo(url: fileURL)
            #expect(imported.title == "Swift Concurrency")
            #expect(imported.fileSize == 65_536)
            #expect(imported.contentHash.count == 64)

            let fetched = try await repo.fetch(id: imported.id)
            #expect(fetched?.contentHash == imported.contentHash)
            #expect(
                service.resolveURL(for: imported)?.resolvingSymlinksInPath().path
                    == fileURL.resolvingSymlinksInPath().path
            )
        }
    }

    @Test("Re-importing renamed copy preserves VideoItem ID and playback progress")
    func reimportRenamedCopyPreservesProgress() async throws {
        try await withTempDirectory { tempDir in
            let db = try AppDatabase.inMemory()
            let repo = GRDBVideoRepository(database: db)
            let service = MediaImportService(videoRepository: repo)

            let originalURL = tempDir.appendingPathComponent("lecture_01.mkv")
            try Data(repeating: 0x7A, count: 260_000).write(to: originalURL)

            let first = try await service.importVideo(url: originalURL)
            try await repo.updatePlaybackProgress(
                videoId: first.id,
                positionMs: 92_500,
                rate: 1.5,
                playedAt: Date()
            )

            let movedURL = tempDir.appendingPathComponent("lecture_01_renamed.mkv")
            try FileManager.default.moveItem(at: originalURL, to: movedURL)

            let second = try await service.importVideo(url: movedURL)
            #expect(second.id == first.id)
            #expect(second.lastPositionMs == 92_500)
            #expect(second.playbackRate == 1.5)
            #expect(second.filePath == movedURL.standardizedFileURL.path)
        }
    }

    @Test("Import folder discovers only supported video files in deterministic order")
    func importFolderFiltersNonVideoFiles() async throws {
        try await withTempDirectory { tempDir in
            let db = try AppDatabase.inMemory()
            let repo = GRDBVideoRepository(database: db)
            let service = MediaImportService(videoRepository: repo)

            let subDir = tempDir.appendingPathComponent("nested", isDirectory: true)
            try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

            let mp4 = tempDir.appendingPathComponent("01_intro.mp4")
            let mkv = tempDir.appendingPathComponent("02_deep_dive.mkv")
            let webm = subDir.appendingPathComponent("03_summary.webm")
            let srt = tempDir.appendingPathComponent("01_intro.srt")
            let txt = tempDir.appendingPathComponent("notes.txt")

            try Data("mp4".utf8).write(to: mp4)
            try Data("mkv".utf8).write(to: mkv)
            try Data("webm".utf8).write(to: webm)
            try Data("srt".utf8).write(to: srt)
            try Data("txt".utf8).write(to: txt)

            let imported = try await service.importURLs([tempDir])
            #expect(imported.map(\.title) == ["01_intro", "02_deep_dive", "03_summary"])
        }
    }

    @Test("Resume position resets near EOF and at zero")
    func resumePositionEdgeCases() {
        #expect(MediaFileTypes.resumePositionMs(lastPositionMs: 0, durationMs: 60_000) == 0)
        #expect(MediaFileTypes.resumePositionMs(lastPositionMs: 25_000, durationMs: 60_000) == 25_000)
        #expect(MediaFileTypes.resumePositionMs(lastPositionMs: 57_000, durationMs: 60_000) == 0)
        #expect(MediaFileTypes.resumePositionMs(lastPositionMs: 59_500, durationMs: 60_000) == 0)
        #expect(MediaFileTypes.resumePositionMs(lastPositionMs: 12_000, durationMs: 0) == 12_000)
    }

    @Test("Re-importing a soft-removed video restores it with existing subtitles, chapters, and summary")
    func reimportSoftRemovedVideoPreservesSubtitlesAndAnalysis() async throws {
        try await withTempDirectory { tempDir in
            let db = try AppDatabase.inMemory()
            let videoRepo = GRDBVideoRepository(database: db)
            let subRepo = GRDBSubtitleRepository(database: db)
            let analysisRepo = GRDBAnalysisRepository(database: db)
            let service = MediaImportService(videoRepository: videoRepo)

            let fileURL = tempDir.appendingPathComponent("talk_original.mp4")
            try Data((0..<131_072).map { UInt8($0 & 0xFF) }).write(to: fileURL)

            let imported = try await service.importVideo(url: fileURL)
            let track = SubtitleTrack(videoId: imported.id, sourceType: .aiASR, language: "en", label: "Whisper", isActive: true)
            let cues = [
                SubtitleCue(trackId: track.id, seq: 1, startMs: 0, endMs: 1_500, text: "Hello world"),
                SubtitleCue(trackId: track.id, seq: 2, startMs: 1_500, endMs: 3_000, text: "Still here")
            ]
            try await subRepo.saveTrack(track, cues: cues)
            try await analysisRepo.saveSummary(VideoSummary(
                videoId: imported.id,
                trackId: track.id,
                language: "zh",
                providerId: "ollama",
                modelName: "qwen2.5",
                overviewMarkdown: "Summary survives removal"
            ))
            try await analysisRepo.upsertChapter(Chapter(
                videoId: imported.id,
                source: .manual,
                seq: 1,
                title: "Key Section",
                startMs: 0,
                endMs: 3_000
            ))

            try await videoRepo.setRemoved(videoId: imported.id, isRemoved: true)
            #expect(try await videoRepo.listAll().isEmpty)

            // Re-import at original path.
            let restoredAtOriginal = try await service.importVideo(url: fileURL)
            #expect(restoredAtOriginal.id == imported.id)
            #expect(restoredAtOriginal.isRemoved == false)
            #expect(try await videoRepo.listAll().map(\.id) == [imported.id])
            #expect(try await subRepo.fetchTracks(videoId: restoredAtOriginal.id).count == 1)
            #expect(try await subRepo.fetchCues(trackId: track.id).map(\.text) == ["Hello world", "Still here"])
            #expect(try await analysisRepo.fetchLatestSummary(videoId: restoredAtOriginal.id)?.overviewMarkdown == "Summary survives removal")
            #expect(try await analysisRepo.fetchChapters(videoId: restoredAtOriginal.id).map(\.title) == ["Key Section"])

            // Remove again, rename file, and re-import.
            try await videoRepo.setRemoved(videoId: imported.id, isRemoved: true)
            let renamedURL = tempDir.appendingPathComponent("talk_reimported.mp4")
            try FileManager.default.moveItem(at: fileURL, to: renamedURL)

            let restoredRenamed = try await service.importVideo(url: renamedURL)
            #expect(restoredRenamed.id == imported.id)
            #expect(restoredRenamed.isRemoved == false)
            #expect(restoredRenamed.title == "talk_reimported")
            #expect(restoredRenamed.filePath == renamedURL.standardizedFileURL.path)
            #expect(try await subRepo.fetchCues(trackId: track.id).map(\.text) == ["Hello world", "Still here"])
        }
    }
}
