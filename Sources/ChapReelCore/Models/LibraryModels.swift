import Foundation

/// A directory root the user has added to the media library for automatic scanning.
public struct LibraryFolder: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID; public var path: String; public var bookmarkData: Data?; public var addedAt: Date; public var lastScannedAt: Date?

    public init(id: UUID = UUID(), path: String, bookmarkData: Data? = nil, addedAt: Date = Date(), lastScannedAt: Date? = nil) {
        self.id = id; self.path = path; self.bookmarkData = bookmarkData; self.addedAt = addedAt; self.lastScannedAt = lastScannedAt
    }

    public var displayName: String { let name = URL(fileURLWithPath: path).lastPathComponent; return name.isEmpty ? path : name }
}
