import ChapReelCore
import Foundation
import GRDB

/// GRDB-backed persistence for video metadata and playback progress.
public final class GRDBVideoRepository: VideoRepository, Sendable {
    private let database: AppDatabase

    public init(database: AppDatabase) {
        self.database = database
    }

    public func upsert(_ video: VideoItem) async throws {
        var updatedVideo = video
        updatedVideo.updatedAt = Date()
        let record = VideoRecord(from: updatedVideo)
        try await database.dbWriter.write { db in
            // Use explicit exists/update/insert instead of REPLACE to preserve ON DELETE CASCADE children.
            if try VideoRecord.exists(db, key: record.id) {
                try record.update(db)
            } else {
                try record.insert(db)
            }
        }
    }

    public func fetch(id: UUID) async throws -> VideoItem? {
        try await database.dbWriter.read { db in
            try VideoRecord.fetchOne(db, key: id.uuidString)?.toDomain()
        }
    }

    public func fetch(contentHash: String) async throws -> VideoItem? {
        try await database.dbWriter.read { db in
            try VideoRecord
                .filter(Column("content_hash") == contentHash)
                .fetchOne(db)?
                .toDomain()
        }
    }

    public func listRecent(limit: Int) async throws -> [VideoItem] {
        try await database.dbWriter.read { db in
            let records = try VideoRecord
                .order(sql: "COALESCE(last_played_at, updated_at) DESC")
                .limit(limit)
                .fetchAll(db)
            return try records.map { try $0.toDomain() }
        }
    }

    public func updatePlaybackProgress(
        videoId: UUID,
        positionMs: Int64,
        rate: Double,
        playedAt: Date
    ) async throws {
        let now = Date()
        try await database.dbWriter.write { db in
            try db.execute(
                sql: """
                    UPDATE videos
                    SET last_position_ms = ?,
                        playback_rate = ?,
                        last_played_at = ?,
                        updated_at = ?
                    WHERE id = ?
                    """,
                arguments: [positionMs, rate, playedAt, now, videoId.uuidString]
            )
        }
    }

    public func delete(id: UUID) async throws {
        try await database.dbWriter.write { db in
            _ = try VideoRecord.deleteOne(db, key: id.uuidString)
        }
    }
}
