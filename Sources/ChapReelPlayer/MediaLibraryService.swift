import ChapReelCore
import Foundation

/// Result of a library scan: the configured roots plus every known video.
public struct LibrarySnapshot: Sendable {
    public var folders: [LibraryFolder]
    public var videos: [VideoItem]

    public init(folders: [LibraryFolder], videos: [VideoItem]) {
        self.folders = folders
        self.videos = videos
    }
}

/// Scans watched folders into the video library, fills in missing cover
/// thumbnails, and manages the persisted folder list.
public actor MediaLibraryService {
    private let folderRepository: any LibraryFolderRepository
    private let videoRepository: any VideoRepository
    private let importService: MediaImportService
    private let thumbnailGenerator: any ThumbnailGenerating

    public init(
        folderRepository: any LibraryFolderRepository,
        videoRepository: any VideoRepository,
        importService: MediaImportService,
        thumbnailGenerator: any ThumbnailGenerating
    ) {
        self.folderRepository = folderRepository
        self.videoRepository = videoRepository
        self.importService = importService
        self.thumbnailGenerator = thumbnailGenerator
    }

    public func folders() async throws -> [LibraryFolder] {
        try await folderRepository.list()
    }

    @discardableResult
    public func addFolder(url: URL) async throws -> LibraryFolder {
        let canonical = url.resolvingSymlinksInPath().standardizedFileURL
        let bookmarkData = try? canonical.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        let folder = LibraryFolder(path: canonical.path, bookmarkData: bookmarkData)
        try await folderRepository.add(folder)
        if let stored = try await folderRepository.list().first(where: { $0.path == canonical.path }) {
            return stored
        }
        return folder
    }

    public func removeFolder(id: UUID) async throws {
        try await folderRepository.remove(id: id)
    }

    /// Imports every video under the watched folders, generates missing thumbnails,
    /// and returns the refreshed library snapshot.
    public func refresh(restoringFolderId: UUID? = nil) async throws -> LibrarySnapshot {
        let folders = try await folderRepository.list()
        let initialVideos = try await videoRepository.listAll()
        var existingByResolvedPath: [String: VideoItem] = [:]
        existingByResolvedPath.reserveCapacity(initialVideos.count)
        for video in initialVideos {
            let resolved = URL(fileURLWithPath: video.filePath).resolvingSymlinksInPath().standardizedFileURL.path
            existingByResolvedPath[resolved] = video
        }

        for folder in folders {
            guard let url = MediaImportService.resolveLocalURL(bookmarkData: folder.bookmarkData, fallbackPath: folder.path) else {
                continue
            }
            let imported = (try? await importService.importURLs(
                [url],
                skipUnreadable: true,
                existingByResolvedPath: existingByResolvedPath,
                restoreRemoved: folder.id == restoringFolderId
            )) ?? []
            for item in imported {
                let resolved = URL(fileURLWithPath: item.filePath).resolvingSymlinksInPath().standardizedFileURL.path
                existingByResolvedPath[resolved] = item
            }
            try? await folderRepository.markScanned(id: folder.id, at: Date())
        }

        var videos = try await videoRepository.listAll()
        let missingTargets: [(index: Int, video: VideoItem, url: URL)] = videos.indices.compactMap { idx in
            let video = videos[idx]
            let needsThumbnail: Bool = if let thumb = video.thumbnailPath {
                !thumb.hasPrefix("/tmp/thumbs/") && !FileManager.default.fileExists(atPath: thumb)
            } else {
                true
            }
            guard needsThumbnail, let fileURL = importService.resolveURL(for: video) else { return nil }
            return (idx, video, fileURL)
        }

        if !missingTargets.isEmpty {
            let generator = self.thumbnailGenerator
            let generated = await withTaskGroup(of: (Int, UUID, String?).self, returning: [(Int, UUID, String?)].self) { group in
                var iterator = missingTargets.makeIterator()
                for _ in 0..<4 {
                    guard let next = iterator.next() else { break }
                    group.addTask {
                        let path = try? await generator.generateThumbnail(forVideoId: next.video.id, videoURL: next.url, durationMs: next.video.durationMs)
                        return (next.index, next.video.id, path)
                    }
                }
                var results: [(Int, UUID, String?)] = []
                while let item = await group.next() {
                    results.append(item)
                    if let next = iterator.next() {
                        group.addTask {
                            let path = try? await generator.generateThumbnail(forVideoId: next.video.id, videoURL: next.url, durationMs: next.video.durationMs)
                            return (next.index, next.video.id, path)
                        }
                    }
                }
                return results
            }

            for (idx, videoId, path) in generated {
                guard let path else { continue }
                videos[idx].thumbnailPath = path
                try? await videoRepository.updateThumbnail(videoId: videoId, thumbnailPath: path)
            }
        }

        return LibrarySnapshot(folders: try await folderRepository.list(), videos: videos)
    }
}
