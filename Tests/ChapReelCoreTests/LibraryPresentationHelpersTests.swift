@testable import ChapReelCore
import Foundation
import Testing

@Suite("LibraryPresentationHelpers Tests")
struct LibraryPresentationHelpersTests {
    private func makeVideo(
        title: String,
        durationMs: Int64 = 1_000_000,
        lastPositionMs: Int64 = 0,
        lastPlayedAt: Date? = nil,
        createdAt: Date = Date(timeIntervalSince1970: 1_000),
        updatedAt: Date = Date(timeIntervalSince1970: 1_000)
    ) -> VideoItem {
        VideoItem(
            contentHash: UUID().uuidString,
            filePath: "/tmp/\(title).mp4",
            title: title,
            durationMs: durationMs,
            lastPositionMs: lastPositionMs,
            lastPlayedAt: lastPlayedAt,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }

    @Test("Watch status distinguishes unwatched, in-progress, and completed videos")
    func watchStatusClassification() {
        let unwatched = makeVideo(title: "Unwatched", durationMs: 600_000, lastPositionMs: 0, lastPlayedAt: nil)
        let inProgress = makeVideo(title: "InProgress", durationMs: 600_000, lastPositionMs: 120_000, lastPlayedAt: Date())
        let completed = makeVideo(title: "Completed", durationMs: 600_000, lastPositionMs: 580_000, lastPlayedAt: Date())
        let zeroDuration = makeVideo(title: "Unknown", durationMs: 0, lastPositionMs: 0, lastPlayedAt: nil)

        #expect(VideoWatchStatus.isUnwatched(unwatched))
        #expect(!VideoWatchStatus.isInProgress(unwatched))
        #expect(!VideoWatchStatus.isCompleted(unwatched))

        #expect(!VideoWatchStatus.isUnwatched(inProgress))
        #expect(VideoWatchStatus.isInProgress(inProgress))
        #expect(!VideoWatchStatus.isCompleted(inProgress))
        #expect(VideoWatchStatus.remainingDurationMs(for: inProgress) == 480_000)

        #expect(!VideoWatchStatus.isUnwatched(completed))
        #expect(!VideoWatchStatus.isInProgress(completed))
        #expect(VideoWatchStatus.isCompleted(completed))

        #expect(VideoWatchStatus.progressFraction(for: zeroDuration) == 0)
        #expect(VideoWatchStatus.remainingDurationMs(for: zeroDuration) == 0)
    }

    @Test("Remaining duration formatting covers hours, minutes, seconds, and zero")
    func remainingDurationFormatting() {
        #expect(VideoWatchStatus.formatRemainingDuration(0) == "")
        #expect(VideoWatchStatus.formatRemainingDuration(-1_000) == "")
        #expect(VideoWatchStatus.formatRemainingDuration(45_000) == "剩余 45 秒")
        #expect(VideoWatchStatus.formatRemainingDuration(31 * 60 * 1_000) == "剩余 31 分钟")
        #expect(VideoWatchStatus.formatRemainingDuration(2 * 3_600_000) == "剩余 2 小时")
        #expect(VideoWatchStatus.formatRemainingDuration((2 * 3_600 + 38 * 60) * 1_000) == "剩余 2 小时 38 分钟")
    }

    @Test("Current chapter lookup finds exact range and falls back to latest started chapter")
    func currentChapterLookup() {
        let videoId = UUID()
        let chapters = [
            Chapter(videoId: videoId, seq: 2, title: "Second", startMs: 100_000, endMs: 200_000),
            Chapter(videoId: videoId, seq: 1, title: "First", startMs: 0, endMs: 100_000),
            Chapter(videoId: videoId, seq: 3, title: "Third", startMs: 200_000, endMs: 300_000)
        ]

        #expect(VideoWatchStatus.currentChapter(for: 50_000, in: chapters)?.title == "First")
        #expect(VideoWatchStatus.currentChapter(for: 100_000, in: chapters)?.title == "Second")
        #expect(VideoWatchStatus.currentChapter(for: 350_000, in: chapters)?.title == "Third")
        #expect(VideoWatchStatus.currentChapter(for: 50_000, in: []) == nil)
    }

    @Test("HomeSections handles empty, single-unwatched, single-in-progress, and multi-video libraries")
    func homeSectionsBuilding() {
        #expect(HomeSections.build(from: []).isEmpty)

        let singleUnwatched = makeVideo(title: "SingleNew")
        let singleUnwatchedHome = HomeSections.build(from: [singleUnwatched])
        #expect(singleUnwatchedHome.continueWatching.isEmpty)
        #expect(singleUnwatchedHome.recentlyImported.map(\.id) == [singleUnwatched.id])
        #expect(singleUnwatchedHome.recentlyPlayed.isEmpty)

        let singleInProgress = makeVideo(
            title: "SingleWatching",
            durationMs: 1_000_000,
            lastPositionMs: 250_000,
            lastPlayedAt: Date(timeIntervalSince1970: 5_000)
        )
        let singleWatchingHome = HomeSections.build(from: [singleInProgress])
        #expect(singleWatchingHome.continueWatching.map(\.id) == [singleInProgress.id])
        #expect(singleWatchingHome.recentlyImported.isEmpty)
        #expect(singleWatchingHome.recentlyPlayed.isEmpty)

        let t1 = Date(timeIntervalSince1970: 1_000)
        let t2 = Date(timeIntervalSince1970: 2_000)
        let t3 = Date(timeIntervalSince1970: 3_000)
        let watching = makeVideo(title: "Watching", durationMs: 1_000_000, lastPositionMs: 200_000, lastPlayedAt: t3, createdAt: t1)
        let completed = makeVideo(title: "Completed", durationMs: 1_000_000, lastPositionMs: 980_000, lastPlayedAt: t2, createdAt: t2)
        let fresh = makeVideo(title: "Fresh", durationMs: 1_000_000, lastPositionMs: 0, lastPlayedAt: nil, createdAt: t3)

        let multi = HomeSections.build(from: [watching, completed, fresh])
        #expect(multi.continueWatching.map(\.id) == [watching.id])
        #expect(multi.recentlyPlayed.map(\.id) == [completed.id])
        #expect(multi.recentlyImported.map(\.id) == [fresh.id, completed.id, watching.id])
    }
}
