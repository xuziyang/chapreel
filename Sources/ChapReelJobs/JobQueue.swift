import ChapReelCore
import ChapReelPersistence
import Foundation

/// Asynchronous unit of work scheduled by `JobQueue`.
public typealias JobWork = @Sendable (
    _ reportProgress: @escaping @Sendable (String, Double) async -> Void
) async throws -> Void

/// Actor-isolated background AI job queue with heavy/light concurrency limits,
/// live progress broadcasting, cooperative cancellation, retry, and crash recovery.
public actor JobQueue {
    private struct PendingJob {
        var job: AIJob
        let work: JobWork
    }

    private let jobRepository: any JobRepository
    private let maxConcurrentHeavyJobs: Int
    private let maxConcurrentLightJobs: Int

    private var pendingJobs: [PendingJob] = []
    private var runningTasks: [UUID: Task<Void, Never>] = [:]
    private var runningJobTypes: [UUID: AIJobType] = [:]
    private var cancelledIds: Set<UUID> = []
    private var finalizingJobIds: Set<UUID> = []
    private var terminalStatuses: [UUID: AIJobStatus] = [:]
    private var lastPersistedProgress: [UUID: Double] = [:]
    private var lastPersistedStage: [UUID: String?] = [:]
    private var continuations: [UUID: AsyncStream<JobProgressEvent>.Continuation] = [:]
    private var waiters: [UUID: [CheckedContinuation<AIJobStatus, Never>]] = [:]

    public init(
        jobRepository: any JobRepository,
        maxConcurrentHeavyJobs: Int = 1,
        maxConcurrentLightJobs: Int = 2
    ) {
        self.jobRepository = jobRepository
        self.maxConcurrentHeavyJobs = max(1, maxConcurrentHeavyJobs)
        self.maxConcurrentLightJobs = max(1, maxConcurrentLightJobs)
    }

    /// Creates a new broadcast stream of `JobProgressEvent` updates.
    public func makeEventStream() -> AsyncStream<JobProgressEvent> {
        let subscriberId = UUID()
        return AsyncStream { continuation in
            continuations[subscriberId] = continuation
            continuation.onTermination = { [weak self] _ in
                Task {
                    await self?.removeContinuation(id: subscriberId)
                }
            }
        }
    }

    /// Marks any leftover `queued` or `running` jobs from a previous run as `failed`.
    public func recoverInterruptedJobs() async throws {
        try await jobRepository.markInterruptedJobsAsFailed()
    }

    /// Persists and enqueues a new AI job, returning the initial `AIJob` record.
    @discardableResult
    public func enqueue(
        videoId: UUID,
        jobType: AIJobType,
        payloadJSON: String? = nil,
        work: @escaping JobWork
    ) async throws -> AIJob {
        let job = AIJob(
            videoId: videoId,
            jobType: jobType,
            status: .queued,
            stageLabel: "排队中",
            progress: 0.0,
            payloadJSON: payloadJSON
        )
        try await jobRepository.create(job)
        pendingJobs.append(PendingJob(job: job, work: work))
        emit(
            JobProgressEvent(
                jobId: job.id,
                status: .queued,
                stageLabel: job.stageLabel,
                progress: 0.0
            )
        )
        scheduleIfPossible()
        return job
    }

    /// Cancels a queued or currently running job.
    public func cancel(jobId: UUID) async {
        if let pendingIndex = pendingJobs.firstIndex(where: { $0.job.id == jobId }) {
            pendingJobs.remove(at: pendingIndex)
            try? await jobRepository.updateProgress(
                jobId: jobId,
                status: .cancelled,
                stageLabel: "已取消",
                progress: 0.0,
                errorMessage: nil
            )
            emit(
                JobProgressEvent(
                    jobId: jobId,
                    status: .cancelled,
                    stageLabel: "已取消",
                    progress: 0.0
                )
            )
            terminalStatuses[jobId] = .cancelled
            resumeWaiters(jobId: jobId, status: .cancelled)
            return
        }

        if let task = runningTasks[jobId] {
            cancelledIds.insert(jobId)
            task.cancel()
        }
    }

    /// Increments the retry counter on an existing job and re-queues it with fresh work.
    @discardableResult
    public func retry(jobId: UUID, work: @escaping JobWork) async throws -> AIJob {
        try await jobRepository.incrementRetry(jobId: jobId)
        guard let refreshed = try await jobRepository.fetch(id: jobId) else {
            throw JobQueueError.jobNotFound(jobId)
        }
        cancelledIds.remove(jobId)
        finalizingJobIds.remove(jobId)
        terminalStatuses.removeValue(forKey: jobId)
        lastPersistedProgress[jobId] = 0.0
        lastPersistedStage[jobId] = "重试排队中"
        pendingJobs.append(PendingJob(job: refreshed, work: work))
        emit(
            JobProgressEvent(
                jobId: refreshed.id,
                status: .queued,
                stageLabel: "重试排队中",
                progress: 0.0
            )
        )
        scheduleIfPossible()
        return refreshed
    }

    /// Suspends until the specified job reaches a terminal state (`completed`, `failed`, or `cancelled`).
    public func waitUntilFinished(jobId: UUID) async -> AIJobStatus {
        if let finished = terminalStatuses[jobId] {
            return finished
        }

        let isPending = pendingJobs.contains { $0.job.id == jobId }
        let isRunning = runningTasks[jobId] != nil
        if !isPending && !isRunning,
           let persisted = try? await jobRepository.fetch(id: jobId),
           persisted.status != .queued && persisted.status != .running {
            return persisted.status
        }

        // Re-check after potential suspension across `jobRepository.fetch`.
        if let finished = terminalStatuses[jobId] {
            return finished
        }

        return await withCheckedContinuation { continuation in
            waiters[jobId, default: []].append(continuation)
        }
    }

    public func listJobs(videoId: UUID) async throws -> [AIJob] {
        try await jobRepository.list(videoId: videoId)
    }

    public func listActiveJobs() async throws -> [AIJob] {
        try await jobRepository.listActive()
    }

    // MARK: - Scheduling & Persistence

    private func isHeavy(_ type: AIJobType) -> Bool {
        type == .asr
    }

    private func runningCount(heavy: Bool) -> Int {
        runningJobTypes.values.filter { isHeavy($0) == heavy }.count
    }

    private func scheduleIfPossible() {
        var index = 0
        while index < pendingJobs.count {
            let candidate = pendingJobs[index]
            let heavy = isHeavy(candidate.job.jobType)
            let limit = heavy ? maxConcurrentHeavyJobs : maxConcurrentLightJobs
            if runningCount(heavy: heavy) < limit {
                pendingJobs.remove(at: index)
                start(candidate)
            } else {
                index += 1
            }
        }
    }

    private func start(_ pending: PendingJob) {
        let jobId = pending.job.id
        runningJobTypes[jobId] = pending.job.jobType

        let task = Task { [weak self] in
            guard let self else { return }
            await self.execute(job: pending.job, work: pending.work)
        }
        runningTasks[jobId] = task
    }

    private func execute(job: AIJob, work: JobWork) async {
        let jobId = job.id
        lastPersistedProgress[jobId] = 0.0
        lastPersistedStage[jobId] = "准备中"

        try? await jobRepository.updateProgress(
            jobId: jobId,
            status: .running,
            stageLabel: "准备中",
            progress: 0.0,
            errorMessage: nil
        )
        emit(
            JobProgressEvent(
                jobId: jobId,
                status: .running,
                stageLabel: "准备中",
                progress: 0.0
            )
        )

        var finalStatus: AIJobStatus = .completed
        var finalStage = "已完成"
        var finalProgress = 1.0
        var finalError: String?

        do {
            try Task.checkCancellation()
            try await work { [weak self] stage, progress in
                await self?.handleProgressUpdate(jobId: jobId, stage: stage, progress: progress)
            }
            if cancelledIds.contains(jobId) || Task.isCancelled {
                finalStatus = .cancelled
                finalStage = "已取消"
                finalProgress = lastPersistedProgress[jobId] ?? 0.0
            }
        } catch is CancellationError {
            finalStatus = .cancelled
            finalStage = "已取消"
            finalProgress = lastPersistedProgress[jobId] ?? 0.0
        } catch {
            if cancelledIds.contains(jobId) || Task.isCancelled {
                finalStatus = .cancelled
                finalStage = "已取消"
                finalProgress = lastPersistedProgress[jobId] ?? 0.0
            } else {
                finalStatus = .failed
                finalStage = "失败"
                finalProgress = lastPersistedProgress[jobId] ?? 0.0
                finalError = error.localizedDescription
            }
        }

        // Block late fire-and-forget progress updates while persisting terminal state.
        finalizingJobIds.insert(jobId)

        // Persist terminal status in an uncancelled task so cooperative cancellation
        // of the worker task does not abort the final SQLite write.
        let repo = self.jobRepository
        let capturedStatus = finalStatus
        let capturedStage = finalStage
        let capturedProgress = finalProgress
        let capturedError = finalError
        await Task.detached {
            try? await repo.updateProgress(
                jobId: jobId,
                status: capturedStatus,
                stageLabel: capturedStage,
                progress: capturedProgress,
                errorMessage: capturedError
            )
        }.value

        runningTasks.removeValue(forKey: jobId)
        runningJobTypes.removeValue(forKey: jobId)
        cancelledIds.remove(jobId)
        finalizingJobIds.remove(jobId)
        lastPersistedProgress.removeValue(forKey: jobId)
        lastPersistedStage.removeValue(forKey: jobId)
        terminalStatuses[jobId] = finalStatus

        emit(
            JobProgressEvent(
                jobId: jobId,
                status: finalStatus,
                stageLabel: finalStage,
                progress: finalProgress,
                errorMessage: finalError
            )
        )

        resumeWaiters(jobId: jobId, status: finalStatus)
        scheduleIfPossible()
    }

    private func handleProgressUpdate(jobId: UUID, stage: String, progress: Double) async {
        guard runningTasks[jobId] != nil,
              !finalizingJobIds.contains(jobId),
              !cancelledIds.contains(jobId)
        else {
            return
        }
        let clamped = min(1.0, max(0.0, progress))
        emit(
            JobProgressEvent(
                jobId: jobId,
                status: .running,
                stageLabel: stage,
                progress: clamped
            )
        )

        let prevProgress = lastPersistedProgress[jobId] ?? -1.0
        let prevStage = lastPersistedStage[jobId] ?? nil
        if prevStage != stage || abs(clamped - prevProgress) >= 0.05 {
            lastPersistedProgress[jobId] = clamped
            lastPersistedStage[jobId] = stage
            guard runningTasks[jobId] != nil, !finalizingJobIds.contains(jobId) else { return }
            try? await jobRepository.updateProgress(
                jobId: jobId,
                status: .running,
                stageLabel: stage,
                progress: clamped,
                errorMessage: nil
            )
        }
    }

    private func emit(_ event: JobProgressEvent) {
        for continuation in continuations.values {
            continuation.yield(event)
        }
    }

    private func removeContinuation(id: UUID) {
        continuations.removeValue(forKey: id)
    }

    private func resumeWaiters(jobId: UUID, status: AIJobStatus) {
        guard let list = waiters.removeValue(forKey: jobId) else { return }
        for continuation in list {
            continuation.resume(returning: status)
        }
    }
}

public enum JobQueueError: Error, Equatable, Sendable {
    case jobNotFound(UUID)
}
