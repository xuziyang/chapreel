@testable import ChapReelCore
@testable import ChapReelPersistence
@testable import ChapReelPlayer
import Foundation
import Testing

private actor CountingThumbnailGenerator: ThumbnailGenerating {
    var generatedFor: [UUID] = []
    let outputDir: URL
    init(outputDir: URL) { self.outputDir = outputDir }
    func generateThumbnail(forVideoId videoId: UUID, videoURL: URL, durationMs: Int64) async throws -> String? {
        generatedFor.append(videoId)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        let url = outputDir.appendingPathComponent("\(videoId.uuidString).jpg")
        try Data("jpg".utf8).write(to: url)
        return url.path
    }
}

@Suite("ChapReelPlayer Properties & Invariants")
struct PlayerPropertyTests {

    @Test("INV-PLY-01/02: Import deduplicates symlinks, skips unchanged files incrementally, and repairs missing thumbnails")
    func importAndLibraryIncrementalInvariants() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ChapReelPlyProp-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        let folder = dir.appendingPathComponent("media", isDirectory: true)
        let thumbs = dir.appendingPathComponent("thumbs", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let realVideo = folder.appendingPathComponent("real.mp4")
        try Data(repeating: 0x11, count: 4096).write(to: realVideo)
        let symlinkVideo = folder.appendingPathComponent("link.mp4")
        try FileManager.default.createSymbolicLink(at: symlinkVideo, withDestinationURL: realVideo)
        let brokenSymlink = folder.appendingPathComponent("broken.mp4")
        try FileManager.default.createSymbolicLink(at: brokenSymlink, withDestinationURL: folder.appendingPathComponent("does_not_exist.mp4"))

        let db = try AppDatabase.inMemory()
        let fRepo = GRDBLibraryFolderRepository(database: db)
        let vRepo = GRDBVideoRepository(database: db)
        let importer = MediaImportService(videoRepository: vRepo)
        let thumbGen = CountingThumbnailGenerator(outputDir: thumbs)
        let library = MediaLibraryService(folderRepository: fRepo, videoRepository: vRepo, importService: importer, thumbnailGenerator: thumbGen)

        try await library.addFolder(url: folder)
        let snap1 = try await library.refresh()
        #expect(snap1.videos.count == 1) // symlink deduped & broken symlink skipped cleanly
        let videoId = snap1.videos[0].id
        #expect(await thumbGen.generatedFor.count == 1)

        // Delete thumbnail file from disk; refresh must regenerate missing thumbnail even when video metadata skipped hashing.
        let thumbPath = try #require(snap1.videos[0].thumbnailPath)
        try FileManager.default.removeItem(atPath: thumbPath)
        let snap2 = try await library.refresh()
        #expect(snap2.videos.count == 1)
        #expect(FileManager.default.fileExists(atPath: thumbPath))
        #expect(await thumbGen.generatedFor == [videoId, videoId])
    }

    @Test("INV-PLY-03/04: Thumbnail target time clamping and DirectoryWatcher rapid lifecycle stability")
    func thumbnailTargetAndWatcherLifecycle() throws {
        // Short, zero, non-finite, and huge durations must stay finite and non-negative within [0, duration].
        for dur in [-5.0, 0.0, 0.4, 1.0, 1.5, 100.0, .nan, .infinity, -.infinity] {
            let cap = VideoThumbnailGenerator.captureSeconds(for: dur)
            #expect(cap.isFinite && cap >= 0)
            if dur.isFinite && dur > 0 { #expect(cap <= dur) }
        }

        // Rapid start / stop / restart on DirectoryWatcher must not deadlock or crash.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ChapReelWatch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let watcher = DirectoryWatcher()
        for _ in 0..<20 {
            watcher.start(paths: [dir.path]) {}
            watcher.stop()
        }
    }
}
