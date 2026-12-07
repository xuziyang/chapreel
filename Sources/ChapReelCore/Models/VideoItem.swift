import Foundation

/// Domain representation of an imported local video and its persisted playback state.
public struct VideoItem: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var contentHash: String
    public var filePath: String
    public var bookmarkData: Data?
    public var title: String
    public var durationMs: Int64
    public var width: Int?
    public var height: Int?
    public var fileSize: Int64
    public var thumbnailPath: String?
    public var lastPositionMs: Int64
    public var playbackRate: Double
    public var isFavorite: Bool
    public var lastPlayedAt: Date?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        contentHash: String,
        filePath: String,
        bookmarkData: Data? = nil,
        title: String,
        durationMs: Int64 = 0,
        width: Int? = nil,
        height: Int? = nil,
        fileSize: Int64 = 0,
        thumbnailPath: String? = nil,
        lastPositionMs: Int64 = 0,
        playbackRate: Double = 1.0,
        isFavorite: Bool = false,
        lastPlayedAt: Date? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.contentHash = contentHash
        self.filePath = filePath
        self.bookmarkData = bookmarkData
        self.title = title
        self.durationMs = durationMs
        self.width = width
        self.height = height
        self.fileSize = fileSize
        self.thumbnailPath = thumbnailPath
        self.lastPositionMs = lastPositionMs
        self.playbackRate = playbackRate
        self.isFavorite = isFavorite
        self.lastPlayedAt = lastPlayedAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}
