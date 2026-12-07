@testable import ChapReelAI
import ChapReelCore
import ChapReelPersistence
import Foundation
import Testing

private actor StubLLMProvider: LLMProvider {
    let id = "stub"
    let displayName = "Stub LLM"

    private(set) var receivedRequests: [LLMRequest] = []
    private var responses: [String]

    init(responses: [String]) {
        self.responses = responses
    }

    func complete(_ request: LLMRequest) async throws -> String {
        receivedRequests.append(request)
        guard !responses.isEmpty else {
            throw LLMError.invalidResponse
        }
        return responses.removeFirst()
    }

    nonisolated func streamComplete(_ request: LLMRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish()
        }
    }
}

@Suite("VideoAnalysisPipeline & AnalysisPersistence")
struct VideoAnalysisPipelineTests {
    private func seedVideoAndCues(
        database: AppDatabase,
        cueCount: Int = 6,
        durationMs: Int64 = 120_000
    ) async throws -> (VideoItem, [SubtitleCue]) {
        let videoRepo = GRDBVideoRepository(database: database)
        let subtitleRepo = GRDBSubtitleRepository(database: database)

        let video = VideoItem(
            contentHash: "hash-\(UUID().uuidString)",
            filePath: "/tmp/swift-concurrency.mp4",
            title: "Swift Concurrency Deep Dive",
            durationMs: durationMs,
            fileSize: 2048
        )
        try await videoRepo.upsert(video)

        let track = SubtitleTrack(
            videoId: video.id,
            sourceType: .aiASR,
            language: "en",
            label: "English",
            modelName: "whisperkit",
            isActive: true
        )
        let cues = (1...cueCount).map { idx in
            SubtitleCue(
                trackId: track.id,
                seq: idx,
                startMs: Int64(idx - 1) * 18_000,
                endMs: Int64(idx) * 18_000,
                text: "Cue \(idx) discusses structured concurrency, actors, and async streams in Swift."
            )
        }
        try await subtitleRepo.saveTrack(track, cues: cues)
        let persistedCues = try await subtitleRepo.fetchCues(trackId: track.id)
        return (video, persistedCues)
    }

    @Test("Single-pass generateSummary grounds cue_seq timestamps, clamps bounds, and persists")
    func singlePassSummary() async throws {
        let db = try AppDatabase.inMemory()
        let analysisRepo = GRDBAnalysisRepository(database: db)
        let (video, cues) = try await seedVideoAndCues(database: db, cueCount: 4, durationMs: 90_000)

        let provider = StubLLMProvider(responses: [
            """
            ```json
            {
              "overview_markdown": "Covers Swift actors and task groups.",
              "key_points": [
                {"title": "Actor Isolation", "detail": "Protects mutable state.", "cue_seq": 2},
                {"title": "Out of Bounds Fallback", "detail": "Clamped cleanly.", "start_ms": 999999}
              ]
            }
            ```
            """
        ])

        let pipeline = VideoAnalysisPipeline(
            provider: provider,
            analysisRepository: analysisRepo,
            modelName: "qwen2.5:14b"
        )

        let summary = try await pipeline.generateSummary(video: video, cues: cues, language: "en")
        #expect(summary.overviewMarkdown == "Covers Swift actors and task groups.")
        #expect(summary.keyPoints.count == 2)
        #expect(summary.keyPoints[0].startMs == cues[1].startMs)
        #expect(summary.keyPoints[1].startMs == 90_000)

        let fetched = try await analysisRepo.fetchLatestSummary(videoId: video.id)
        #expect(fetched?.id == summary.id)
        #expect(fetched?.keyPoints.count == 2)
    }

    @Test("Map-Reduce generateSummary chunks long transcripts across map passes then reduces")
    func mapReduceSummary() async throws {
        let db = try AppDatabase.inMemory()
        let analysisRepo = GRDBAnalysisRepository(database: db)
        let (video, cues) = try await seedVideoAndCues(database: db, cueCount: 6, durationMs: 120_000)

        let mapChunk1 = """
        {"segment_summary":"Intro to async/await","key_points":[{"title":"Async Basics","detail":"Suspending functions","cue_seq":1}]}
        """
        let mapChunk2 = """
        {"segment_summary":"Cancellation and Sendable","key_points":[{"title":"Cancellation","detail":"Cooperative checks","cue_seq":4},{"title":"Sendable","detail":"Data race safety","cue_seq":6}]}
        """
        let reduceFinal = """
        {
          "overview_markdown": "Complete overview of Swift concurrency.",
          "key_points": [
            {"title": "Async Basics", "detail": "Suspending functions", "cue_seq": 1},
            {"title": "Cancellation", "detail": "Cooperative checks", "cue_seq": 4},
            {"title": "Sendable", "detail": "Data race safety", "cue_seq": 6}
          ]
        }
        """

        let provider = StubLLMProvider(responses: [mapChunk1, mapChunk2, reduceFinal])
        let pipeline = VideoAnalysisPipeline(
            provider: provider,
            analysisRepository: analysisRepo,
            modelName: "gpt-4o-mini",
            maxCharactersPerChunk: 360
        )

        let summary = try await pipeline.generateSummary(video: video, cues: cues, language: "en")
        let requests = await provider.receivedRequests
        #expect(requests.count == 3)
        #expect(summary.keyPoints.count == 3)
        #expect(summary.keyPoints.last?.startMs == cues[5].startMs)
    }

    @Test("generateChapters deduplicates nearby starts, clamps endMs, preserves manual chapters, and exports Markdown")
    func chaptersPreservesManualAndExportsMarkdown() async throws {
        let db = try AppDatabase.inMemory()
        let analysisRepo = GRDBAnalysisRepository(database: db)
        let (video, cues) = try await seedVideoAndCues(database: db, cueCount: 6, durationMs: 120_000)

        // Seed a manual bookmark chapter that must survive AI regeneration.
        let manualChapter = Chapter(
            videoId: video.id,
            source: .manual,
            seq: 1,
            title: "My Manual Bookmark",
            summary: "Important note",
            startMs: 50_000,
            endMs: 60_000,
            isEdited: true
        )
        try await analysisRepo.upsertChapter(manualChapter)

        let aiChaptersJSON = """
        {
          "chapters": [
            {"title": "Introduction", "summary": "Opening", "cue_seq": 1},
            {"title": "Near Duplicate", "summary": "Should be merged out", "start_ms": 1200},
            {"title": "Deep Dive", "summary": "Core concepts", "cue_seq": 3},
            {"title": "Wrap Up", "summary": "Final thoughts", "cue_seq": 6}
          ]
        }
        """
        let provider = StubLLMProvider(responses: [aiChaptersJSON])
        let pipeline = VideoAnalysisPipeline(
            provider: provider,
            analysisRepository: analysisRepo,
            modelName: "qwen2.5:14b"
        )

        let allChapters = try await pipeline.generateChapters(video: video, cues: cues, language: "en")
        let aiChapters = allChapters.filter { $0.source == .ai }
        let manualChapters = allChapters.filter { $0.source == .manual }

        #expect(manualChapters.count == 1)
        #expect(manualChapters[0].id == manualChapter.id)
        #expect(aiChapters.count == 3)
        #expect(aiChapters[0].startMs == 0)
        #expect(aiChapters[0].endMs == cues[2].startMs)
        #expect(aiChapters[2].endMs == 120_000)

        // Delete manual chapter and verify repository removal.
        try await analysisRepo.deleteChapter(id: manualChapter.id)
        let afterDelete = try await analysisRepo.fetchChapters(videoId: video.id)
        #expect(afterDelete.count == 3)

        // Verify Markdown export includes both summary & chapters.
        let summary = VideoSummary(
            videoId: video.id,
            language: "en",
            providerId: "stub",
            modelName: "qwen2.5:14b",
            overviewMarkdown: "Executive overview.",
            keyPoints: [SummaryKeyPoint(title: "Actors", detail: "Isolation model", startMs: 18_000)]
        )
        let markdown = MarkdownSummaryExporter.export(
            videoTitle: video.title,
            summary: summary,
            chapters: afterDelete
        )
        #expect(markdown.contains("# Swift Concurrency Deep Dive"))
        #expect(markdown.contains("## Key Takeaways"))
        #expect(markdown.contains("[00:18] Actors"))
        #expect(markdown.contains("## Chapters"))
        #expect(markdown.contains("Wrap Up"))
    }
}
