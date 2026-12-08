@testable import ChapReelCore
@testable import ChapReelPersistence
@testable import ChapReelPlayer
import Foundation
import Testing

@Suite("MediaLibraryService Tests")
struct MediaLibraryServiceTests {
    private func withTempDirectory(_ body: (URL) async throws -> Void) async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChapReelLibraryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try await body(tempDir)
    }

    private struct StubThumbnailGenerator: ThumbnailGenerating {
        func generateThumbnail(
            forVideoId videoId: UUID,
            videoURL: URL,
            durationMs: Int64
        ) async throws -> String? {
            "/tmp/thumbs/\(videoId.uuidString).jpg"
        }
    }

    @Test("Adding a folder scans its videos and fills missing thumbnails")
    func addFolderScansAndGeneratesThumbnails() async throws {
        try await withTempDirectory { tempDir in
            let db = try AppDatabase.inMemory()
            let folderRepo = GRDBLibraryFolderRepository(database: db)
            let videoRepo = GRDBVideoRepository(database: db)
            let importService = MediaImportService(videoRepository: videoRepo)
            let service = MediaLibraryService(
                folderRepository: folderRepo,
                videoRepository: videoRepo,
                importService: importService,
                thumbnailGenerator: StubThumbnailGenerator()
            )

            try Data("a".utf8).write(to: tempDir.appendingPathComponent("01_intro.mp4"))
            try Data("b".utf8).write(to: tempDir.appendingPathComponent("02_deep.mkv"))
            try Data("c".utf8).write(to: tempDir.appendingPathComponent("notes.txt"))

            let folder = try await service.addFolder(url: tempDir)
            let snapshot = try await service.refresh()

            #expect(snapshot.folders.count == 1)
            #expect(snapshot.folders.first?.id == folder.id)
            #expect(snapshot.videos.count == 2)
            #expect(Set(snapshot.videos.map(\.title)) == ["01_intro", "02_deep"])
            #expect(snapshot.videos.allSatisfy { $0.thumbnailPath != nil })

            // A second refresh must not regenerate existing thumbnails.
            let regenerated = try await service.refresh()
            #expect(regenerated.videos.allSatisfy { $0.thumbnailPath?.hasSuffix(".jpg") == true })

            try await service.removeFolder(id: folder.id)
            #expect(try await service.folders().isEmpty)
        }
    }

    @Test("Soft-removed video stays hidden across library refreshes until explicitly re-imported")
    func softRemovedVideoSkippedOnRefreshAndRestoredOnExplicitReimport() async throws {
        try await withTempDirectory { tempDir in
            let db = try AppDatabase.inMemory()
            let folderRepo = GRDBLibraryFolderRepository(database: db)
            let videoRepo = GRDBVideoRepository(database: db)
            let subRepo = GRDBSubtitleRepository(database: db)
            let importService = MediaImportService(videoRepository: videoRepo)
            let service = MediaLibraryService(
                folderRepository: folderRepo,
                videoRepository: videoRepo,
                importService: importService,
                thumbnailGenerator: StubThumbnailGenerator()
            )

            let videoURL = tempDir.appendingPathComponent("lesson.mp4")
            let keptURL = tempDir.appendingPathComponent("kept.mp4")
            try Data("lesson-content".utf8).write(to: videoURL)
            try Data("kept-content".utf8).write(to: keptURL)

            let folder = try await service.addFolder(url: tempDir)
            let initial = try await service.refresh(restoringFolderId: folder.id)
            let lesson = try #require(initial.videos.first(where: { $0.title == "lesson" }))

            let track = SubtitleTrack(videoId: lesson.id, sourceType: .external, language: "zh", label: "lesson.srt", isActive: true)
            try await subRepo.saveTrack(track, cues: [
                SubtitleCue(trackId: track.id, seq: 1, startMs: 0, endMs: 1_000, text: "Preserved line")
            ])

            try await videoRepo.setRemoved(videoId: lesson.id, isRemoved: true)

            let afterRemoveRefresh = try await service.refresh()
            #expect(afterRemoveRefresh.videos.map(\.title) == ["kept"])
            #expect(try await subRepo.fetchCues(trackId: track.id).map(\.text) == ["Preserved line"])

            // Explicitly re-importing the file restores the removed record and its subtitles.
            let restored = try await importService.importVideo(url: videoURL)
            #expect(restored.id == lesson.id)
            #expect(restored.isRemoved == false)

            let afterExplicitImport = try await service.refresh()
            #expect(Set(afterExplicitImport.videos.map(\.title)) == ["kept", "lesson"])
            #expect(try await subRepo.fetchCues(trackId: track.id).map(\.text) == ["Preserved line"])

            // Soft-removing again and re-adding/restoring the folder also restores it with subtitles.
            try await videoRepo.setRemoved(videoId: lesson.id, isRemoved: true)
            let afterFolderRestore = try await service.refresh(restoringFolderId: folder.id)
            #expect(Set(afterFolderRestore.videos.map(\.title)) == ["kept", "lesson"])
            #expect(try await subRepo.fetchCues(trackId: track.id).map(\.text) == ["Preserved line"])
        }
    }
}
