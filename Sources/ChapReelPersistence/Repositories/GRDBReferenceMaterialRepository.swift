import ChapReelCore
import Foundation
import GRDB

/// GRDB-backed persistence for reference materials attached to videos.
public final class GRDBReferenceMaterialRepository: ReferenceMaterialRepository, Sendable {
    private let database: AppDatabase

    public init(database: AppDatabase) {
        self.database = database
    }

    public func upsert(_ material: ReferenceMaterial) async throws {
        try await database.dbWriter.write { db in
            if try ReferenceMaterial.exists(db, key: material.id.uuidString) {
                try material.update(db)
            } else if var existing = try ReferenceMaterial
                .filter(Column("video_id") == material.videoId.uuidString && Column("source_location") == material.sourceLocation)
                .fetchOne(db) {
                existing.kind = material.kind
                existing.title = material.title
                existing.extractedText = material.extractedText
                existing.updatedAt = material.updatedAt
                try existing.update(db)
            } else {
                try material.insert(db)
            }
        }
    }

    public func fetch(videoId: UUID) async throws -> [ReferenceMaterial] {
        try await database.dbWriter.read { db in
            try ReferenceMaterial
                .filter(Column("video_id") == videoId.uuidString)
                .order(Column("created_at").desc)
                .fetchAll(db)
        }
    }

    public func delete(id: UUID) async throws {
        try await database.dbWriter.write { db in
            _ = try ReferenceMaterial.deleteOne(db, key: id.uuidString)
        }
    }
}
