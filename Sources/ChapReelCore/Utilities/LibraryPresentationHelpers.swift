import Foundation

/// Pure presentation helpers for computing watch progress, remaining duration,
/// active chapter lookup, and Home section grouping.
public enum VideoWatchStatus {
    /// Clamped playback progress fraction in `0...1`.
    public static func progressFraction(for video: VideoItem) -> Double {
        guard video.durationMs > 0 else { return 0 }
        return min(1.0, max(0.0, Double(video.lastPositionMs) / Double(video.durationMs)))
    }

    /// True once playback has reached at least 95% of a known duration.
    public static func isCompleted(_ video: VideoItem) -> Bool {
        video.durationMs > 0 && progressFraction(for: video) >= 0.95
    }

    /// True when playback has started and is not yet completed.
    public static func isInProgress(_ video: VideoItem) -> Bool {
        video.lastPositionMs > 0 && !isCompleted(video)
    }

    /// True when the video has never been played.
    public static func isUnwatched(_ video: VideoItem) -> Bool {
        video.lastPositionMs <= 0 && video.lastPlayedAt == nil
    }

    /// Remaining duration in milliseconds (`0` when duration is unknown or reached).
    public static func remainingDurationMs(for video: VideoItem) -> Int64 {
        guard video.durationMs > 0 else { return 0 }
        return max(0, video.durationMs - max(0, video.lastPositionMs))
    }

    /// Formats remaining playback duration in natural Chinese (e.g. "剩余 2 小时 38 分钟").
    public static func formatRemainingDuration(_ remainingMs: Int64) -> String {
        guard remainingMs > 0 else { return "" }
        let totalSeconds = remainingMs / 1_000
        guard totalSeconds > 0 else { return "剩余 1 秒" }

        let hours = totalSeconds / 3_600
        let minutes = (totalSeconds % 3_600) / 60
        let seconds = totalSeconds % 60

        if hours > 0 {
            return minutes > 0 ? "剩余 \(hours) 小时 \(minutes) 分钟" : "剩余 \(hours) 小时"
        }
        if minutes > 0 {
            return "剩余 \(minutes) 分钟"
        }
        return "剩余 \(max(1, seconds)) 秒"
    }

    /// Finds the chapter matching `positionMs` (`[startMs, endMs)`), falling back
    /// to the latest chapter that has already started, in a single O(C) pass.
    public static func currentChapter(for positionMs: Int64, in chapters: [Chapter]) -> Chapter? {
        var bestExact: Chapter?
        var bestFallback: Chapter?

        @inline(__always)
        func isLater(_ candidate: Chapter, than current: Chapter?) -> Bool {
            guard let current else { return true }
            if candidate.startMs != current.startMs { return candidate.startMs > current.startMs }
            return candidate.seq >= current.seq
        }

        for chapter in chapters {
            guard positionMs >= chapter.startMs else { continue }
            let upper = chapter.startMs < Int64.max ? max(chapter.startMs + 1, chapter.endMs) : chapter.endMs
            if positionMs < upper, isLater(chapter, than: bestExact) {
                bestExact = chapter
            }
            if isLater(chapter, than: bestFallback) {
                bestFallback = chapter
            }
        }
        return bestExact ?? bestFallback
    }
}

/// Dynamic sections displayed on the ChapReel Home view.
public struct HomeSections: Equatable, Sendable {
    public var continueWatching: [VideoItem]
    public var recentlyImported: [VideoItem]
    public var recentlyPlayed: [VideoItem]

    public init(
        continueWatching: [VideoItem] = [],
        recentlyImported: [VideoItem] = [],
        recentlyPlayed: [VideoItem] = []
    ) {
        self.continueWatching = continueWatching
        self.recentlyImported = recentlyImported
        self.recentlyPlayed = recentlyPlayed
    }

    public var isEmpty: Bool {
        continueWatching.isEmpty && recentlyImported.isEmpty && recentlyPlayed.isEmpty
    }

    /// Builds Home sections from real library videos, hiding duplicates between
    /// Continue Watching and Recently Played and avoiding redundant single-video duplication.
    public static func build(
        from videos: [VideoItem],
        continueWatchingLimit: Int = 6,
        recentlyImportedLimit: Int = 8,
        recentlyPlayedLimit: Int = 8
    ) -> HomeSections {
        guard !videos.isEmpty else { return HomeSections() }

        let allInProgress = videos
            .filter(VideoWatchStatus.isInProgress)
            .sorted { ($0.lastPlayedAt ?? $0.updatedAt) > ($1.lastPlayedAt ?? $1.updatedAt) }
        let continueWatching = Array(allInProgress.prefix(max(0, continueWatchingLimit)))
        let inProgressIDs = Set(allInProgress.map(\.id))

        let recentlyPlayed = Array(
            videos
                .filter { ($0.lastPlayedAt != nil || $0.lastPositionMs > 0) && !inProgressIDs.contains($0.id) }
                .sorted { ($0.lastPlayedAt ?? $0.updatedAt) > ($1.lastPlayedAt ?? $1.updatedAt) }
                .prefix(max(0, recentlyPlayedLimit))
        )

        let recentlyImported: [VideoItem]
        if videos.count == 1 && (!continueWatching.isEmpty || !recentlyPlayed.isEmpty) {
            recentlyImported = []
        } else {
            recentlyImported = Array(
                videos
                    .sorted { $0.createdAt > $1.createdAt }
                    .prefix(max(0, recentlyImportedLimit))
            )
        }

        return HomeSections(
            continueWatching: continueWatching,
            recentlyImported: recentlyImported,
            recentlyPlayed: recentlyPlayed
        )
    }
}
