import ChapReelCore
import Foundation
import GRDB

/// GRDB-backed persistence for AI video summaries and chapters.
public final class GRDBAnalysisRepository: AnalysisRepository, Sendable {
    private let database: AppDatabase

    public init(database: AppDatabase) {
        self.database = database
    }

    public func saveSummary(_ summary: VideoSummary) async throws {
        let record = try VideoSummaryRecord(from: summary)
        try await database.dbWriter.write { db in
            if try VideoSummaryRecord.exists(db, key: record.id) {
                try record.update(db)
            } else {
                try record.insert(db)
            }
        }
    }

    public func fetchLatestSummary(videoId: UUID) async throws -> VideoSummary? {
        try await database.dbWriter.read { db in
            try VideoSummaryRecord
                .filter(Column("video_id") == videoId.uuidString)
                .order(Column("created_at").desc)
                .fetchOne(db)?
                .toDomain()
        }
    }

    public func replaceChapters(videoId: UUID, source: ChapterSource, chapters: [Chapter]) async throws {
        let seqs = PersistenceHelpers.normalizedSeqs(chapters)
        let videoIdStr = videoId.uuidString

        try await database.dbWriter.write { db in
            try db.execute(
                sql: "DELETE FROM chapters WHERE video_id = ? AND source = ?",
                arguments: [videoIdStr, source.rawValue]
            )

            let stmt = try db.cachedStatement(sql: """
                INSERT INTO chapters (id, video_id, source, seq, title, summary, start_ms, end_ms, is_edited)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    video_id = excluded.video_id,
                    source = excluded.source,
                    seq = excluded.seq,
                    title = excluded.title,
                    summary = excluded.summary,
                    start_ms = excluded.start_ms,
                    end_ms = excluded.end_ms,
                    is_edited = excluded.is_edited
                """)
            for (index, chapter) in chapters.enumerated() {
                try stmt.execute(arguments: [
                    chapter.id.uuidString,
                    videoIdStr,
                    source.rawValue,
                    seqs[index],
                    chapter.title,
                    chapter.summary,
                    chapter.startMs,
                    max(chapter.startMs, chapter.endMs),
                    chapter.isEdited
                ])
            }
        }
    }

    public func fetchChapters(videoId: UUID) async throws -> [Chapter] {
        try await database.dbWriter.read { db in
            try Chapter
                .filter(Column("video_id") == videoId.uuidString)
                .order(Column("start_ms").asc, Column("seq").asc)
                .fetchAll(db)
        }
    }

    public func upsertChapter(_ chapter: Chapter) async throws {
        var sanitized = chapter
        if sanitized.seq <= 0 { sanitized.seq = 1 }
        sanitized.endMs = max(sanitized.startMs, sanitized.endMs)
        let chapterToSave = sanitized
        try await database.dbWriter.write { db in
            if try Chapter.exists(db, key: chapterToSave.id.uuidString) {
                try chapterToSave.update(db)
            } else {
                try chapterToSave.insert(db)
            }
        }
    }

    public func deleteChapter(id: UUID) async throws {
        try await database.dbWriter.write { db in
            _ = try Chapter.deleteOne(db, key: id.uuidString)
        }
    }
}
