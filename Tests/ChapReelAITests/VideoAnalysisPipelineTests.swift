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
    private var pendingErrors: [Error] = []

    init(responses: [String], errors: [Error] = []) {
        self.responses = responses
        self.pendingErrors = errors
    }

    func complete(_ request: LLMRequest) async throws -> String {
        receivedRequests.append(request)
        if !pendingErrors.isEmpty {
            throw pendingErrors.removeFirst()
        }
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

    @Test("Chapter generation retries with a larger completion budget after a malformed response")
    func chaptersRetriesWithLargerBudget() async throws {
        let db = try AppDatabase.inMemory()
        let analysisRepo = GRDBAnalysisRepository(database: db)
        let (video, cues) = try await seedVideoAndCues(database: db, cueCount: 6, durationMs: 120_000)

        let malformed = #"{"chapters": [{"title": "Introduction", "cue_seq": 1"#
        let valid = #"{"chapters": [{"title": "Introduction", "cue_seq": 1}]}"#
        let provider = StubLLMProvider(responses: [malformed, valid])
        let pipeline = VideoAnalysisPipeline(
            provider: provider,
            analysisRepository: analysisRepo,
            modelName: "stub-model"
        )

        let chapters = try await pipeline.generateChapters(video: video, cues: cues, language: "en")
        #expect(chapters.count == 1)

        let requests = await provider.receivedRequests
        #expect(requests.count == 2)
        #expect(requests[0].maxTokens == nil)
        #expect(requests[1].maxTokens == 8192)
    }

    @Test("Chapter generation escalates above defaultMaxTokens instead of shrinking on retry")
    func chaptersEscalateAboveDefaultMaxTokens() async throws {
        let db = try AppDatabase.inMemory()
        let analysisRepo = GRDBAnalysisRepository(database: db)
        let (video, cues) = try await seedVideoAndCues(database: db, cueCount: 6, durationMs: 120_000)

        let valid = #"{"chapters": [{"title": "Introduction", "cue_seq": 1}]}"#
        let provider = StubLLMProvider(
            responses: [valid],
            errors: [LLMError.reasoningBudgetExhausted]
        )
        let pipeline = VideoAnalysisPipeline(
            provider: provider,
            analysisRepository: analysisRepo,
            modelName: "stub-model",
            defaultMaxTokens: 16_384
        )

        let chapters = try await pipeline.generateChapters(video: video, cues: cues, language: "en")
        #expect(chapters.count == 1)

        let requests = await provider.receivedRequests
        #expect(requests.count == 2)
        #expect(requests[0].maxTokens == nil)
        #expect(requests[1].maxTokens == 32_768)
    }

    @Test("HTTP 429 rate-limit mentioning reasoning and tokens stays on backoff retry without escalating maxTokens")
    func http429DoesNotMisclassifyAsBudgetExhaustion() async throws {
        let db = try AppDatabase.inMemory()
        let analysisRepo = GRDBAnalysisRepository(database: db)
        let (video, cues) = try await seedVideoAndCues(database: db, cueCount: 6, durationMs: 120_000)

        let rateLimitMsg = "Rate limit exceeded for reasoning model: 40000 tokens per minute"
        let provider = StubLLMProvider(
            responses: [],
            errors: [
                LLMError.httpError(statusCode: 429, message: rateLimitMsg),
                LLMError.httpError(statusCode: 429, message: rateLimitMsg),
                LLMError.httpError(statusCode: 429, message: rateLimitMsg)
            ]
        )
        let pipeline = VideoAnalysisPipeline(
            provider: provider,
            analysisRepository: analysisRepo,
            modelName: "stub-model"
        )

        await #expect(throws: LLMError.httpError(statusCode: 429, message: rateLimitMsg)) {
            _ = try await pipeline.generateChapters(video: video, cues: cues, language: "en")
        }

        let requests = await provider.receivedRequests
        #expect(requests.count == 3)
        #expect(requests.allSatisfy { $0.maxTokens == nil })
    }

    @Test("Chapter generation escalates maxTokens when a gateway reports budget exhaustion as HTTP 502")
    func chaptersEscalateBudgetOnGatewayReportedExhaustion() async throws {
        let db = try AppDatabase.inMemory()
        let analysisRepo = GRDBAnalysisRepository(database: db)
        let (video, cues) = try await seedVideoAndCues(database: db, cueCount: 6, durationMs: 120_000)

        // OpenCode Go reports a reasoning model that spent the whole max_tokens budget on hidden
        // reasoning as HTTP 502 plain text (not finish_reason="length"), so the retry loop must
        // recognize the message and retry with a doubled budget instead of repeating the same one.
        let gatewayMessage = "OpenCode Go: an empty reply (the model answered nothing; try again) — cut at its length, the whole output spent on reasoning (the request's limit was 4096 tokens: raise max_tokens in the agent, or ask for less reasoning)"
        let valid = #"{"chapters": [{"title": "Introduction", "cue_seq": 1}]}"#
        let provider = StubLLMProvider(
            responses: [valid],
            errors: [LLMError.httpError(statusCode: 502, message: gatewayMessage)]
        )
        let pipeline = VideoAnalysisPipeline(
            provider: provider,
            analysisRepository: analysisRepo,
            modelName: "stub-model"
        )

        let chapters = try await pipeline.generateChapters(video: video, cues: cues, language: "en")
        #expect(chapters.count == 1)

        let requests = await provider.receivedRequests
        #expect(requests.count == 2)
        #expect(requests[0].maxTokens == nil)
        #expect(requests[1].maxTokens == 8192)
    }

    @Test("Chapter summary updates one chapter, keeps manual source, and leaves the others untouched")
    func chapterSummaryUpdatesOnlyTheRequestedChapter() async throws {
        let db = try AppDatabase.inMemory()
        let analysisRepo = GRDBAnalysisRepository(database: db)
        let (video, cues) = try await seedVideoAndCues(database: db, cueCount: 4, durationMs: 120_000)

        let target = Chapter(
            videoId: video.id,
            source: .manual,
            seq: 1,
            title: "Actors",
            summary: "one line",
            startMs: 0,
            endMs: 36_000
        )
        let other = Chapter(
            videoId: video.id,
            source: .ai,
            seq: 2,
            title: "Later",
            summary: "keep me",
            startMs: 36_000,
            endMs: 120_000
        )
        try await analysisRepo.upsertChapter(target)
        try await analysisRepo.upsertChapter(other)

        let provider = StubLLMProvider(responses: [
            #"{"summary_markdown":"Actors isolate mutable state, then the chapter moves into tasks."}"#
        ])
        let pipeline = VideoAnalysisPipeline(
            provider: provider,
            analysisRepository: analysisRepo,
            modelName: "qwen2.5:14b"
        )

        let updated = try await pipeline.generateChapterSummaries(
            video: video,
            chapters: [target, other],
            cues: cues,
            language: "zh",
            chapterId: target.id
        )
        let savedTarget = try #require(updated.first { $0.id == target.id })
        let savedOther = try #require(updated.first { $0.id == other.id })
        #expect(savedTarget.summary == "Actors isolate mutable state, then the chapter moves into tasks.")
        #expect(savedTarget.source == .manual)
        #expect(savedOther.summary == "keep me")
        #expect(await provider.receivedRequests.count == 1)
    }

    @Test("Answers ground cue_seq, drop unknown cues, and clamp fallback timestamps")
    func answerQuestionGroundsCitations() async throws {
        let db = try AppDatabase.inMemory()
        let analysisRepo = GRDBAnalysisRepository(database: db)
        let (video, cues) = try await seedVideoAndCues(database: db, cueCount: 4, durationMs: 90_000)
        let provider = StubLLMProvider(responses: [
            """
            {
              "answer_markdown": "Actors isolate mutable state.",
              "citations": [
                {"cue_seq": 2, "quote": "actors"},
                {"cue_seq": 99, "quote": "missing"},
                {"start_ms": 999999, "quote": "tail"}
              ]
            }
            """
        ])
        let pipeline = VideoAnalysisPipeline(
            provider: provider,
            analysisRepository: analysisRepo,
            modelName: "qwen2.5:14b"
        )

        let exchange = try await pipeline.answerQuestion(
            video: video,
            question: "What do actors do?",
            cues: cues,
            chapters: [],
            language: "en"
        )
        #expect(exchange.answerMarkdown == "Actors isolate mutable state.")
        #expect(exchange.citations.count == 2)
        #expect(exchange.citations[0].startMs == cues[1].startMs)
        #expect(exchange.citations[0].cueSeq == 2)
        #expect(exchange.citations[1].startMs == 90_000)
        #expect(exchange.citations[1].cueSeq == nil)
    }

    @Test("Question context prefers keyword hits and Chinese bigrams over unrelated lines")
    func questionContextSelection() {
        let trackId = UUID()
        let english = [
            SubtitleCue(
                trackId: trackId,
                seq: 1,
                startMs: 0,
                endMs: 10_000,
                text: "The weather today is mild and cloudy over the wide bay."
            ),
            SubtitleCue(
                trackId: trackId,
                seq: 2,
                startMs: 10_000,
                endMs: 20_000,
                text: "Swift actors isolate mutable state."
            ),
            SubtitleCue(
                trackId: trackId,
                seq: 3,
                startMs: 20_000,
                endMs: 30_000,
                text: "Actor isolation prevents data races."
            ),
            SubtitleCue(
                trackId: trackId,
                seq: 4,
                startMs: 30_000,
                endMs: 40_000,
                text: "This segment is about cooking a vegetable soup from scratch with onions."
            )
        ]
        let selected = VideoAnalysisPipeline.selectCuesForQuestion(
            question: "How do actors isolate state?",
            cues: english,
            chapters: [],
            focusMs: nil,
            maxCharacters: 110
        )
        let seqs = Set(selected.map(\.seq))
        #expect(seqs.contains(2))
        #expect(seqs.contains(3))
        #expect(!seqs.contains(4))

        let chinese = [
            SubtitleCue(
                trackId: trackId,
                seq: 1,
                startMs: 0,
                endMs: 10_000,
                text: "今天天气不错，我们先看一下目录。这里是一段完全无关的开场白内容。"
            ),
            SubtitleCue(
                trackId: trackId,
                seq: 2,
                startMs: 10_000,
                endMs: 20_000,
                text: "演员隔离用来保护可变状态，避免数据竞争。"
            )
        ]
        let chineseHits = VideoAnalysisPipeline.selectCuesForQuestion(
            question: "演员隔离是什么",
            cues: chinese,
            chapters: [],
            focusMs: nil,
            maxCharacters: 50
        )
        #expect(chineseHits.map(\.seq) == [2])
    }

    @Test("Endpoint defaults tune chapter chunk budget and concurrency for local vs cloud")
    func endpointDefaultsForChaptering() {
        #expect(VideoAnalysisPipeline.defaultChapterChunkCharacters(isLocalEndpoint: true) == 20_000)
        #expect(VideoAnalysisPipeline.defaultChapterChunkCharacters(isLocalEndpoint: false) == 48_000)
        #expect(VideoAnalysisPipeline.defaultMaxConcurrentRequests(isLocalEndpoint: true) == 1)
        #expect(VideoAnalysisPipeline.defaultMaxConcurrentRequests(isLocalEndpoint: false) == 4)
    }

    @Test("Context window overrides scale chapter chunk budget with sane bounds")
    func chapterChunkCharactersScaleWithContextWindow() {
        #expect(VideoAnalysisPipeline.chapterChunkCharacters(isLocalEndpoint: false, contextWindowTokens: nil) == 48_000)
        #expect(VideoAnalysisPipeline.chapterChunkCharacters(isLocalEndpoint: true, contextWindowTokens: 0) == 20_000)
        // 1M-token window: 75% usable, most videos fit a single chaptering call.
        #expect(VideoAnalysisPipeline.chapterChunkCharacters(isLocalEndpoint: false, contextWindowTokens: 1_000_000) == 750_000)
        // Small windows still get a usable (not collapsed) budget.
        #expect(VideoAnalysisPipeline.chapterChunkCharacters(isLocalEndpoint: true, contextWindowTokens: 8_192) == 6_144)
        // Absurdly large windows are capped so prompts stay bounded.
        #expect(VideoAnalysisPipeline.chapterChunkCharacters(isLocalEndpoint: false, contextWindowTokens: 100_000_000) == 4_000_000)
    }

    @Test("LLMConfiguration persists contextWindowTokens and decodes legacy JSON without it")
    func llmConfigurationContextWindowCodable() throws {
        let config = LLMConfiguration(kind: .openAICompatible, baseURL: URL(string: "https://api.example.com/v1")!, modelName: "m", contextWindowTokens: 1_000_000)
        let decoded = try JSONDecoder().decode(LLMConfiguration.self, from: JSONEncoder().encode(config))
        #expect(decoded.contextWindowTokens == 1_000_000)

        let legacy = Data(#"{"kind":"openai_compatible","baseURL":"https:\/\/api.example.com\/v1","modelName":"m","maxTokens":4096}"#.utf8)
        #expect(try JSONDecoder().decode(LLMConfiguration.self, from: legacy).contextWindowTokens == nil)
    }

    @Test("Custom chaptering instructions wrap, trim, and cap at 2000 characters")
    func customInstructionBlockFormatting() {
        #expect(VideoAnalysisPipeline.customInstructionBlock("") == "")
        #expect(VideoAnalysisPipeline.customInstructionBlock("   \n  ") == "")
        let block = VideoAnalysisPipeline.customInstructionBlock("  按技术主题划分  ")
        #expect(block.contains("Additional user instructions for chaptering"))
        #expect(block.contains("按技术主题划分"))
        #expect(VideoAnalysisPipeline.customInstructionBlock(String(repeating: "a", count: 5_000)).count < 2_200)
    }

    @Test("Single-chunk generateChapters injects custom instructions into the prompt")
    func singleChunkChaptersInjectCustomInstructions() async throws {
        let db = try AppDatabase.inMemory()
        let analysisRepo = GRDBAnalysisRepository(database: db)
        let (video, cues) = try await seedVideoAndCues(database: db, cueCount: 4, durationMs: 90_000)

        let aiChaptersJSON = #"{"chapters":[{"title":"Introduction","summary":"Opening","cue_seq":1},{"title":"Wrap Up","summary":"Final thoughts","cue_seq":4}]}"#
        let provider = StubLLMProvider(responses: [aiChaptersJSON])
        let pipeline = VideoAnalysisPipeline(
            provider: provider,
            analysisRepository: analysisRepo,
            modelName: "qwen2.5:14b"
        )

        _ = try await pipeline.generateChapters(
            video: video, cues: cues, language: "en",
            customInstructions: "按技术主题划分，标题使用英文"
        )
        let received = await provider.receivedRequests
        #expect(received.count == 1)
        let prompt = received[0].userPrompt
        #expect(prompt.contains("Additional user instructions for chaptering"))
        #expect(prompt.contains("按技术主题划分，标题使用英文"))
        // Instructions land before the transcript block so they carry more weight.
        try #require(prompt.contains("按技术主题划分") && prompt.contains("Transcript:"))
        let instructionIdx = prompt.firstIndex(of: "按") ?? prompt.startIndex
        #expect(prompt[..<instructionIdx].contains("Transcript:") == false)
    }

    @Test("Multi-chunk generateChapters injects custom instructions into every map and reduce pass")
    func multiChunkChaptersInjectCustomInstructions() async throws {
        let db = try AppDatabase.inMemory()
        let analysisRepo = GRDBAnalysisRepository(database: db)
        let (video, cues) = try await seedVideoAndCues(database: db, cueCount: 16, durationMs: 360_000)
        let chunks = TranscriptChunker.chunkForChaptering(cues: cues, maxCharactersPerChunk: 400, overlapBlockCount: 1)
        #expect(chunks.count >= 4)

        let instructions = "Focus on architecture topics; titles in English."
        let provider = ConcurrentStubLLMProvider(delayMs: 10) { request in
            // Every map (and, if reached, reduce) pass must carry the user's instructions.
            #expect(request.userPrompt.contains("Additional user instructions for chaptering"))
            #expect(request.userPrompt.contains(instructions))
            return #"{"chapters":[{"title":"Topic Block","summary":"s","cue_seq":1}]}"#
        }
        let pipeline = VideoAnalysisPipeline(
            provider: provider,
            analysisRepository: analysisRepo,
            modelName: "gpt-4o-mini",
            chapterMaxCharactersPerChunk: 400,
            maxConcurrentRequests: 2
        )

        _ = try await pipeline.generateChapters(video: video, cues: cues, language: "en", customInstructions: instructions)
    }

    @Test("Multi-chunk generateChapters runs Map concurrently and skips Reduce when candidates are clean")
    func multiChunkChaptersConcurrentAndSkipsReduce() async throws {
        let db = try AppDatabase.inMemory()
        let analysisRepo = GRDBAnalysisRepository(database: db)
        let (video, cues) = try await seedVideoAndCues(database: db, cueCount: 16, durationMs: 360_000)
        let chunks = TranscriptChunker.chunkForChaptering(cues: cues, maxCharactersPerChunk: 400, overlapBlockCount: 1)
        #expect(chunks.count >= 4)
        #expect(chunks[0].cues.count >= 3)

        let seg1MidSeq = chunks[0].cues[2].seq
        let seg2MidSeq = chunks[1].cues[chunks[1].cues.count - 1].seq
        let segLastSeq = chunks.last!.cues.last!.seq

        let provider = ConcurrentStubLLMProvider(delayMs: 30) { request in
            if request.userPrompt.contains("Segment 1 of") {
                return #"{"chapters":[{"title":"Opening Setup","summary":"Intro","cue_seq":1},{"title":"Core Concepts","summary":"Main idea","cue_seq":\#(seg1MidSeq)}]}"#
            }
            if request.userPrompt.contains("Segment 2 of") {
                return #"{"chapters":[{"title":"Deep Architecture","summary":"System design","cue_seq":\#(seg2MidSeq)}]}"#
            }
            if request.userPrompt.contains("Segment \(chunks.count) of") {
                return #"{"chapters":[{"title":"Final Takeaways","summary":"Summary","cue_seq":\#(segLastSeq)}]}"#
            }
            return #"{"chapters":[]}"#
        }

        let pipeline = VideoAnalysisPipeline(
            provider: provider,
            analysisRepository: analysisRepo,
            modelName: "gpt-4o-mini",
            chapterMaxCharactersPerChunk: 400,
            maxConcurrentRequests: 4
        )

        let chapters = try await pipeline.generateChapters(video: video, cues: cues, language: "en")
        let stats = await provider.stats()
        #expect(stats.totalRequests == chunks.count) // Reduce skipped!
        #expect(stats.maxInFlight >= 2) // Ran concurrently!
        #expect(chapters.map(\.title) == ["Opening Setup", "Core Concepts", "Deep Architecture", "Final Takeaways"])
        #expect(chapters.map(\.seq) == [1, 2, 3, 4])
    }

    @Test("Chapter count is uncapped: >14 clean map candidates still skip Reduce")
    func moreThanFourteenCleanCandidatesSkipReduce() async throws {
        let db = try AppDatabase.inMemory()
        let analysisRepo = GRDBAnalysisRepository(database: db)
        let (video, cues) = try await seedVideoAndCues(database: db, cueCount: 40, durationMs: 720_000)
        let chunks = TranscriptChunker.chunkForChaptering(cues: cues, maxCharactersPerChunk: 400, overlapBlockCount: 1)
        #expect(chunks.count >= 6)

        // Each segment reports every cue from its middle onward: no seam collisions, unique
        // titles, >14 total candidates — previously that count alone forced a Reduce pass.
        let provider = ConcurrentStubLLMProvider(delayMs: 10) { request in
            guard let marker = request.userPrompt.range(of: "Segment "),
                  let numberEnd = request.userPrompt[marker.upperBound...].firstIndex(where: { !$0.isNumber }),
                  let segmentIndex = Int(request.userPrompt[marker.upperBound..<numberEnd]),
                  (1...chunks.count).contains(segmentIndex) else {
                return #"{"chapters":[]}"#
            }
            let keptCues = chunks[segmentIndex - 1].cues.dropFirst(2)
            let items = keptCues.map { cue in
                #"{"title":"Topic Cue \#(cue.seq)","summary":"Transition","cue_seq":\#(cue.seq)}"#
            }.joined(separator: ",")
            return #"{"chapters":[\#(items)]}"#
        }

        let pipeline = VideoAnalysisPipeline(
            provider: provider,
            analysisRepository: analysisRepo,
            modelName: "gpt-4o-mini",
            chapterMaxCharactersPerChunk: 400,
            maxConcurrentRequests: 4
        )

        let chapters = try await pipeline.generateChapters(video: video, cues: cues, language: "en")
        let stats = await provider.stats()
        #expect(stats.totalRequests == chunks.count) // No Reduce pass despite >14 chapters
        #expect(chapters.count > 14)
        #expect(Set(chapters.map(\.title)).count == chapters.count)
    }

    @Test("Multi-chunk generateChapters runs Reduce when seam collisions or duplicate titles occur")
    func multiChunkChaptersRunsReduceOnSeamOrDuplicates() async throws {
        let db = try AppDatabase.inMemory()
        let analysisRepo = GRDBAnalysisRepository(database: db)
        let (video, cues) = try await seedVideoAndCues(database: db, cueCount: 12, durationMs: 250_000)
        let chunks = TranscriptChunker.chunkForChaptering(cues: cues, maxCharactersPerChunk: 240, overlapBlockCount: 1)
        #expect(chunks.count >= 2)

        let chunk2FirstSeq = chunks[1].cues.first!.seq
        let provider = ConcurrentStubLLMProvider(delayMs: 15) { request in
            if request.userPrompt.contains("Segment 1 of") {
                return #"{"chapters":[{"title":"Topic A","summary":"Start","cue_seq":1}]}"#
            }
            if request.userPrompt.contains("Segment 2 of") {
                // Starts right at chunk 2's boundary -> seam collision triggers Reduce
                return #"{"chapters":[{"title":"Topic A","summary":"Duplicate title","cue_seq":\#(chunk2FirstSeq)}]}"#
            }
            if request.userPrompt.contains("Merge overlapping") {
                return #"{"chapters":[{"title":"Consolidated Start","cue_seq":1},{"title":"Consolidated Part 2","cue_seq":\#(chunk2FirstSeq)}]}"#
            }
            return #"{"chapters":[]}"#
        }

        let pipeline = VideoAnalysisPipeline(
            provider: provider,
            analysisRepository: analysisRepo,
            modelName: "gpt-4o-mini",
            chapterMaxCharactersPerChunk: 240,
            maxConcurrentRequests: 4
        )

        let chapters = try await pipeline.generateChapters(video: video, cues: cues, language: "en")
        let stats = await provider.stats()
        #expect(stats.totalRequests == chunks.count + 1) // Reduce ran!
        #expect(chapters.map(\.title) == ["Consolidated Start", "Consolidated Part 2"])
    }

    @Test("generateChapterSummaries runs concurrently across chapters and persists all summaries")
    func concurrentChapterSummaries() async throws {
        let db = try AppDatabase.inMemory()
        let analysisRepo = GRDBAnalysisRepository(database: db)
        let (video, cues) = try await seedVideoAndCues(database: db, cueCount: 6, durationMs: 120_000)

        let ch1 = Chapter(videoId: video.id, source: .ai, seq: 1, title: "Part One", startMs: 0, endMs: 36_000)
        let ch2 = Chapter(videoId: video.id, source: .ai, seq: 2, title: "Part Two", startMs: 36_000, endMs: 72_000)
        let ch3 = Chapter(videoId: video.id, source: .ai, seq: 3, title: "Part Three", startMs: 72_000, endMs: 120_000)
        try await analysisRepo.replaceChapters(videoId: video.id, source: .ai, chapters: [ch1, ch2, ch3])

        let provider = ConcurrentStubLLMProvider(delayMs: 30) { request in
            if request.userPrompt.contains("Part One") { return #"{"summary_markdown":"Summary 1"}"# }
            if request.userPrompt.contains("Part Two") { return #"{"summary_markdown":"Summary 2"}"# }
            return #"{"summary_markdown":"Summary 3"}"#
        }

        let pipeline = VideoAnalysisPipeline(
            provider: provider,
            analysisRepository: analysisRepo,
            modelName: "gpt-4o-mini",
            maxConcurrentRequests: 3
        )

        let updated = try await pipeline.generateChapterSummaries(video: video, chapters: [ch1, ch2, ch3], cues: cues, language: "en")
        let stats = await provider.stats()
        #expect(stats.totalRequests == 3)
        #expect(stats.maxInFlight >= 2)
        #expect(updated.map(\.summary) == ["Summary 1", "Summary 2", "Summary 3"])
    }
}

private actor ConcurrentStubLLMProvider: LLMProvider {
    let id = "concurrent-stub"
    let displayName = "Concurrent Stub"

    private let delayMs: UInt64
    private let responder: @Sendable (LLMRequest) -> String
    private var inFlight = 0
    private var maxInFlight = 0
    private var totalRequests = 0

    init(delayMs: UInt64, responder: @escaping @Sendable (LLMRequest) -> String) {
        self.delayMs = delayMs
        self.responder = responder
    }

    func complete(_ request: LLMRequest) async throws -> String {
        totalRequests += 1
        inFlight += 1
        maxInFlight = max(maxInFlight, inFlight)
        defer { inFlight -= 1 }
        try await Task.sleep(for: .milliseconds(Int(delayMs)))
        return responder(request)
    }

    nonisolated func streamComplete(_ request: LLMRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func stats() -> (totalRequests: Int, maxInFlight: Int) {
        (totalRequests, maxInFlight)
    }
}
