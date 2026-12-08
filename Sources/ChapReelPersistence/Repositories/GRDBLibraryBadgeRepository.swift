import ChapReelCore
import Foundation
import GRDB

/// Batched AI badge summary for a library video loaded in a single SQLite read transaction.
public struct LibraryVideoBadgeSnapshot: Equatable, Sendable {
    public var hasSubtitles: Bool
    public var chapters: [Chapter]
    public var hasSummary: Bool
    public var latestFailedJob: AIJob?

    public init(
        hasSubtitles: Bool = false,
        chapters: [Chapter] = [],
        hasSummary: Bool = false,
        latestFailedJob: AIJob? = nil
    ) {
        self.hasSubtitles = hasSubtitles
        self.chapters = chapters
        self.hasSummary = hasSummary
        self.latestFailedJob = latestFailedJob
    }
}

/// Fetches per-video AI metadata across the whole library in one SQLite read transaction
/// instead of 4N serial per-video queries.
public final class GRDBLibraryBadgeRepository: Sendable {
    private let database: AppDatabase

    public init(database: AppDatabase) {
        self.database = database
    }

    public func fetchAll() async throws -> [UUID: LibraryVideoBadgeSnapshot] {
        try await database.dbWriter.read { db in
            var result: [UUID: LibraryVideoBadgeSnapshot] = [:]

            let subtitleVideoIDs = try String.fetchAll(
                db,
                sql: "SELECT DISTINCT st.video_id FROM subtitle_tracks st INNER JOIN videos v ON v.id = st.video_id WHERE v.is_removed = 0"
            )
            for rawId in subtitleVideoIDs {
                if let uuid = UUID(uuidString: rawId) {
                    result[uuid, default: LibraryVideoBadgeSnapshot()].hasSubtitles = true
                }
            }

            let summaryVideoIDs = try String.fetchAll(
                db,
                sql: "SELECT DISTINCT vs.video_id FROM video_summaries vs INNER JOIN videos v ON v.id = vs.video_id WHERE v.is_removed = 0"
            )
            for rawId in summaryVideoIDs {
                if let uuid = UUID(uuidString: rawId) {
                    result[uuid, default: LibraryVideoBadgeSnapshot()].hasSummary = true
                }
            }

            let chapters = try Chapter.fetchAll(
                db,
                sql: "SELECT c.* FROM chapters c INNER JOIN videos v ON v.id = c.video_id WHERE v.is_removed = 0 ORDER BY c.start_ms ASC, c.seq ASC"
            )
            for chapter in chapters {
                result[chapter.videoId, default: LibraryVideoBadgeSnapshot()].chapters.append(chapter)
            }

            let jobs = try AIJobRecord.fetchAll(
                db,
                sql: "SELECT j.* FROM ai_jobs j INNER JOIN videos v ON v.id = j.video_id WHERE v.is_removed = 0 AND j.job_type = 'asr' ORDER BY j.created_at DESC"
            )
            var resolvedByVideo: [UUID: Set<AIJobType>] = [:]
            for record in jobs {
                guard let job = try? record.toDomain() else { continue }
                if result[job.videoId]?.latestFailedJob != nil { continue }
                switch job.status {
                case .completed, .running, .queued:
                    resolvedByVideo[job.videoId, default: []].insert(job.jobType)
                case .failed:
                    if resolvedByVideo[job.videoId]?.contains(job.jobType) != true {
                        result[job.videoId, default: LibraryVideoBadgeSnapshot()].latestFailedJob = job
                    }
                case .cancelled:
                    break
                }
            }

            return result
        }
    }

    public func fetch(videoId: UUID) async throws -> LibraryVideoBadgeSnapshot {
        let idStr = videoId.uuidString
        return try await database.dbWriter.read { db in
            let hasSubs = try Int.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM subtitle_tracks WHERE video_id = ?)", arguments: [idStr]) == 1
            let hasSummary = try Int.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM video_summaries WHERE video_id = ?)", arguments: [idStr]) == 1
            let chapters = try Chapter
                .filter(Column("video_id") == idStr)
                .order(Column("start_ms").asc, Column("seq").asc)
                .fetchAll(db)
            let jobs = try AIJobRecord
                .filter(Column("video_id") == idStr && Column("job_type") == AIJobType.asr.rawValue)
                .order(Column("created_at").desc)
                .fetchAll(db)

            var resolved: Set<AIJobType> = []
            var failedJob: AIJob?
            for record in jobs {
                guard let job = try? record.toDomain() else { continue }
                switch job.status {
                case .completed, .running, .queued:
                    resolved.insert(job.jobType)
                case .failed:
                    if !resolved.contains(job.jobType) {
                        failedJob = job
                    }
                case .cancelled:
                    break
                }
                if failedJob != nil { break }
            }

            return LibraryVideoBadgeSnapshot(
                hasSubtitles: hasSubs,
                chapters: chapters,
                hasSummary: hasSummary,
                latestFailedJob: failedJob
            )
        }
    }
}
