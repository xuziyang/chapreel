import ChapReelCore
import ChapReelJobs
import Foundation
import Observation

/// Tracks background subtitle transcription tasks for the toolbar Job HUD button and popover.
@MainActor
@Observable
final class JobHUDViewModel {
    var jobs: [AIJob] = []
    var isPopoverPresented = false
    var onJobTerminal: ((UUID) -> Void)?
    var onJobsChanged: (() -> Void)?

    private let jobQueue: JobQueue?
    private let jobRepository: (any JobRepository)?
    private var eventTask: Task<Void, Never>?

    init(jobQueue: JobQueue?, jobRepository: (any JobRepository)?) {
        self.jobQueue = jobQueue; self.jobRepository = jobRepository
        guard let jobQueue else { return }
        eventTask = Task { [weak self] in
            let stream = await jobQueue.makeEventStream()
            for await event in stream {
                guard let self else { return }
                await self.apply(event)
            }
        }
    }

    var activeJobs: [AIJob] { jobs.filter { $0.status == .running || $0.status == .queued } }
    func cancel(jobId: UUID) async { await jobQueue?.cancel(jobId: jobId) }

    func loadInitialJobs() async {
        guard let active = try? await jobQueue?.listActiveJobs() else { return }
        jobs = active.filter { $0.jobType == .asr }
        onJobsChanged?()
    }

    private func apply(_ event: JobProgressEvent) async {
        let isTerminal = event.status == .completed || event.status == .failed || event.status == .cancelled
        if let idx = jobs.firstIndex(where: { $0.id == event.jobId }) {
            jobs[idx].status = event.status; jobs[idx].stageLabel = event.stageLabel
            jobs[idx].progress = event.progress; jobs[idx].errorMessage = event.errorMessage; jobs[idx].updatedAt = Date()
            onJobsChanged?()
            if isTerminal { onJobTerminal?(jobs[idx].videoId) }
        } else if let fetched = try? await jobRepository?.fetch(id: event.jobId), fetched.jobType == .asr {
            jobs.insert(fetched, at: 0)
            if jobs.count > 20 { jobs = Array(jobs.prefix(20)) }
            onJobsChanged?()
            if isTerminal { onJobTerminal?(fetched.videoId) }
        }
    }
}
