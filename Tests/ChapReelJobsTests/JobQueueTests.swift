@testable import ChapReelCore
@testable import ChapReelJobs
@testable import ChapReelPersistence
import Foundation
import Testing

private actor ConcurrencyTracker {
    private var current = 0
    private(set) var maxObserved = 0

    func enter() {
        current += 1
        if current > maxObserved {
            maxObserved = current
        }
    }

    func leave() {
        current -= 1
    }
}

private actor EventRecorder {
    private(set) var events: [JobProgressEvent] = []

    func append(_ event: JobProgressEvent) {
        events.append(event)
    }
}

private struct SimulatedJobFailure: Error {}

@Suite("JobQueue Tests")
struct JobQueueTests {
    @Test("Heavy ASR jobs respect maxConcurrentHeavyJobs == 1")
    func concurrencyLimitOnHeavyJobs() async throws {
        let db = try AppDatabase.inMemory()
        let videoRepo = GRDBVideoRepository(database: db)
        let jobRepo = GRDBJobRepository(database: db)
        let queue = JobQueue(jobRepository: jobRepo, maxConcurrentHeavyJobs: 1)

        let video = VideoItem(contentHash: "jq-hash-1", filePath: "/tmp/jq1.mp4", title: "JQ1")
        try await videoRepo.upsert(video)

        let tracker = ConcurrencyTracker()
        var jobIds: [UUID] = []

        for idx in 1...3 {
            let job = try await queue.enqueue(videoId: video.id, jobType: .asr) { reportProgress in
                await tracker.enter()
                await reportProgress("步骤 \(idx)", 0.5)
                try await Task.sleep(for: .milliseconds(60))
                await tracker.leave()
            }
            jobIds.append(job.id)
        }

        for id in jobIds {
            let status = await queue.waitUntilFinished(jobId: id)
            #expect(status == .completed)
        }

        let maxConcurrent = await tracker.maxObserved
        #expect(maxConcurrent == 1)
    }

    @Test("Progress stream emits queued -> running -> completed and updates DB")
    func progressStreamAndPersistence() async throws {
        let db = try AppDatabase.inMemory()
        let videoRepo = GRDBVideoRepository(database: db)
        let jobRepo = GRDBJobRepository(database: db)
        let queue = JobQueue(jobRepository: jobRepo)

        let video = VideoItem(contentHash: "jq-hash-2", filePath: "/tmp/jq2.mp4", title: "JQ2")
        try await videoRepo.upsert(video)

        let recorder = EventRecorder()
        let stream = await queue.makeEventStream()
        let listenerTask = Task {
            for await event in stream {
                await recorder.append(event)
                if event.status == .completed {
                    break
                }
            }
        }

        // Allow listener subscription to establish before enqueue.
        try await Task.sleep(for: .milliseconds(20))

        let job = try await queue.enqueue(videoId: video.id, jobType: .asr) { reportProgress in
            await reportProgress("提取音频", 0.2)
            await reportProgress("本地语音识别", 0.7)
        }

        let finalStatus = await queue.waitUntilFinished(jobId: job.id)
        await listenerTask.value

        #expect(finalStatus == .completed)
        let recorded = await recorder.events.filter { $0.jobId == job.id }
        #expect(recorded.first?.status == .queued)
        #expect(recorded.contains { $0.status == .running && $0.stageLabel == "提取音频" })
        #expect(recorded.last?.status == .completed)
        #expect(recorded.last?.progress == 1.0)

        let persisted = try await jobRepo.fetch(id: job.id)
        #expect(persisted?.status == .completed)
        #expect(persisted?.progress == 1.0)
    }

    @Test("Cancelling running job interrupts work and marks DB cancelled")
    func cancelRunningJob() async throws {
        let db = try AppDatabase.inMemory()
        let videoRepo = GRDBVideoRepository(database: db)
        let jobRepo = GRDBJobRepository(database: db)
        let queue = JobQueue(jobRepository: jobRepo)

        let video = VideoItem(contentHash: "jq-hash-3", filePath: "/tmp/jq3.mp4", title: "JQ3")
        try await videoRepo.upsert(video)

        let recorder = EventRecorder()
        let stream = await queue.makeEventStream()
        let listenerTask = Task {
            for await event in stream {
                await recorder.append(event)
                if event.status == .cancelled {
                    break
                }
            }
        }
        try await Task.sleep(for: .milliseconds(20))

        let job = try await queue.enqueue(videoId: video.id, jobType: .asr) { reportProgress in
            await reportProgress("长耗时识别", 0.3)
            while true {
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(25))
            }
        }

        // Give the task a moment to enter the running loop before cancelling.
        try await Task.sleep(for: .milliseconds(50))
        await queue.cancel(jobId: job.id)

        let finalStatus = await queue.waitUntilFinished(jobId: job.id)
        await listenerTask.value

        #expect(finalStatus == .cancelled)
        let persisted = try await jobRepo.fetch(id: job.id)
        #expect(persisted?.status == .cancelled)
        let events = await recorder.events.filter { $0.jobId == job.id }
        #expect(events.last?.status == .cancelled)
    }

    @Test("Retry failed job increments retryCount and succeeds")
    func retryFailedJob() async throws {
        let db = try AppDatabase.inMemory()
        let videoRepo = GRDBVideoRepository(database: db)
        let jobRepo = GRDBJobRepository(database: db)
        let queue = JobQueue(jobRepository: jobRepo)

        let video = VideoItem(contentHash: "jq-hash-4", filePath: "/tmp/jq4.mp4", title: "JQ4")
        try await videoRepo.upsert(video)

        let job = try await queue.enqueue(videoId: video.id, jobType: .asr) { _ in
            throw SimulatedJobFailure()
        }

        let firstStatus = await queue.waitUntilFinished(jobId: job.id)
        #expect(firstStatus == .failed)

        let retried = try await queue.retry(jobId: job.id) { reportProgress in
            await reportProgress("重试成功", 0.9)
        }
        #expect(retried.retryCount == 1)

        let secondStatus = await queue.waitUntilFinished(jobId: job.id)
        #expect(secondStatus == .completed)

        let persisted = try await jobRepo.fetch(id: job.id)
        #expect(persisted?.retryCount == 1)
        #expect(persisted?.status == .completed)
    }

    @Test("Crash recovery marks leftover queued and running jobs as failed")
    func crashRecoveryMarksInterruptedJobsAsFailed() async throws {
        let db = try AppDatabase.inMemory()
        let videoRepo = GRDBVideoRepository(database: db)
        let jobRepo = GRDBJobRepository(database: db)
        let queue = JobQueue(jobRepository: jobRepo)

        let video = VideoItem(contentHash: "jq-hash-5", filePath: "/tmp/jq5.mp4", title: "JQ5")
        try await videoRepo.upsert(video)

        let running = AIJob(videoId: video.id, jobType: .asr, status: .running, progress: 0.4)
        let queued = AIJob(videoId: video.id, jobType: .summarize, status: .queued)
        let completed = AIJob(videoId: video.id, jobType: .chapters, status: .completed, progress: 1.0)
        try await jobRepo.create(running)
        try await jobRepo.create(queued)
        try await jobRepo.create(completed)

        try await queue.recoverInterruptedJobs()

        #expect(try await jobRepo.fetch(id: running.id)?.status == .failed)
        #expect(try await jobRepo.fetch(id: queued.id)?.status == .failed)
        #expect(try await jobRepo.fetch(id: completed.id)?.status == .completed)
    }
}
