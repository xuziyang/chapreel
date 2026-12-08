@testable import ChapReelCore
@testable import ChapReelPersistence
import Foundation
import Testing

private struct DBPRNG {
    private var state: UInt64
    init(seed: UInt64) { self.state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func int(_ range: ClosedRange<Int>) -> Int { range.lowerBound + Int(next() % UInt64(range.upperBound - range.lowerBound + 1)) }
    mutating func bool() -> Bool { (next() & 1) == 1 }
}

@Suite("ChapReelPersistence Property & Invariant Tests")
struct PersistencePropertyTests {

    @Test("INV-DB-01: GRDBLibraryBadgeRepository.fetchAll matches per-video ground truth across randomized DBs")
    func batchBadgesMatchOracle() async throws {
        var rng = DBPRNG(seed: 0xDB_0001)
        let db = try AppDatabase.inMemory()
        let vRepo = GRDBVideoRepository(database: db)
        let sRepo = GRDBSubtitleRepository(database: db)
        let aRepo = GRDBAnalysisRepository(database: db)
        let jRepo = GRDBJobRepository(database: db)
        let bRepo = GRDBLibraryBadgeRepository(database: db)

        var expected: [UUID: LibraryVideoBadgeSnapshot] = [:]
        for idx in 0..<20 {
            let vid = UUID()
            let video = VideoItem(id: vid, contentHash: "h\(idx)", filePath: "/tmp/v\(idx).mp4", title: "V\(idx)", durationMs: 120_000)
            try await vRepo.upsert(video)

            let hasSub = rng.bool()
            if hasSub {
                let tid = UUID()
                let track = SubtitleTrack(id: tid, videoId: vid, sourceType: .aiASR, language: "en", label: "S", isActive: true)
                let cues = (0..<rng.int(1...4)).map { SubtitleCue(trackId: tid, seq: $0 + 1, startMs: Int64($0 * 1000), endMs: Int64($0 * 1000 + 500), text: "c\($0)") }
                try await sRepo.saveTrack(track, cues: cues)
            }

            let manualChaps = (0..<rng.int(0...2)).map { Chapter(videoId: vid, source: .manual, seq: $0 + 1, title: "M\($0)", startMs: Int64($0 * 5000), endMs: Int64(($0 + 1) * 5000)) }
            for ch in manualChaps { try await aRepo.upsertChapter(ch) }
            let aiCount = rng.int(0...2)
            let aiChaps = (0..<aiCount).map { Chapter(videoId: vid, source: .ai, seq: 10 + $0, title: "A\($0)", startMs: Int64($0 * 7000 + 100), endMs: Int64(($0 + 1) * 7000 + 100)) }
            if !aiChaps.isEmpty { try await aRepo.replaceChapters(videoId: vid, source: .ai, chapters: aiChaps) }

            let hasSummary = rng.bool()
            if hasSummary {
                try await aRepo.saveSummary(VideoSummary(videoId: vid, language: "en", providerId: "local", modelName: "m", overviewMarkdown: "ok"))
            }

            // Insert failed then succeeded or vice versa to test latestFailedJob logic.
            var expectedFailed: AIJob?
            let base = Date(timeIntervalSince1970: 1_000)
            if rng.bool() {
                let failed = AIJob(videoId: vid, jobType: .asr, status: .failed, errorMessage: "err", createdAt: base.addingTimeInterval(10), updatedAt: base.addingTimeInterval(10))
                try await jRepo.create(failed)
                if rng.bool() {
                    let newerOK = AIJob(videoId: vid, jobType: .asr, status: .completed, progress: 1, createdAt: base.addingTimeInterval(20), updatedAt: base.addingTimeInterval(20))
                    try await jRepo.create(newerOK)
                    expectedFailed = nil
                } else {
                    expectedFailed = failed
                }
            }
            // Non-ASR failed jobs must be ignored by library badge queries.
            let ignoredFailedLLM = AIJob(videoId: vid, jobType: .summarize, status: .failed, errorMessage: "llm err", createdAt: base.addingTimeInterval(30), updatedAt: base.addingTimeInterval(30))
            try await jRepo.create(ignoredFailedLLM)

            let allChaps = try await aRepo.fetchChapters(videoId: vid)
            expected[vid] = LibraryVideoBadgeSnapshot(hasSubtitles: hasSub, chapters: allChaps, hasSummary: hasSummary, latestFailedJob: expectedFailed)
        }

        let actualAll = try await bRepo.fetchAll()
        for (vid, exp) in expected {
            let act = actualAll[vid] ?? LibraryVideoBadgeSnapshot()
            #expect(act.hasSubtitles == exp.hasSubtitles)
            #expect(act.chapters.map(\.id) == exp.chapters.map(\.id))
            #expect(act.hasSummary == exp.hasSummary)
            #expect(act.latestFailedJob?.id == exp.latestFailedJob?.id)
            let single = try await bRepo.fetch(videoId: vid)
            #expect(single.chapters.map(\.id) == exp.chapters.map(\.id))
            #expect(single.latestFailedJob?.id == exp.latestFailedJob?.id)
        }
    }

    @Test("INV-DB-02/03/04/05/06: Sequence normalization, setActiveTrack, job monotonicity/retry reset, manual chapter survival, symlink dedup")
    func repositoryInvariants() async throws {
        let db = try AppDatabase.inMemory()
        let vRepo = GRDBVideoRepository(database: db)
        let sRepo = GRDBSubtitleRepository(database: db)
        let aRepo = GRDBAnalysisRepository(database: db)
        let jRepo = GRDBJobRepository(database: db)
        let fRepo = GRDBLibraryFolderRepository(database: db)

        // INV-DB-03: VideoRepo clamping, rate sanitization, contentHash collision upsert
        let v = VideoItem(contentHash: "sameHash", filePath: "/tmp/first.mp4", title: "First", playbackRate: -3.0)
        try await vRepo.upsert(v)
        #expect(try await vRepo.listRecent(limit: -5).isEmpty)
        let fetchedV = try #require(try await vRepo.fetch(id: v.id))
        #expect(fetchedV.playbackRate == 1.0)
        try await vRepo.upsert(VideoItem(id: UUID(), contentHash: "sameHash", filePath: "/tmp/moved.mp4", title: "Moved", playbackRate: .nan))
        let allV = try await vRepo.listAll()
        #expect(allV.count == 1 && allV[0].filePath == "/tmp/moved.mp4" && allV[0].playbackRate == 1.0)

        // INV-DB-02: normalizedSeqs + setActiveTrack missing target safety
        let vid = allV[0].id
        let t1 = SubtitleTrack(id: UUID(), videoId: vid, sourceType: .aiASR, language: "en", label: "T1", isActive: true)
        let badSeqCues = [
            SubtitleCue(trackId: t1.id, seq: 0, startMs: 2_000, endMs: 3_000, text: "B"),
            SubtitleCue(trackId: t1.id, seq: 0, startMs: 1_000, endMs: 1_500, text: "A")
        ]
        try await sRepo.saveTrack(t1, cues: badSeqCues)
        let storedCues = try await sRepo.fetchCues(trackId: t1.id)
        #expect(storedCues.map(\.seq) == [1, 2])
        #expect(storedCues.map(\.text) == ["A", "B"])
        try await sRepo.setActiveTrack(videoId: vid, trackId: UUID()) // nonexistent trackId
        #expect(try await sRepo.fetchActiveTrack(videoId: vid)?.id == t1.id)

        // INV-DB-04: JobRepository NaN/OOB clamping, terminal lock, incrementRetry reset
        let job = AIJob(videoId: vid, jobType: .summarize, status: .running, stageLabel: "work", progress: Double.nan)
        try await jRepo.create(job)
        #expect(try await jRepo.fetch(id: job.id)?.progress == 0.0)
        try await jRepo.updateProgress(jobId: job.id, status: .completed, stageLabel: "done", progress: 99.0, errorMessage: nil)
        #expect(try await jRepo.fetch(id: job.id)?.progress == 1.0)
        try await jRepo.updateProgress(jobId: job.id, status: .running, stageLabel: "stale", progress: 0.2, errorMessage: nil)
        #expect(try await jRepo.fetch(id: job.id)?.status == .completed)
        try await jRepo.incrementRetry(jobId: job.id)
        let retried = try #require(try await jRepo.fetch(id: job.id))
        #expect(retried.status == .queued && retried.progress == 0.0 && retried.stageLabel == nil && retried.retryCount == 1)

        // INV-DB-05: replaceChapters(.ai) preserves .manual; upsertChapter clamps seq/endMs
        try await aRepo.upsertChapter(Chapter(videoId: vid, source: .manual, seq: -2, title: "Manual", startMs: 5_000, endMs: 2_000))
        try await aRepo.replaceChapters(videoId: vid, source: .ai, chapters: [
            Chapter(videoId: vid, source: .ai, seq: 1, title: "AI1", startMs: 0, endMs: 4_000)
        ])
        let chs = try await aRepo.fetchChapters(videoId: vid)
        #expect(chs.count == 2)
        let man = try #require(chs.first { $0.source == .manual })
        #expect(man.seq >= 1 && man.endMs >= man.startMs)

        // INV-DB-06: Folder canonical symlink dedup
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ChapReelFolderDB-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let real = tempDir.appendingPathComponent("real", isDirectory: true)
        let link = tempDir.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        try await fRepo.add(LibraryFolder(path: real.path))
        try await fRepo.add(LibraryFolder(path: link.path))
        #expect(try await fRepo.list().count == 1)
    }
}
