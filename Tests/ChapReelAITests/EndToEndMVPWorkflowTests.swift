@testable import ChapReelAI
import ChapReelCore
import ChapReelJobs
import ChapReelPersistence
import Foundation
import Testing

private actor WorkflowStubLLMProvider: LLMProvider {
    let id = "ollama"
    let displayName = "Workflow Stub Ollama"

    private var summaryJSON: String
    private var chaptersJSON: String
    private var qaJSON: String

    init(summaryJSON: String, chaptersJSON: String, qaJSON: String) {
        self.summaryJSON = summaryJSON
        self.chaptersJSON = chaptersJSON
        self.qaJSON = qaJSON
    }

    func complete(_ request: LLMRequest) async throws -> String {
        if request.systemPrompt?.contains("logical chapters") ?? false {
            return chaptersJSON
        }
        if request.systemPrompt?.contains("answer questions") ?? false {
            return qaJSON
        }
        return summaryJSON
    }

    nonisolated func streamComplete(_ request: LLMRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish()
        }
    }
}

@Suite("End-to-End MVP Workflow")
struct EndToEndMVPWorkflowTests {
    @Test("Full offline MVP workflow: persistence, timeline sync, edit, direct LLM summary/chapters/Q&A, manual edit, export, resume")
    func fullOfflineMVPWorkflow() async throws {
        // 1. Initialize in-memory SQLite repositories.
        let database = try AppDatabase.inMemory()
        let videoRepo = GRDBVideoRepository(database: database)
        let subtitleRepo = GRDBSubtitleRepository(database: database)
        let analysisRepo = GRDBAnalysisRepository(database: database)
        let jobRepo = GRDBJobRepository(database: database)

        // 2. Persist a video and AI-generated subtitle cues.
        let video = VideoItem(
            contentHash: "e2e-hash-\(UUID().uuidString)",
            filePath: "/tmp/mvp-lecture.mkv",
            title: "ChapReel MVP Architecture Lecture",
            durationMs: 120_000,
            fileSize: 4096
        )
        try await videoRepo.upsert(video)

        let track = SubtitleTrack(
            videoId: video.id,
            sourceType: .aiASR,
            language: "en",
            label: "English (WhisperKit)",
            modelName: "whisperkit-large-v3",
            isActive: true
        )
        let initialCues = [
            SubtitleCue(trackId: track.id, seq: 1, startMs: 0, endMs: 15_000, text: "Welcome to native macOS video engineering."),
            SubtitleCue(trackId: track.id, seq: 2, startMs: 20_000, endMs: 42_000, text: "First we explore libmpv hardware decoding."),
            SubtitleCue(trackId: track.id, seq: 3, startMs: 45_000, endMs: 75_000, text: "Next we benchmark WhisperKit on Apple Neural Engine."),
            SubtitleCue(trackId: track.id, seq: 4, startMs: 80_000, endMs: 115_000, text: "Finally we synthesize structured chapters and Markdown notes.")
        ]
        try await subtitleRepo.saveTrack(track, cues: initialCues)

        // 3. Edit a cue inline and verify timeline sync + keyword search.
        var savedCues = try await subtitleRepo.fetchCues(trackId: track.id)
        #expect(savedCues.count == 4)
        let secondCueId = try #require(savedCues[1].id)
        try await subtitleRepo.updateCueText(
            cueId: secondCueId,
            text: "First we explore libmpv hardware VideoToolbox decoding."
        )
        savedCues = try await subtitleRepo.fetchCues(trackId: track.id)
        let timeline = SubtitleTimelineIndex(cues: savedCues)
        #expect(timeline.activeCue(atMs: 25_000)?.seq == 2)
        #expect(timeline.activeCue(atMs: 25_000)?.isEdited == true)
        #expect(timeline.filter(query: "VideoToolbox").count == 1)

        // 4. Run VideoAnalysisPipeline directly for summary, chapters, and Q&A without JobQueue.
        let cuesSnapshot = savedCues
        let stubProvider = WorkflowStubLLMProvider(
            summaryJSON: """
            {
              "overview_markdown": "Covers native playback with libmpv, ANE WhisperKit transcription, and local SQLite persistence.",
              "key_points": [
                {"title": "Hardware Decoding", "detail": "Uses libmpv VideoToolbox.", "cue_seq": 2},
                {"title": "Offline Transcription", "detail": "Runs WhisperKit on ANE.", "cue_seq": 3}
              ]
            }
            """,
            chaptersJSON: """
            {
              "chapters": [
                {"title": "Introduction", "summary": "Course overview", "cue_seq": 1},
                {"title": "Playback Engine", "summary": "libmpv setup", "cue_seq": 2},
                {"title": "Local ASR & AI", "summary": "WhisperKit & LLM", "cue_seq": 3}
              ]
            }
            """,
            qaJSON: """
            {
              "answer_markdown": "WhisperKit runs on Apple Neural Engine at 00:45.",
              "citations": [
                {"cue_seq": 3, "quote": "WhisperKit on Apple Neural Engine"}
              ]
            }
            """
        )

        let pipeline = VideoAnalysisPipeline(
            provider: stubProvider,
            analysisRepository: analysisRepo,
            modelName: "qwen2.5:14b"
        )
        let generatedSummary = try await pipeline.generateSummary(
            video: video,
            cues: cuesSnapshot,
            language: "en"
        )
        let generatedChapters = try await pipeline.generateChapters(
            video: video,
            cues: cuesSnapshot,
            language: "en"
        )
        let qaExchange = try await pipeline.answerQuestion(
            video: video,
            question: "Where does WhisperKit run?",
            cues: cuesSnapshot,
            chapters: generatedChapters,
            language: "en"
        )
        #expect(!generatedSummary.overviewMarkdown.isEmpty)
        #expect(generatedChapters.count == 3)
        #expect(qaExchange.citations.first?.cueSeq == 3)
        #expect(try await jobRepo.list(videoId: video.id).isEmpty)

        // 5. Add a manual chapter, verify coexistence with AI chapters, and delete one chapter.
        let manualChapter = Chapter(
            videoId: video.id,
            source: .manual,
            seq: 4,
            title: "Custom Export Walkthrough",
            summary: "Manual bookmark",
            startMs: 90_000,
            endMs: 120_000,
            isEdited: true
        )
        try await analysisRepo.upsertChapter(manualChapter)

        var allChapters = try await analysisRepo.fetchChapters(videoId: video.id)
        #expect(allChapters.count == 4)
        #expect(allChapters.contains(where: { $0.id == manualChapter.id }))

        if let firstAI = allChapters.first(where: { $0.source == .ai }) {
            try await analysisRepo.deleteChapter(id: firstAI.id)
        }
        allChapters = try await analysisRepo.fetchChapters(videoId: video.id)
        #expect(allChapters.count == 3)

        // 6. Export SRT, VTT, TXT, and Markdown formats.
        let summary = try #require(try await analysisRepo.fetchLatestSummary(videoId: video.id))
        let srt = SRTCodec.export(savedCues)
        let vtt = VTTExporter.export(savedCues)
        let txt = TXTExporter.export(savedCues, includeTimestamps: true)
        let markdown = MarkdownSummaryExporter.export(
            videoTitle: video.title,
            summary: summary,
            chapters: allChapters
        )

        #expect(srt.contains("00:00:20,000 --> 00:00:42,000"))
        #expect(vtt.hasPrefix("WEBVTT"))
        #expect(txt.contains("[00:45]"))
        #expect(markdown.contains("## Key Takeaways"))
        #expect(markdown.contains("Custom Export Walkthrough"))

        // 7. Save playback progress and verify resume clamping behavior.
        try await videoRepo.updatePlaybackProgress(
            videoId: video.id,
            positionMs: 48_500,
            rate: 1.5,
            playedAt: Date()
        )
        let reloadedVideo = try #require(try await videoRepo.fetch(id: video.id))
        #expect(reloadedVideo.lastPositionMs == 48_500)
        #expect(reloadedVideo.playbackRate == 1.5)
        #expect(
            MediaFileTypes.resumePositionMs(
                lastPositionMs: reloadedVideo.lastPositionMs,
                durationMs: reloadedVideo.durationMs
            ) == 48_500
        )
        #expect(
            MediaFileTypes.resumePositionMs(
                lastPositionMs: 118_500,
                durationMs: reloadedVideo.durationMs
            ) == 0
        )
    }
}
