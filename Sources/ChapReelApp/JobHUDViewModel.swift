import ChapReelCore
import ChapReelJobs
import Foundation
import Observation

/// Tracks background AI tasks for the toolbar Job HUD button and popover.
@MainActor
@Observable
final class JobHUDViewModel {
    var jobs: [AIJob] = []
    var isPopoverPresented: Bool = false

    private let jobQueue: JobQueue?
    private let jobRepository: (any JobRepository)?
    private var eventTask: Task<Void, Never>?

    init(jobQueue: JobQueue?, jobRepository: (any JobRepository)?) {
        self.jobQueue = jobQueue
        self.jobRepository = jobRepository
        startObserving()
    }

    var activeJobs: [AIJob] {
        jobs.filter { $0.status == .running || $0.status == .queued }
    }

    var activeJob: AIJob? {
        activeJobs.first { $0.status == .running } ?? activeJobs.first
    }

    var hasRunningJobs: Bool {
        !activeJobs.isEmpty
    }

    var toolbarLabel: String {
        guard let activeJob else { return "AI 空闲" }
        let stage = activeJob.stageLabel ?? "处理中"
        let pct = Int((activeJob.progress * 100).rounded())
        return "\(stage) \(pct)%"
    }

    func loadInitialJobs() async {
        guard let jobQueue else { return }
        if let active = try? await jobQueue.listActiveJobs() {
            jobs = active
        }
    }

    func cancel(jobId: UUID) async {
        await jobQueue?.cancel(jobId: jobId)
    }

    private func startObserving() {
        guard let jobQueue else { return }
        eventTask = Task { [weak self] in
            let stream = await jobQueue.makeEventStream()
            for await event in stream {
                guard let self else { return }
                await self.apply(event)
            }
        }
    }

    private func apply(_ event: JobProgressEvent) async {
        if let index = jobs.firstIndex(where: { $0.id == event.jobId }) {
            jobs[index].status = event.status
            jobs[index].stageLabel = event.stageLabel
            jobs[index].progress = event.progress
            jobs[index].errorMessage = event.errorMessage
            jobs[index].updatedAt = Date()
            return
        }

        if let fetched = try? await jobRepository?.fetch(id: event.jobId) {
            jobs.insert(fetched, at: 0)
            if jobs.count > 20 {
                jobs = Array(jobs.prefix(20))
            }
        }
    }
}
