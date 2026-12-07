import Foundation
import GRDB

/// Owns the SQLite database connection and schema migrations for ChapReel.
public final class AppDatabase: Sendable {
    public let dbWriter: any DatabaseWriter

    public init(_ dbWriter: any DatabaseWriter) throws {
        self.dbWriter = dbWriter
        try Self.migrator.migrate(dbWriter)
    }

    /// Opens or creates a persistent WAL-mode SQLite database on disk.
    public static func onDisk(at path: String) throws -> AppDatabase {
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        var config = Configuration()
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA foreign_keys = ON")
        }

        let dbPool = try DatabasePool(path: path, configuration: config)
        return try AppDatabase(dbPool)
    }

    /// Creates an isolated in-memory SQLite database for tests and previews.
    public static func inMemory() throws -> AppDatabase {
        var config = Configuration()
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA foreign_keys = ON")
        }

        let dbQueue = try DatabaseQueue(configuration: config)
        return try AppDatabase(dbQueue)
    }

    private static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        #if DEBUG
        migrator.eraseDatabaseOnSchemaChange = false
        #endif

        migrator.registerMigration("v1_initial") { db in
            try db.execute(sql: """
                CREATE TABLE videos (
                    id               TEXT PRIMARY KEY,
                    content_hash     TEXT NOT NULL UNIQUE,
                    file_path        TEXT NOT NULL,
                    bookmark_data    BLOB,
                    title            TEXT NOT NULL,
                    duration_ms      INTEGER NOT NULL DEFAULT 0,
                    width            INTEGER,
                    height           INTEGER,
                    file_size        INTEGER NOT NULL DEFAULT 0,
                    thumbnail_path   TEXT,
                    last_position_ms INTEGER NOT NULL DEFAULT 0,
                    playback_rate    REAL NOT NULL DEFAULT 1.0,
                    is_favorite      INTEGER NOT NULL DEFAULT 0,
                    last_played_at   DATETIME,
                    created_at       DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    updated_at       DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP
                );

                CREATE TABLE subtitle_tracks (
                    id               TEXT PRIMARY KEY,
                    video_id         TEXT NOT NULL REFERENCES videos(id) ON DELETE CASCADE,
                    source_type      TEXT NOT NULL,
                    language         TEXT NOT NULL,
                    label            TEXT NOT NULL,
                    model_name       TEXT,
                    is_active        INTEGER NOT NULL DEFAULT 1,
                    created_at       DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP
                );
                CREATE INDEX idx_subtitle_tracks_video ON subtitle_tracks(video_id);

                CREATE TABLE subtitle_cues (
                    id               INTEGER PRIMARY KEY AUTOINCREMENT,
                    track_id         TEXT NOT NULL REFERENCES subtitle_tracks(id) ON DELETE CASCADE,
                    seq              INTEGER NOT NULL,
                    start_ms         INTEGER NOT NULL,
                    end_ms           INTEGER NOT NULL,
                    text             TEXT NOT NULL,
                    translated_text  TEXT,
                    is_edited        INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX idx_subtitle_cues_track_time ON subtitle_cues(track_id, start_ms);

                CREATE TABLE video_summaries (
                    id               TEXT PRIMARY KEY,
                    video_id         TEXT NOT NULL REFERENCES videos(id) ON DELETE CASCADE,
                    track_id         TEXT REFERENCES subtitle_tracks(id) ON DELETE SET NULL,
                    language         TEXT NOT NULL,
                    provider_id      TEXT NOT NULL,
                    model_name       TEXT NOT NULL,
                    overview_md      TEXT NOT NULL,
                    key_points_json  TEXT NOT NULL,
                    prompt_version   TEXT NOT NULL DEFAULT 'v1',
                    created_at       DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP
                );
                CREATE INDEX idx_video_summaries_video ON video_summaries(video_id);

                CREATE TABLE chapters (
                    id               TEXT PRIMARY KEY,
                    video_id         TEXT NOT NULL REFERENCES videos(id) ON DELETE CASCADE,
                    source           TEXT NOT NULL DEFAULT 'ai',
                    seq              INTEGER NOT NULL,
                    title            TEXT NOT NULL,
                    summary          TEXT,
                    start_ms         INTEGER NOT NULL,
                    end_ms           INTEGER NOT NULL,
                    is_edited        INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX idx_chapters_video_time ON chapters(video_id, start_ms);

                CREATE TABLE ai_jobs (
                    id               TEXT PRIMARY KEY,
                    video_id         TEXT NOT NULL REFERENCES videos(id) ON DELETE CASCADE,
                    job_type         TEXT NOT NULL,
                    status           TEXT NOT NULL,
                    stage_label      TEXT,
                    progress         REAL NOT NULL DEFAULT 0.0,
                    error_message    TEXT,
                    retry_count      INTEGER NOT NULL DEFAULT 0,
                    payload_json     TEXT,
                    created_at       DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    updated_at       DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP
                );
                CREATE INDEX idx_ai_jobs_video_status ON ai_jobs(video_id, status);
                """)
        }

        return migrator
    }
}
