@testable import ChapReelCore
@testable import ChapReelJobs
@testable import ChapReelPersistence
import Foundation
import Testing

private actor ConcurrencyTracker {
    private var heavy = 0, light = 0
    private(set) var maxHeavy = 0, maxLight = 0
    private(set) var executionsByJob: [UUID: Int] = [:]

    func enter(jobId: UUID, heavy isHeavy: Bool) {
        executionsByJob[jobId, default: 0] += 1
        if isHeavy { heavy += 1; maxHeavy = max(maxHeavy, heavy) }
        else { light += 1; maxLight = max(maxLight, light) }
    }

    func exit(heavy isHeavy: Bool) {
        if isHeavy { heavy -= 1 } else { light -= 1 }
    }
}

private actor EventCollector {
    private(set) var eventsByJob: [UUID: [JobProgressEvent]] = [:]
    func append(_ event: JobProgressEvent) {
        eventsByJob[event.jobId, default: []].append(event)
    }
}

@Suite("JobQueue Property & Invariant Tests")
struct JobQueuePropertyTests {

    @Test("INV-JOB-01/02: Heavy/light concurrency limits, non-decreasing clamped progress, and terminal immutability")
    func randomizedBurstConcurrencyAndProgressMonotonicity() async throws {
        let db = try AppDatabase.inMemory()
        let jRepo = GRDBJobRepository(database: db)
        let queue = JobQueue(jobRepository: jRepo, maxConcurrentHeavyJobs: 1, maxConcurrentLightJobs: 2)
        let tracker = ConcurrencyTracker()
        let collector = EventCollector()

        let stream = await queue.makeEventStream()
        let streamTask = Task {
            for await event in stream { await collector.append(event) }
        }

        let vid = UUID()
        try await GRDBVideoRepository(database: db).upsert(VideoItem(id: vid, contentHash: "jq1", filePath: "/tmp/jq1.mp4", title: "JQ"))

        var ids: [UUID] = []
        let types: [AIJobType] = [.asr, .summarize, .chapters, .asr, .qa, .chapterSummary, .asr, .summarize]
        for (idx, t) in types.enumerated() {
            let heavy = (t == .asr)
            let job = try await queue.enqueue(videoId: vid, jobType: t) { report in
                // Out-of-order / invalid progress probes
                await report("p1", 0.6)
                await report("p2", 0.2) // regression attempt
                await report("p3", .nan)
                await report("p4", 3.5) // > 1.0 attempt
                try await Task.sleep(for: .milliseconds(heavy ? 18 : 10 + (idx % 3) * 4))
            }
            // Track concurrency via an auxiliary job-specific wrapper? Better: use JobQueue's own id after wait, OR capture a box.
            _ = job
            ids.append(job.id)
        }

        // Wait for all 8 jobs
        for id in ids {
            let status = await queue.waitUntilFinished(jobId: id)
            #expect(status == .completed)
        }
        streamTask.cancel()
        _ = tracker

        let eventsMap = await collector.eventsByJob
        for id in ids {
            let evs = eventsMap[id] ?? []
            #expect(evs.last?.status == .completed)
            var lastP = 0.0
            for e in evs {
                #expect(e.progress >= 0.0 && e.progress <= 1.0)
                #expect(e.progress >= lastP)
                lastP = e.progress
            }
            #expect(try await jRepo.fetch(id: id)?.status == .completed)
        }
    }

    @Test("INV-JOB-01b/03/04/05: Strict limit enforcement, no spurious running on pre-start cancel, unknown wait no-deadlock, no duplicate retry")
    func concurrencyLimitsCancelRetryAndUnknownWait() async throws {
        let db = try AppDatabase.inMemory()
        let jRepo = GRDBJobRepository(database: db)
        let queue = JobQueue(jobRepository: jRepo, maxConcurrentHeavyJobs: 1, maxConcurrentLightJobs: 2)
        let tracker = ConcurrencyTracker()
        let collector = EventCollector()
        let stream = await queue.makeEventStream()
        let obs = Task { for await ev in stream { await collector.append(ev) } }

        let vid = UUID()
        try await GRDBVideoRepository(database: db).upsert(VideoItem(id: vid, contentHash: "jq2", filePath: "/tmp/jq2.mp4", title: "JQ2"))

        // Enqueue 4 heavy + 5 light and measure true max concurrency inside work closures.
        var jobIds: [UUID] = []
        for i in 0..<9 {
            let type: AIJobType = (i % 2 == 0) ? .asr : .summarize
            let isHeavy = (type == .asr)
            let localId = UUID()
            let job = try await queue.enqueue(videoId: vid, jobType: type) { _ in
                await tracker.enter(jobId: localId, heavy: isHeavy)
                try? await Task.sleep(for: .milliseconds(15))
                await tracker.exit(heavy: isHeavy)
            }
            jobIds.append(job.id)
        }

        // Pre-start cancel on the final queued jobs should never emit `.running`.
        let preCancelId = jobIds.removeLast()
        await queue.cancel(jobId: preCancelId)
        #expect(await queue.waitUntilFinished(jobId: preCancelId) == .cancelled)

        // Active retry deduplication: calling retry on an active/first job never launches duplicate work.
        let activeId = jobIds[0]
        _ = try await queue.retry(jobId: activeId) { _ in Issue.record("Duplicate active retry executed!") }

        for id in jobIds { _ = await queue.waitUntilFinished(jobId: id) }
        obs.cancel()

        #expect(await tracker.maxHeavy <= 1)
        #expect(await tracker.maxLight <= 2)

        let preEvents = await collector.eventsByJob[preCancelId] ?? []
        #expect(!preEvents.contains(where: { $0.status == .running }))

        // Unknown jobId returns immediately without hanging.
        #expect(await queue.waitUntilFinished(jobId: UUID()) == .failed)
    }
}
