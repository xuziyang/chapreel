import ChapReelCore
import Foundation
import GRDB

/// GRDB-backed persistence for subtitle tracks and timed cues.
public final class GRDBSubtitleRepository: SubtitleRepository, Sendable {
    private let database: AppDatabase

    public init(database: AppDatabase) {
        self.database = database
    }

    public func saveTrack(_ track: SubtitleTrack, cues: [SubtitleCue]) async throws {
        let trackRecord = SubtitleTrackRecord(from: track)
        let cueRecords = cues.enumerated().map { index, cue -> SubtitleCueRecord in
            var normalized = cue
            normalized.trackId = track.id
            if normalized.seq <= 0 {
                normalized.seq = index + 1
            }
            return SubtitleCueRecord(from: normalized)
        }

        try await database.dbWriter.write { db in
            if track.isActive {
                try db.execute(
                    sql: "UPDATE subtitle_tracks SET is_active = 0 WHERE video_id = ? AND id != ?",
                    arguments: [track.videoId.uuidString, track.id.uuidString]
                )
            }

            if try SubtitleTrackRecord.exists(db, key: trackRecord.id) {
                try trackRecord.update(db)
                try db.execute(
                    sql: "DELETE FROM subtitle_cues WHERE track_id = ?",
                    arguments: [trackRecord.id]
                )
            } else {
                try trackRecord.insert(db)
            }

            for var cueRecord in cueRecords {
                cueRecord.id = nil
                try cueRecord.insert(db)
            }
        }
    }

    public func fetchTracks(videoId: UUID) async throws -> [SubtitleTrack] {
        try await database.dbWriter.read { db in
            let records = try SubtitleTrackRecord
                .filter(Column("video_id") == videoId.uuidString)
                .order(Column("created_at").desc)
                .fetchAll(db)
            return try records.map { try $0.toDomain() }
        }
    }

    public func fetchActiveTrack(videoId: UUID) async throws -> SubtitleTrack? {
        try await database.dbWriter.read { db in
            try SubtitleTrackRecord
                .filter(Column("video_id") == videoId.uuidString && Column("is_active") == true)
                .order(Column("created_at").desc)
                .fetchOne(db)?
                .toDomain()
        }
    }

    public func setActiveTrack(videoId: UUID, trackId: UUID) async throws {
        try await database.dbWriter.write { db in
            try db.execute(
                sql: """
                    UPDATE subtitle_tracks
                    SET is_active = CASE WHEN id = ? THEN 1 ELSE 0 END
                    WHERE video_id = ?
                    """,
                arguments: [trackId.uuidString, videoId.uuidString]
            )
        }
    }

    public func fetchCues(trackId: UUID) async throws -> [SubtitleCue] {
        try await database.dbWriter.read { db in
            let records = try SubtitleCueRecord
                .filter(Column("track_id") == trackId.uuidString)
                .order(Column("start_ms").asc, Column("seq").asc)
                .fetchAll(db)
            return try records.map { try $0.toDomain() }
        }
    }

    public func updateCueText(cueId: Int64, text: String, translatedText: String?) async throws {
        try await database.dbWriter.write { db in
            try db.execute(
                sql: """
                    UPDATE subtitle_cues
                    SET text = ?,
                        translated_text = ?,
                        is_edited = 1
                    WHERE id = ?
                    """,
                arguments: [text, translatedText, cueId]
            )
        }
    }

    public func deleteTrack(id: UUID) async throws {
        try await database.dbWriter.write { db in
            _ = try SubtitleTrackRecord.deleteOne(db, key: id.uuidString)
        }
    }
}
