import Foundation

/// Key takeaway item extracted as part of a video summary, anchored to a timestamp.
public struct SummaryKeyPoint: Hashable, Codable, Sendable {
    public var title: String, detail: String
    public var startMs: Int64
    public init(title: String, detail: String, startMs: Int64) {
        self.title = title; self.detail = detail; self.startMs = startMs
    }
}

/// AI-generated structured summary for a video.
public struct VideoSummary: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var videoId: UUID, trackId: UUID?
    public var language: String, providerId: String, modelName: String, overviewMarkdown: String, promptVersion: String
    public var keyPoints: [SummaryKeyPoint]
    public var createdAt: Date

    public init(
        id: UUID = UUID(), videoId: UUID, trackId: UUID? = nil, language: String, providerId: String,
        modelName: String, overviewMarkdown: String, keyPoints: [SummaryKeyPoint] = [],
        promptVersion: String = "v1", createdAt: Date = Date()
    ) {
        self.id = id; self.videoId = videoId; self.trackId = trackId; self.language = language
        self.providerId = providerId; self.modelName = modelName; self.overviewMarkdown = overviewMarkdown
        self.keyPoints = keyPoints; self.promptVersion = promptVersion; self.createdAt = createdAt
    }
}

/// Origin of a chapter marker.
public enum ChapterSource: String, Codable, Sendable, CaseIterable { case ai = "ai", manual = "manual", embedded = "embedded" }

/// Semantic chapter segment within a video timeline.
public struct Chapter: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var videoId: UUID; public var source: ChapterSource; public var seq: Int
    public var title: String; public var summary: String?; public var startMs: Int64; public var endMs: Int64; public var isEdited: Bool

    public init(
        id: UUID = UUID(), videoId: UUID, source: ChapterSource = .ai, seq: Int, title: String,
        summary: String? = nil, startMs: Int64, endMs: Int64, isEdited: Bool = false
    ) {
        self.id = id; self.videoId = videoId; self.source = source; self.seq = seq; self.title = title
        self.summary = summary; self.startMs = startMs; self.endMs = endMs; self.isEdited = isEdited
    }
}

/// Payload persisted on a chapter-summary job so retries know the scope.
public struct ChapterSummaryJobPayload: Codable, Equatable, Sendable {
    public var chapterId: UUID?
    public init(chapterId: UUID? = nil) { self.chapterId = chapterId }
}

/// Payload persisted on a video question-answering job.
public struct VideoQuestionJobPayload: Codable, Equatable, Sendable {
    public var question: String; public var focusMs: Int64?
    public init(question: String, focusMs: Int64? = nil) { self.question = question; self.focusMs = focusMs }
}

/// A subtitle moment cited by an answer, grounded to a real cue timestamp.
public struct VideoQACitation: Hashable, Codable, Sendable {
    public var cueSeq: Int?; public var startMs: Int64; public var quote: String
    public init(cueSeq: Int? = nil, startMs: Int64, quote: String) { self.cueSeq = cueSeq; self.startMs = startMs; self.quote = quote }
}

/// One question and its answer for the current video, kept in memory for the session.
public struct VideoQAExchange: Identifiable, Hashable, Sendable {
    public let id: UUID; public var question: String; public var answerMarkdown: String
    public var citations: [VideoQACitation]; public var createdAt: Date

    public init(id: UUID = UUID(), question: String, answerMarkdown: String, citations: [VideoQACitation] = [], createdAt: Date = Date()) {
        self.id = id; self.question = question; self.answerMarkdown = answerMarkdown; self.citations = citations; self.createdAt = createdAt
    }
}

/// Origin kind of an attached video reference material.
public enum ReferenceMaterialKind: String, Codable, Sendable, CaseIterable {
    case pdf = "pdf", markdown = "markdown", text = "text", webpage = "webpage"
}

/// Extracted text from a PDF, Markdown/text file, or web URL attached to a video.
public struct ReferenceMaterial: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var videoId: UUID
    public var kind: ReferenceMaterialKind
    public var title: String
    public var sourceLocation: String
    public var extractedText: String
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(), videoId: UUID, kind: ReferenceMaterialKind, title: String,
        sourceLocation: String, extractedText: String,
        createdAt: Date = Date(), updatedAt: Date = Date()
    ) {
        self.id = id; self.videoId = videoId; self.kind = kind; self.title = title
        self.sourceLocation = sourceLocation; self.extractedText = extractedText
        self.createdAt = createdAt; self.updatedAt = updatedAt
    }
}

/// Result returned by LLM-assisted subtitle calibration.
public struct SubtitleCalibrationResult: Equatable, Sendable {
    public var updatedCues: [SubtitleCue]
    public var correctedCount: Int

    public init(updatedCues: [SubtitleCue], correctedCount: Int) {
        self.updatedCues = updatedCues
        self.correctedCount = correctedCount
    }
}
