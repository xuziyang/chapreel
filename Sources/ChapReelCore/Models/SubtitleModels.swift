import Foundation

/// Origin of a subtitle track attached to a video.
public enum SubtitleSourceType: String, Codable, Sendable, CaseIterable {
    case aiASR = "ai_asr"
    case external = "external"
    case embedded = "embedded"
    case translated = "translated"
}

/// Metadata for a subtitle track associated with a video.
public struct SubtitleTrack: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var videoId: UUID
    public var sourceType: SubtitleSourceType
    public var language: String
    public var label: String
    public var modelName: String?
    public var isActive: Bool
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        videoId: UUID,
        sourceType: SubtitleSourceType,
        language: String,
        label: String,
        modelName: String? = nil,
        isActive: Bool = true,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.videoId = videoId
        self.sourceType = sourceType
        self.language = language
        self.label = label
        self.modelName = modelName
        self.isActive = isActive
        self.createdAt = createdAt
    }
}

/// A single timed subtitle cue within a subtitle track.
public struct SubtitleCue: Identifiable, Hashable, Codable, Sendable {
    public var id: Int64?
    public var trackId: UUID
    public var seq: Int
    public var startMs: Int64
    public var endMs: Int64
    public var text: String
    public var translatedText: String?
    public var isEdited: Bool

    public init(
        id: Int64? = nil,
        trackId: UUID,
        seq: Int,
        startMs: Int64,
        endMs: Int64,
        text: String,
        translatedText: String? = nil,
        isEdited: Bool = false
    ) {
        self.id = id
        self.trackId = trackId
        self.seq = seq
        self.startMs = startMs
        self.endMs = endMs
        self.text = text
        self.translatedText = translatedText
        self.isEdited = isEdited
    }
}
