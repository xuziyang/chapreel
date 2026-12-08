import ChapReelCore
import Foundation

/// Errors thrown while importing local videos or resolving saved file references.
public enum MediaImportError: Error, Equatable, Sendable { case unreadableFile(String) }

/// Imports local video files/folders, computes fingerprints, and manages macOS file bookmarks.
public final class MediaImportService: Sendable {
    private let videoRepository: any VideoRepository
    public init(videoRepository: any VideoRepository) { self.videoRepository = videoRepository }

    public func importVideo(url: URL) async throws -> VideoItem {
        guard let item = try await importVideoIfAllowed(url: url, restoreRemoved: true) else {
            throw MediaImportError.unreadableFile(url.standardizedFileURL.path)
        }
        return item
    }

    private func importVideoIfAllowed(url: URL, restoreRemoved: Bool) async throws -> VideoItem? {
        let standardizedURL = url.standardizedFileURL, resolvedURL = standardizedURL.resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: resolvedURL.path), FileManager.default.isReadableFile(atPath: resolvedURL.path) else {
            throw MediaImportError.unreadableFile(standardizedURL.path)
        }
        let values = try resolvedURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true else { throw MediaImportError.unreadableFile(standardizedURL.path) }
        let fileSize = Int64(values.fileSize ?? 0), contentHash = try FileFingerprint.compute(for: resolvedURL)
        let bookmarkData = try? standardizedURL.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)

        if var existing = try await videoRepository.fetch(contentHash: contentHash) {
            var changed = false
            if existing.isRemoved {
                guard restoreRemoved else { return nil }
                existing.isRemoved = false
                existing.createdAt = Date()
                if existing.filePath != standardizedURL.path {
                    let title = standardizedURL.deletingPathExtension().lastPathComponent
                    existing.title = title.isEmpty ? standardizedURL.lastPathComponent : title
                }
                changed = true
            }
            if existing.filePath != standardizedURL.path { existing.filePath = standardizedURL.path; changed = true }
            if let bookmarkData, existing.bookmarkData != bookmarkData { existing.bookmarkData = bookmarkData; changed = true }
            if existing.fileSize != fileSize && fileSize > 0 { existing.fileSize = fileSize; changed = true }
            if changed { try await videoRepository.upsert(existing) }
            return existing
        }
        let title = standardizedURL.deletingPathExtension().lastPathComponent
        let item = VideoItem(contentHash: contentHash, filePath: standardizedURL.path, bookmarkData: bookmarkData,
                             title: title.isEmpty ? standardizedURL.lastPathComponent : title, fileSize: fileSize)
        try await videoRepository.upsert(item)
        return item
    }

    public func importURLs(
        _ urls: [URL],
        skipUnreadable: Bool = false,
        existingByResolvedPath: [String: VideoItem] = [:],
        restoreRemoved: Bool = true
    ) async throws -> [VideoItem] {
        let start = ContinuousClock.now
        var discovered: [URL] = [], seen: Set<String> = []
        func consider(_ candidate: URL) {
            let std = candidate.standardizedFileURL
            if MediaFileTypes.isVideoFile(std), seen.insert(std.resolvingSymlinksInPath().path).inserted { discovered.append(std) }
        }
        for rawURL in urls {
            let url = rawURL.standardizedFileURL; var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue, let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
                while let next = e.nextObject() as? URL { consider(next) }
            } else { consider(url) }
        }
        discovered.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }

        var imported: [VideoItem] = []; imported.reserveCapacity(discovered.count)
        for fileURL in discovered {
            let resolvedURL = fileURL.resolvingSymlinksInPath()
            if let existing = existingByResolvedPath[resolvedURL.path],
               let values = try? resolvedURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
               Int64(values.fileSize ?? -1) == existing.fileSize, existing.fileSize > 0,
               let mtime = values.contentModificationDate, mtime <= existing.updatedAt {
                imported.append(existing); continue
            }
            if skipUnreadable {
                do {
                    if let item = try await importVideoIfAllowed(url: fileURL, restoreRemoved: restoreRemoved) {
                        imported.append(item)
                    }
                } catch {
                    AppLog.library.warning("Skipped unreadable video \(fileURL.lastPathComponent): \(AppLog.truncate(error.localizedDescription))")
                }
            } else if let item = try await importVideoIfAllowed(url: fileURL, restoreRemoved: restoreRemoved) {
                imported.append(item)
            }
        }
        AppLog.library.info("Imported URLs: inputs=\(urls.count) discovered=\(discovered.count) imported=\(imported.count) elapsedMs=\(AppLog.elapsedMs(since: start))")
        return imported
    }

    public func resolveURL(for video: VideoItem) -> URL? { Self.resolveLocalURL(bookmarkData: video.bookmarkData, fallbackPath: video.filePath) }

    static func resolveLocalURL(bookmarkData: Data?, fallbackPath: String) -> URL? {
        if let bookmarkData {
            var isStale = false
            if let resolved = try? URL(resolvingBookmarkData: bookmarkData, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &isStale),
               FileManager.default.fileExists(atPath: resolved.path) { return resolved }
            AppLog.library.debug("Bookmark resolution failed or missing for \(URL(fileURLWithPath: fallbackPath).lastPathComponent); falling back to path")
        }
        let fallback = URL(fileURLWithPath: fallbackPath)
        if FileManager.default.fileExists(atPath: fallback.path) {
            return fallback
        }
        AppLog.library.warning("Local media file missing at path: \(fallback.lastPathComponent)")
        return nil
    }
}
