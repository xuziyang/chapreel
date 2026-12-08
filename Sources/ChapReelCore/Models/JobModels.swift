import Foundation

/// Kind of asynchronous AI background task.
public enum AIJobType: String, Codable, Sendable, CaseIterable {
    case asr = "asr", summarize = "summarize", chapters = "chapters", highlights = "highlights"
    case chapterSummary = "chapter_summary", qa = "qa"
}

/// Lifecycle state of an asynchronous AI task.
public enum AIJobStatus: String, Codable, Sendable, CaseIterable {
    case queued = "queued", running = "running", completed = "completed", failed = "failed", cancelled = "cancelled"
}

/// Persisted record representing an asynchronous AI job.
public struct AIJob: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var videoId: UUID; public var jobType: AIJobType; public var status: AIJobStatus
    public var stageLabel: String?; public var progress: Double; public var errorMessage: String?
    public var retryCount: Int; public var payloadJSON: String?; public var createdAt: Date; public var updatedAt: Date

    public init(
        id: UUID = UUID(), videoId: UUID, jobType: AIJobType, status: AIJobStatus = .queued,
        stageLabel: String? = nil, progress: Double = 0.0, errorMessage: String? = nil,
        retryCount: Int = 0, payloadJSON: String? = nil, createdAt: Date = Date(), updatedAt: Date = Date()
    ) {
        self.id = id; self.videoId = videoId; self.jobType = jobType; self.status = status
        self.stageLabel = stageLabel; self.progress = progress; self.errorMessage = errorMessage
        self.retryCount = retryCount; self.payloadJSON = payloadJSON; self.createdAt = createdAt; self.updatedAt = updatedAt
    }
}
