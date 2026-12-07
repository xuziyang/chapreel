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
        let records = chapters.enumerated().map { index, chapter -> ChapterRecord in
            var normalized = chapter
            normalized.videoId = videoId
            normalized.source = source
            if normalized.seq <= 0 {
                normalized.seq = index + 1
            }
            return ChapterRecord(from: normalized)
        }

        try await database.dbWriter.write { db in
            try db.execute(
                sql: "DELETE FROM chapters WHERE video_id = ? AND source = ?",
                arguments: [videoId.uuidString, source.rawValue]
            )
            for record in records {
                try record.insert(db)
            }
        }
    }

    public func fetchChapters(videoId: UUID) async throws -> [Chapter] {
        try await database.dbWriter.read { db in
            let records = try ChapterRecord
                .filter(Column("video_id") == videoId.uuidString)
                .order(Column("start_ms").asc, Column("seq").asc)
                .fetchAll(db)
            return try records.map { try $0.toDomain() }
        }
    }

    public func upsertChapter(_ chapter: Chapter) async throws {
        let record = ChapterRecord(from: chapter)
        try await database.dbWriter.write { db in
            if try ChapterRecord.exists(db, key: record.id) {
                try record.update(db)
            } else {
                try record.insert(db)
            }
        }
    }

    public func deleteChapter(id: UUID) async throws {
        try await database.dbWriter.write { db in
            _ = try ChapterRecord.deleteOne(db, key: id.uuidString)
        }
    }
}
