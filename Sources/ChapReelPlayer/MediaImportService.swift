import ChapReelCore
import Foundation

/// Errors thrown while importing local videos or resolving saved file references.
public enum MediaImportError: Error, Equatable, Sendable {
    case unreadableFile(String)
}

/// Imports local video files/folders, computes content fingerprints for cache reuse,
/// and manages macOS file bookmarks alongside the video repository.
public final class MediaImportService: Sendable {
    private let videoRepository: any VideoRepository

    public init(videoRepository: any VideoRepository) {
        self.videoRepository = videoRepository
    }

    /// Imports a single video file, reusing an existing database record if its
    /// content fingerprint already exists (e.g. after rename or move).
    public func importVideo(url: URL) async throws -> VideoItem {
        let standardizedURL = url.standardizedFileURL
        guard FileManager.default.isReadableFile(atPath: standardizedURL.path) else {
            throw MediaImportError.unreadableFile(standardizedURL.path)
        }

        let values = try standardizedURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        let fileSize = Int64(values.fileSize ?? 0)
        let contentHash = try FileFingerprint.compute(for: standardizedURL)
        let bookmarkData = try? standardizedURL.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )

        if var existing = try await videoRepository.fetch(contentHash: contentHash) {
            var needsUpdate = false
            if existing.filePath != standardizedURL.path {
                existing.filePath = standardizedURL.path
                needsUpdate = true
            }
            if let bookmarkData, existing.bookmarkData != bookmarkData {
                existing.bookmarkData = bookmarkData
                needsUpdate = true
            }
            if existing.fileSize != fileSize && fileSize > 0 {
                existing.fileSize = fileSize
                needsUpdate = true
            }
            if needsUpdate {
                try await videoRepository.upsert(existing)
            }
            return existing
        }

        let title = standardizedURL.deletingPathExtension().lastPathComponent
        let item = VideoItem(
            contentHash: contentHash,
            filePath: standardizedURL.path,
            bookmarkData: bookmarkData,
            title: title.isEmpty ? standardizedURL.lastPathComponent : title,
            fileSize: fileSize
        )
        try await videoRepository.upsert(item)
        return item
    }

    /// Expands mixed file and directory URLs recursively and imports all supported videos.
    public func importURLs(_ urls: [URL]) async throws -> [VideoItem] {
        var discoveredFiles: [URL] = []
        var seenPaths: Set<String> = []

        for rawURL in urls {
            let url = rawURL.standardizedFileURL
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                continue
            }

            if isDirectory.boolValue {
                if let enumerator = FileManager.default.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants]
                ) {
                    while let nextURL = enumerator.nextObject() as? URL {
                        let standardized = nextURL.standardizedFileURL
                        if MediaFileTypes.isVideoFile(standardized),
                           seenPaths.insert(standardized.path).inserted {
                            discoveredFiles.append(standardized)
                        }
                    }
                }
            } else if MediaFileTypes.isVideoFile(url),
                      seenPaths.insert(url.path).inserted {
                discoveredFiles.append(url)
            }
        }

        discoveredFiles.sort {
            $0.path.localizedStandardCompare($1.path) == .orderedAscending
        }

        var imported: [VideoItem] = []
        imported.reserveCapacity(discoveredFiles.count)
        for fileURL in discoveredFiles {
            imported.append(try await importVideo(url: fileURL))
        }
        return imported
    }

    /// Resolves a playable local file URL from saved bookmark data or stored path.
    public func resolveURL(for video: VideoItem) -> URL? {
        if let bookmarkData = video.bookmarkData {
            var isStale = false
            if let resolved = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: [.withoutUI],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ), FileManager.default.fileExists(atPath: resolved.path) {
                return resolved
            }
        }

        let fallbackURL = URL(fileURLWithPath: video.filePath)
        if FileManager.default.fileExists(atPath: fallbackURL.path) {
            return fallbackURL
        }
        return nil
    }
}
