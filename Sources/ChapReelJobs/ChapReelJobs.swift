import ChapReelCore
import ChapReelPersistence
import Foundation

/// Progress update emitted by the background job runner.
public struct JobProgressEvent: Equatable, Sendable {
    public let jobId: UUID
    public let status: AIJobStatus
    public let stageLabel: String?
    public let progress: Double
    public let errorMessage: String?

    public init(
        jobId: UUID,
        status: AIJobStatus,
        stageLabel: String? = nil,
        progress: Double,
        errorMessage: String? = nil
    ) {
        self.jobId = jobId
        self.status = status
        self.stageLabel = stageLabel
        self.progress = progress
        self.errorMessage = errorMessage
    }
}
