import ChapReelCore
import Foundation

/// Asynchronous unit of work scheduled by `JobQueue`.
public typealias JobWork = @Sendable (_ reportProgress: @escaping @Sendable (String, Double) async -> Void) async throws -> Void

/// Actor-isolated background AI job queue with heavy/light concurrency limits,
/// live progress broadcasting, cooperative cancellation, retry, and crash recovery.
public actor JobQueue {
    private struct PendingJob { var job: AIJob; let work: JobWork }

    private let jobRepository: any JobRepository
    private let maxConcurrentHeavyJobs: Int, maxConcurrentLightJobs: Int
    private static let maxTerminalCacheCount = 1_000

    private var pendingJobs: [PendingJob] = []
    private var runningTasks: [UUID: Task<Void, Never>] = [:], runningJobTypes: [UUID: AIJobType] = [:]
    private var runningHeavyCount = 0, runningLightCount = 0
    private var cancelledIds: Set<UUID> = [], finalizingJobIds: Set<UUID> = []
    private var terminalStatuses: [UUID: AIJobStatus] = [:], terminalOrder: [UUID] = []
    private var latestProgress: [UUID: Double] = [:], lastPersistedProgress: [UUID: Double] = [:], lastPersistedStage: [UUID: String?] = [:]
    private var inFlightProgressWrites: [UUID: Task<Void, Never>] = [:]
    private var continuations: [UUID: AsyncStream<JobProgressEvent>.Continuation] = [:], waiters: [UUID: [CheckedContinuation<AIJobStatus, Never>]] = [:]

    public init(jobRepository: any JobRepository, maxConcurrentHeavyJobs: Int = 1, maxConcurrentLightJobs: Int = 2) {
        self.jobRepository = jobRepository
        self.maxConcurrentHeavyJobs = max(1, maxConcurrentHeavyJobs); self.maxConcurrentLightJobs = max(1, maxConcurrentLightJobs)
    }

    deinit {
        for list in waiters.values { list.forEach { $0.resume(returning: .cancelled) } }
        continuations.values.forEach { $0.finish() }
    }

    public func makeEventStream() -> AsyncStream<JobProgressEvent> {
        let subscriberId = UUID()
        return AsyncStream { continuation in
            continuations[subscriberId] = continuation
            continuation.onTermination = { [weak self] _ in Task { await self?.removeContinuation(id: subscriberId) } }
        }
    }

    public func recoverInterruptedJobs() async throws {
        do {
            try await jobRepository.markInterruptedJobsAsFailed()
            AppLog.jobs.info("Recovered interrupted background jobs")
        } catch {
            AppLog.jobs.error("Failed to recover interrupted jobs: \(AppLog.truncate(error.localizedDescription))")
            throw error
        }
    }

    @discardableResult
    public func enqueue(videoId: UUID, jobType: AIJobType, payloadJSON: String? = nil, work: @escaping JobWork) async throws -> AIJob {
        let job = AIJob(videoId: videoId, jobType: jobType, status: .queued, stageLabel: "排队中", progress: 0.0, payloadJSON: payloadJSON)
        try await jobRepository.create(job)
        pendingJobs.append(PendingJob(job: job, work: work))
        AppLog.jobs.info("Enqueued job \(job.id.uuidString) type=\(jobType.rawValue) video=\(videoId.uuidString)")
        emit(JobProgressEvent(jobId: job.id, status: .queued, stageLabel: job.stageLabel, progress: 0.0))
        scheduleIfPossible()
        return job
    }

    public func cancel(jobId: UUID) async {
        if let idx = pendingJobs.firstIndex(where: { $0.job.id == jobId }) {
            pendingJobs.remove(at: idx)
            let finalProgress = latestProgress[jobId] ?? 0.0
            clearProgressTracking(for: jobId); recordTerminalStatus(.cancelled, for: jobId)
            do {
                try await jobRepository.updateProgress(jobId: jobId, status: .cancelled, stageLabel: "已取消", progress: finalProgress, errorMessage: nil)
            } catch {
                AppLog.jobs.warning("Failed to persist queued job cancellation \(jobId.uuidString): \(AppLog.truncate(error.localizedDescription))")
            }
            AppLog.jobs.info("Cancelled queued job \(jobId.uuidString)")
            emit(JobProgressEvent(jobId: jobId, status: .cancelled, stageLabel: "已取消", progress: finalProgress))
            resumeWaiters(jobId: jobId, status: .cancelled)
            return
        }
        if let task = runningTasks[jobId] {
            AppLog.jobs.info("Requesting cancellation for running job \(jobId.uuidString)")
            cancelledIds.insert(jobId); task.cancel()
        }
    }

    /// Increments the retry counter and re-queues, ignoring duplicate calls while active/finalizing.
    @discardableResult
    public func retry(jobId: UUID, work: @escaping JobWork) async throws -> AIJob {
        if let active = pendingJobs.first(where: { $0.job.id == jobId })?.job { return active }
        if runningTasks[jobId] != nil || finalizingJobIds.contains(jobId), let existing = try await jobRepository.fetch(id: jobId) { return existing }

        try await jobRepository.incrementRetry(jobId: jobId)
        guard let refreshed = try await jobRepository.fetch(id: jobId) else { throw JobQueueError.jobNotFound(jobId) }
        cancelledIds.remove(jobId); finalizingJobIds.remove(jobId); terminalStatuses.removeValue(forKey: jobId)
        latestProgress[jobId] = 0.0; lastPersistedProgress[jobId] = 0.0; lastPersistedStage[jobId] = "重试排队中"
        pendingJobs.append(PendingJob(job: refreshed, work: work))
        AppLog.jobs.info("Retrying job \(refreshed.id.uuidString) attempt=\(refreshed.retryCount) type=\(refreshed.jobType.rawValue)")
        emit(JobProgressEvent(jobId: refreshed.id, status: .queued, stageLabel: "重试排队中", progress: 0.0))
        scheduleIfPossible()
        return refreshed
    }

    public func waitUntilFinished(jobId: UUID) async -> AIJobStatus {
        if let finished = terminalStatuses[jobId] { return finished }
        if !isActiveInQueue(jobId: jobId) {
            let persisted = try? await jobRepository.fetch(id: jobId)
            if let finished = terminalStatuses[jobId] { return finished }
            if !isActiveInQueue(jobId: jobId) {
                if let p = persisted, p.status == .completed || p.status == .failed || p.status == .cancelled { return p.status }
                return .failed
            }
        }
        return await withCheckedContinuation { waiters[jobId, default: []].append($0) }
    }

    public func listJobs(videoId: UUID) async throws -> [AIJob] { try await jobRepository.list(videoId: videoId) }
    public func listActiveJobs() async throws -> [AIJob] { try await jobRepository.listActive() }

    @inline(__always) private func isActiveInQueue(jobId: UUID) -> Bool {
        runningTasks[jobId] != nil || finalizingJobIds.contains(jobId) || pendingJobs.contains { $0.job.id == jobId }
    }
    @inline(__always) private func isHeavy(_ type: AIJobType) -> Bool { type == .asr }

    private func scheduleIfPossible() {
        guard !pendingJobs.isEmpty else { return }
        var remaining: [PendingJob] = []
        remaining.reserveCapacity(pendingJobs.count)
        for candidate in pendingJobs {
            let heavy = isHeavy(candidate.job.jobType)
            let (current, limit) = heavy ? (runningHeavyCount, maxConcurrentHeavyJobs) : (runningLightCount, maxConcurrentLightJobs)
            if current < limit { start(candidate) } else { remaining.append(candidate) }
        }
        pendingJobs = remaining
    }

    private func start(_ pending: PendingJob) {
        let jobId = pending.job.id
        runningJobTypes[jobId] = pending.job.jobType
        if isHeavy(pending.job.jobType) { runningHeavyCount += 1 } else { runningLightCount += 1 }
        AppLog.jobs.info("Starting job \(jobId.uuidString) type=\(pending.job.jobType.rawValue) heavy=\(runningHeavyCount)/\(maxConcurrentHeavyJobs) light=\(runningLightCount)/\(maxConcurrentLightJobs)")
        runningTasks[jobId] = Task { [weak self] in await self?.execute(job: pending.job, work: pending.work) }
    }

    private func execute(job: AIJob, work: JobWork) async {
        let jobId = job.id
        let startedAt = ContinuousClock.now
        latestProgress[jobId] = 0.0; lastPersistedProgress[jobId] = 0.0; lastPersistedStage[jobId] = "准备中"
        var finalStatus: AIJobStatus = .completed, finalStage = "已完成", finalProgress = 1.0, finalError: String?

        if cancelledIds.contains(jobId) || Task.isCancelled {
            finalStatus = .cancelled; finalStage = "已取消"; finalProgress = 0.0
        } else {
            do {
                try await jobRepository.updateProgress(jobId: jobId, status: .running, stageLabel: "准备中", progress: 0.0, errorMessage: nil)
            } catch {
                AppLog.jobs.warning("Failed to persist job running state \(jobId.uuidString): \(AppLog.truncate(error.localizedDescription))")
            }
            emit(JobProgressEvent(jobId: jobId, status: .running, stageLabel: "准备中", progress: 0.0))
            do {
                try Task.checkCancellation()
                try await work { [weak self] stage, progress in await self?.handleProgressUpdate(jobId: jobId, stage: stage, progress: progress) }
                if cancelledIds.contains(jobId) || Task.isCancelled { finalStatus = .cancelled; finalStage = "已取消"; finalProgress = latestProgress[jobId] ?? 0.0 }
            } catch {
                finalProgress = latestProgress[jobId] ?? 0.0
                if error is CancellationError || cancelledIds.contains(jobId) || Task.isCancelled { finalStatus = .cancelled; finalStage = "已取消" }
                else { finalStatus = .failed; finalStage = "失败"; finalError = error.localizedDescription }
            }
        }

        finalizingJobIds.insert(jobId)
        if let pendingWrite = inFlightProgressWrites.removeValue(forKey: jobId) { await pendingWrite.value }
        let repo = jobRepository, (s, st, p, e) = (finalStatus, finalStage, finalProgress, finalError)
        await Task.detached {
            do {
                try await repo.updateProgress(jobId: jobId, status: s, stageLabel: st, progress: p, errorMessage: e)
            } catch {
                AppLog.jobs.warning("Failed to persist job terminal state \(jobId.uuidString) status=\(s.rawValue): \(AppLog.truncate(error.localizedDescription))")
            }
        }.value

        let elapsedMs = AppLog.elapsedMs(since: startedAt)
        switch finalStatus {
        case .completed:
            AppLog.jobs.info("Job \(jobId.uuidString) completed in \(elapsedMs)ms")
        case .cancelled:
            AppLog.jobs.info("Job \(jobId.uuidString) cancelled after \(elapsedMs)ms")
        case .failed:
            AppLog.jobs.error("Job \(jobId.uuidString) failed after \(elapsedMs)ms: \(AppLog.truncate(finalError ?? "unknown error"))")
        case .queued, .running:
            break
        }

        runningTasks.removeValue(forKey: jobId)
        if let t = runningJobTypes.removeValue(forKey: jobId) {
            if isHeavy(t) { runningHeavyCount = max(0, runningHeavyCount - 1) } else { runningLightCount = max(0, runningLightCount - 1) }
        }
        cancelledIds.remove(jobId); finalizingJobIds.remove(jobId)
        clearProgressTracking(for: jobId); recordTerminalStatus(finalStatus, for: jobId)
        emit(JobProgressEvent(jobId: jobId, status: finalStatus, stageLabel: finalStage, progress: finalProgress, errorMessage: finalError))
        resumeWaiters(jobId: jobId, status: finalStatus)
        scheduleIfPossible()
    }

    private func handleProgressUpdate(jobId: UUID, stage: String, progress: Double) async {
        guard runningTasks[jobId] != nil, !finalizingJobIds.contains(jobId), !cancelledIds.contains(jobId) else { return }
        let rawClamped = progress.isFinite ? min(1.0, max(0.0, progress)) : 0.0
        let monotonic = max(latestProgress[jobId] ?? 0.0, rawClamped)
        latestProgress[jobId] = monotonic
        emit(JobProgressEvent(jobId: jobId, status: .running, stageLabel: stage, progress: monotonic))

        let prevProgress = lastPersistedProgress[jobId] ?? -1.0, prevStage = lastPersistedStage[jobId] ?? nil
        if prevStage != stage || abs(monotonic - prevProgress) >= 0.05 {
            lastPersistedProgress[jobId] = monotonic; lastPersistedStage[jobId] = stage
            let priorWrite = inFlightProgressWrites[jobId], repo = jobRepository
            let writeTask = Task {
                await priorWrite?.value
                do {
                    try await repo.updateProgress(jobId: jobId, status: .running, stageLabel: stage, progress: monotonic, errorMessage: nil)
                } catch {
                    AppLog.jobs.warning("Failed to persist progress for job \(jobId.uuidString): \(AppLog.truncate(error.localizedDescription))")
                }
            }
            inFlightProgressWrites[jobId] = writeTask
            await writeTask.value
        }
    }

    private func clearProgressTracking(for jobId: UUID) {
        latestProgress.removeValue(forKey: jobId); lastPersistedProgress.removeValue(forKey: jobId)
        lastPersistedStage.removeValue(forKey: jobId); inFlightProgressWrites.removeValue(forKey: jobId)
    }

    private func recordTerminalStatus(_ status: AIJobStatus, for jobId: UUID) {
        if terminalStatuses[jobId] == nil {
            terminalOrder.append(jobId)
            if terminalOrder.count > Self.maxTerminalCacheCount { terminalStatuses.removeValue(forKey: terminalOrder.removeFirst()) }
        }
        terminalStatuses[jobId] = status
    }

    private func emit(_ event: JobProgressEvent) { continuations.values.forEach { $0.yield(event) } }
    private func removeContinuation(id: UUID) { continuations.removeValue(forKey: id) }
    private func resumeWaiters(jobId: UUID, status: AIJobStatus) {
        guard let list = waiters.removeValue(forKey: jobId) else { return }
        list.forEach { $0.resume(returning: status) }
    }
}

public enum JobQueueError: Error, Equatable, Sendable { case jobNotFound(UUID) }
