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
        let seqs = PersistenceHelpers.normalizedSeqs(cues)
        let trackIdStr = track.id.uuidString

        try await database.dbWriter.write { db in
            if track.isActive {
                try db.execute(
                    sql: "UPDATE subtitle_tracks SET is_active = 0 WHERE video_id = ? AND id != ?",
                    arguments: [track.videoId.uuidString, trackIdStr]
                )
            }

            if try SubtitleTrack.exists(db, key: trackIdStr) {
                try track.update(db)
                try db.execute(sql: "DELETE FROM subtitle_cues WHERE track_id = ?", arguments: [trackIdStr])
            } else {
                try track.insert(db)
            }

            try Self.insertCues(cues, seqs: seqs, trackIdStr: trackIdStr, in: db)
        }
    }

    public func replaceAllTracks(for videoId: UUID, with track: SubtitleTrack, cues: [SubtitleCue]) async throws {
        let seqs = PersistenceHelpers.normalizedSeqs(cues)
        let replacement = SubtitleTrack(
            id: track.id,
            videoId: videoId,
            sourceType: track.sourceType,
            language: track.language,
            label: track.label,
            modelName: track.modelName,
            isActive: true,
            createdAt: track.createdAt
        )
        let trackIdStr = replacement.id.uuidString

        try await database.dbWriter.write { db in
            try db.execute(
                sql: "DELETE FROM subtitle_tracks WHERE video_id = ?",
                arguments: [videoId.uuidString]
            )
            try replacement.insert(db)
            try Self.insertCues(cues, seqs: seqs, trackIdStr: trackIdStr, in: db)
        }
    }

    private static func insertCues(_ cues: [SubtitleCue], seqs: [Int], trackIdStr: String, in db: Database) throws {
        let stmt = try db.cachedStatement(sql: """
            INSERT INTO subtitle_cues (track_id, seq, start_ms, end_ms, text, is_edited)
            VALUES (?, ?, ?, ?, ?, ?)
            """)
        for (index, cue) in cues.enumerated() {
            try stmt.execute(arguments: [
                trackIdStr,
                seqs[index],
                cue.startMs,
                max(cue.startMs, cue.endMs),
                cue.text,
                cue.isEdited
            ])
        }
    }

    public func fetchTracks(videoId: UUID) async throws -> [SubtitleTrack] {
        try await database.dbWriter.read { db in
            try SubtitleTrack
                .filter(Column("video_id") == videoId.uuidString)
                .order(Column("created_at").desc)
                .fetchAll(db)
        }
    }

    public func fetchActiveTrack(videoId: UUID) async throws -> SubtitleTrack? {
        try await database.dbWriter.read { db in
            try SubtitleTrack
                .filter(Column("video_id") == videoId.uuidString && Column("is_active") == true)
                .order(Column("created_at").desc)
                .fetchOne(db)
        }
    }

    public func setActiveTrack(videoId: UUID, trackId: UUID) async throws {
        try await database.dbWriter.write { db in
            let targetExists = try SubtitleTrack
                .filter(Column("video_id") == videoId.uuidString && Column("id") == trackId.uuidString)
                .fetchCount(db) > 0
            guard targetExists else { return }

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
            try SubtitleCue
                .filter(Column("track_id") == trackId.uuidString)
                .order(Column("start_ms").asc, Column("seq").asc)
                .fetchAll(db)
        }
    }

    public func updateCueText(cueId: Int64, text: String) async throws {
        try await database.dbWriter.write { db in
            try db.execute(
                sql: """
                    UPDATE subtitle_cues
                    SET text = ?,
                        is_edited = 1
                    WHERE id = ?
                    """,
                arguments: [text, cueId]
            )
        }
    }

    public func updateCuesText(_ updates: [(cueId: Int64, text: String)]) async throws {
        guard !updates.isEmpty else { return }
        try await database.dbWriter.write { db in
            let stmt = try db.cachedStatement(sql: """
                UPDATE subtitle_cues
                SET text = ?,
                    is_edited = 1
                WHERE id = ?
                """)
            for update in updates {
                try stmt.execute(arguments: [update.text, update.cueId])
            }
        }
    }

    public func deleteTrack(id: UUID) async throws {
        try await database.dbWriter.write { db in
            _ = try SubtitleTrack.deleteOne(db, key: id.uuidString)
        }
    }
}
