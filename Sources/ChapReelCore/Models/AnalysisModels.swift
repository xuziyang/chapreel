import Foundation

/// Key takeaway item extracted as part of a video summary, anchored to a timestamp.
public struct SummaryKeyPoint: Hashable, Codable, Sendable {
    public var title: String
    public var detail: String
    public var startMs: Int64

    public init(title: String, detail: String, startMs: Int64) {
        self.title = title
        self.detail = detail
        self.startMs = startMs
    }
}

/// AI-generated structured summary for a video.
public struct VideoSummary: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var videoId: UUID
    public var trackId: UUID?
    public var language: String
    public var providerId: String
    public var modelName: String
    public var overviewMarkdown: String
    public var keyPoints: [SummaryKeyPoint]
    public var promptVersion: String
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        videoId: UUID,
        trackId: UUID? = nil,
        language: String,
        providerId: String,
        modelName: String,
        overviewMarkdown: String,
        keyPoints: [SummaryKeyPoint] = [],
        promptVersion: String = "v1",
        createdAt: Date = Date()
    ) {
        self.id = id
        self.videoId = videoId
        self.trackId = trackId
        self.language = language
        self.providerId = providerId
        self.modelName = modelName
        self.overviewMarkdown = overviewMarkdown
        self.keyPoints = keyPoints
        self.promptVersion = promptVersion
        self.createdAt = createdAt
    }
}

/// Origin of a chapter marker.
public enum ChapterSource: String, Codable, Sendable, CaseIterable {
    case ai = "ai"
    case manual = "manual"
    case embedded = "embedded"
}

/// Semantic chapter segment within a video timeline.
public struct Chapter: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var videoId: UUID
    public var source: ChapterSource
    public var seq: Int
    public var title: String
    public var summary: String?
    public var startMs: Int64
    public var endMs: Int64
    public var isEdited: Bool

    public init(
        id: UUID = UUID(),
        videoId: UUID,
        source: ChapterSource = .ai,
        seq: Int,
        title: String,
        summary: String? = nil,
        startMs: Int64,
        endMs: Int64,
        isEdited: Bool = false
    ) {
        self.id = id
        self.videoId = videoId
        self.source = source
        self.seq = seq
        self.title = title
        self.summary = summary
        self.startMs = startMs
        self.endMs = endMs
        self.isEdited = isEdited
    }
}
