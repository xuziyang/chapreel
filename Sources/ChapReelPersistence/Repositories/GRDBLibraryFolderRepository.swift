import ChapReelCore
import Foundation
import GRDB

/// GRDB-backed persistence for media library root folders.
public final class GRDBLibraryFolderRepository: LibraryFolderRepository, Sendable {
    private let database: AppDatabase

    public init(database: AppDatabase) {
        self.database = database
    }

    public func list() async throws -> [LibraryFolder] {
        try await database.dbWriter.read { db in
            try LibraryFolder.order(Column("added_at")).fetchAll(db)
        }
    }

    public func add(_ folder: LibraryFolder) async throws {
        let canonicalPath = URL(fileURLWithPath: folder.path).resolvingSymlinksInPath().standardizedFileURL.path
        var normalized = folder
        normalized.path = canonicalPath
        let folderToSave = normalized

        try await database.dbWriter.write { db in
            if var existing = try LibraryFolder.filter(Column("path") == canonicalPath || Column("path") == folder.path).fetchOne(db) {
                existing.path = canonicalPath
                existing.bookmarkData = folderToSave.bookmarkData
                try existing.update(db)
            } else if try LibraryFolder.exists(db, key: folderToSave.id.uuidString) {
                try folderToSave.update(db)
            } else {
                try folderToSave.insert(db)
            }
        }
    }

    public func remove(id: UUID) async throws {
        try await database.dbWriter.write { db in
            _ = try LibraryFolder.deleteOne(db, key: id.uuidString)
        }
    }

    public func markScanned(id: UUID, at date: Date) async throws {
        try await database.dbWriter.write { db in
            try db.execute(
                sql: "UPDATE library_folders SET last_scanned_at = ? WHERE id = ?",
                arguments: [date, id.uuidString]
            )
        }
    }
}
