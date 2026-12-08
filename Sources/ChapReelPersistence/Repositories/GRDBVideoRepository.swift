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
        var sanitized = video
        sanitized.playbackRate = PersistenceHelpers.sanitizePlaybackRate(video.playbackRate)
        sanitized.updatedAt = Date()
        let videoToSave = sanitized

        try await database.dbWriter.write { db in
            if try VideoItem.exists(db, key: videoToSave.id.uuidString) {
                try videoToSave.update(db)
            } else if let byHash = try VideoItem.filter(Column("content_hash") == videoToSave.contentHash).fetchOne(db) {
                let merged = VideoItem(
                    id: byHash.id,
                    contentHash: videoToSave.contentHash,
                    filePath: videoToSave.filePath,
                    bookmarkData: videoToSave.bookmarkData,
                    title: videoToSave.title,
                    durationMs: videoToSave.durationMs,
                    width: videoToSave.width,
                    height: videoToSave.height,
                    fileSize: videoToSave.fileSize,
                    thumbnailPath: videoToSave.thumbnailPath ?? byHash.thumbnailPath,
                    lastPositionMs: videoToSave.lastPositionMs,
                    playbackRate: videoToSave.playbackRate,
                    isFavorite: videoToSave.isFavorite,
                    isRemoved: videoToSave.isRemoved,
                    lastPlayedAt: videoToSave.lastPlayedAt ?? byHash.lastPlayedAt,
                    createdAt: (byHash.isRemoved && !videoToSave.isRemoved) ? videoToSave.createdAt : byHash.createdAt,
                    updatedAt: videoToSave.updatedAt
                )
                try merged.update(db)
            } else {
                try videoToSave.insert(db)
            }
        }
    }

    public func fetch(id: UUID) async throws -> VideoItem? {
        try await database.dbWriter.read { db in
            try VideoItem.fetchOne(db, key: id.uuidString)
        }
    }

    public func fetch(contentHash: String) async throws -> VideoItem? {
        try await database.dbWriter.read { db in
            try VideoItem.filter(Column("content_hash") == contentHash).fetchOne(db)
        }
    }

    public func listRecent(limit: Int) async throws -> [VideoItem] {
        let clamped = max(0, limit)
        guard clamped > 0 else { return [] }
        return try await listVideos(limit: clamped)
    }

    public func listAll() async throws -> [VideoItem] {
        try await listVideos(limit: nil)
    }

    private func listVideos(limit: Int?) async throws -> [VideoItem] {
        try await database.dbWriter.read { db in
            var query = VideoItem
                .filter(Column("is_removed") == false)
                .order(sql: "COALESCE(last_played_at, updated_at) DESC")
            if let limit {
                query = query.limit(limit)
            }
            return try query.fetchAll(db)
        }
    }

    public func setFavorite(videoId: UUID, isFavorite: Bool) async throws {
        try await database.dbWriter.write { db in
            try db.execute(
                sql: "UPDATE videos SET is_favorite = ?, updated_at = ? WHERE id = ?",
                arguments: [isFavorite, Date(), videoId.uuidString]
            )
        }
    }

    public func setRemoved(videoId: UUID, isRemoved: Bool) async throws {
        try await database.dbWriter.write { db in
            try db.execute(
                sql: "UPDATE videos SET is_removed = ?, updated_at = ? WHERE id = ?",
                arguments: [isRemoved, Date(), videoId.uuidString]
            )
        }
    }

    public func updateThumbnail(videoId: UUID, thumbnailPath: String?) async throws {
        try await database.dbWriter.write { db in
            try db.execute(
                sql: "UPDATE videos SET thumbnail_path = ?, updated_at = ? WHERE id = ?",
                arguments: [thumbnailPath, Date(), videoId.uuidString]
            )
        }
    }

    public func updatePlaybackProgress(
        videoId: UUID,
        positionMs: Int64,
        rate: Double,
        playedAt: Date
    ) async throws {
        let now = Date()
        let safeRate = PersistenceHelpers.sanitizePlaybackRate(rate)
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
                arguments: [max(0, positionMs), safeRate, playedAt, now, videoId.uuidString]
            )
        }
    }

    /// Synchronous progress flush used on application termination without main-thread async deadlock.
    public func updatePlaybackProgressSync(
        videoId: UUID,
        positionMs: Int64,
        rate: Double,
        playedAt: Date
    ) throws {
        let now = Date()
        let safeRate = PersistenceHelpers.sanitizePlaybackRate(rate)
        try database.dbWriter.write { db in
            try db.execute(
                sql: """
                    UPDATE videos
                    SET last_position_ms = ?,
                        playback_rate = ?,
                        last_played_at = ?,
                        updated_at = ?
                    WHERE id = ?
                    """,
                arguments: [max(0, positionMs), safeRate, playedAt, now, videoId.uuidString]
            )
        }
    }

    public func delete(id: UUID) async throws {
        try await database.dbWriter.write { db in
            _ = try VideoItem.deleteOne(db, key: id.uuidString)
        }
    }
}
