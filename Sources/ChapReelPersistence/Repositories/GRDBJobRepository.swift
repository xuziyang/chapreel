import ChapReelCore
import Foundation
import GRDB

/// GRDB-backed persistence for asynchronous AI jobs.
public final class GRDBJobRepository: JobRepository, Sendable {
    private let database: AppDatabase

    public init(database: AppDatabase) {
        self.database = database
    }

    public func create(_ job: AIJob) async throws {
        let record = AIJobRecord(from: job)
        try await database.dbWriter.write { db in
            try record.insert(db)
        }
    }

    public func updateProgress(
        jobId: UUID,
        status: AIJobStatus,
        stageLabel: String?,
        progress: Double,
        errorMessage: String?
    ) async throws {
        let clampedProgress = PersistenceHelpers.clampProgress(progress)
        let now = Date()
        try await database.dbWriter.write { db in
            // Never allow non-terminal progress writes to resurrect a terminal job.
            if status == .running || status == .queued {
                try db.execute(
                    sql: """
                        UPDATE ai_jobs
                        SET status = ?,
                            stage_label = ?,
                            progress = ?,
                            error_message = ?,
                            updated_at = ?
                        WHERE id = ? AND status IN ('queued', 'running')
                        """,
                    arguments: [status.rawValue, stageLabel, clampedProgress, errorMessage, now, jobId.uuidString]
                )
            } else {
                try db.execute(
                    sql: """
                        UPDATE ai_jobs
                        SET status = ?,
                            stage_label = ?,
                            progress = ?,
                            error_message = ?,
                            updated_at = ?
                        WHERE id = ?
                        """,
                    arguments: [status.rawValue, stageLabel, clampedProgress, errorMessage, now, jobId.uuidString]
                )
            }
        }
    }

    public func incrementRetry(jobId: UUID) async throws {
        let now = Date()
        try await database.dbWriter.write { db in
            try db.execute(
                sql: """
                    UPDATE ai_jobs
                    SET retry_count = retry_count + 1,
                        status = ?,
                        stage_label = NULL,
                        progress = 0.0,
                        error_message = NULL,
                        updated_at = ?
                    WHERE id = ?
                    """,
                arguments: [AIJobStatus.queued.rawValue, now, jobId.uuidString]
            )
        }
    }

    public func fetch(id: UUID) async throws -> AIJob? {
        try await database.dbWriter.read { db in
            try AIJobRecord.fetchOne(db, key: id.uuidString)?.toDomain()
        }
    }

    public func list(videoId: UUID) async throws -> [AIJob] {
        try await database.dbWriter.read { db in
            try AIJobRecord
                .filter(Column("video_id") == videoId.uuidString)
                .order(Column("created_at").desc)
                .fetchAll(db)
                .map { try $0.toDomain() }
        }
    }

    public func listActive() async throws -> [AIJob] {
        try await database.dbWriter.read { db in
            let activeStatuses = [AIJobStatus.queued.rawValue, AIJobStatus.running.rawValue]
            return try AIJobRecord
                .filter(activeStatuses.contains(Column("status")))
                .order(Column("created_at").asc)
                .fetchAll(db)
                .map { try $0.toDomain() }
        }
    }

    public func markInterruptedJobsAsFailed() async throws {
        let now = Date()
        try await database.dbWriter.write { db in
            try db.execute(
                sql: """
                    UPDATE ai_jobs
                    SET status = ?,
                        error_message = '任务因应用退出而中断，可重试',
                        updated_at = ?
                    WHERE status IN (?, ?)
                    """,
                arguments: [
                    AIJobStatus.failed.rawValue,
                    now,
                    AIJobStatus.queued.rawValue,
                    AIJobStatus.running.rawValue
                ]
            )
        }
    }
}
