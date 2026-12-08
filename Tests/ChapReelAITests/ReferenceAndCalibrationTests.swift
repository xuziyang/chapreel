@testable import ChapReelAI
import ChapReelCore
import ChapReelPersistence
import CoreGraphics
import CoreText
import Foundation
import Testing

private struct MockReferenceHTTPTransport: HTTPTransport {
    let handler: @Sendable (URLRequest) throws -> HTTPResponseData

    func data(for request: URLRequest) async throws -> HTTPResponseData {
        try handler(request)
    }

    func lineStream(for request: URLRequest) async throws -> (Int, AsyncThrowingStream<String, Error>) {
        (200, AsyncThrowingStream { $0.finish() })
    }
}

private actor CapturingLLMProvider: LLMProvider {
    let id = "stub"
    let displayName = "Capturing Stub"

    private(set) var requests: [LLMRequest] = []
    private var responses: [String]

    init(responses: [String]) {
        self.responses = responses
    }

    func complete(_ request: LLMRequest) async throws -> String {
        requests.append(request)
        guard !responses.isEmpty else { throw LLMError.invalidResponse }
        return responses.removeFirst()
    }

    nonisolated func streamComplete(_ request: LLMRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

@Suite("Reference Materials & Subtitle Calibration")
struct ReferenceAndCalibrationTests {

    @Test("ReferenceMaterialExtractor reads Markdown, TXT, PDF, and HTML/Markdown URLs and validates errors")
    func extractorHandlesAllSupportedSources() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChapReelRefTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let videoId = UUID()
        let extractor = ReferenceMaterialExtractor(transport: MockReferenceHTTPTransport { request in
            let urlStr = request.url?.absoluteString ?? ""
            if urlStr.contains("404") {
                return HTTPResponseData(statusCode: 404, data: Data("Not Found".utf8))
            }
            if urlStr.contains("notes.md") {
                return HTTPResponseData(statusCode: 200, data: Data("# Remote Markdown\n\nBody with GRDB details.".utf8))
            }
            let html = """
            <!doctype html>
            <html>
            <head><title>Swift Actors &amp; Concurrency</title><style>.x{color:red}</style></head>
            <body>
              <script>console.log("ignore me")</script>
              <h1>Swift Actors</h1>
              <p>Actor isolation prevents data races &mdash; safely.</p>
            </body>
            </html>
            """
            return HTTPResponseData(statusCode: 200, data: Data(html.utf8))
        })

        // 1. Markdown file
        let mdURL = tempDir.appendingPathComponent("lecture.md")
        try "# Lecture Notes\n\nSwift 6 Sendable rules.\n\n\nSecond paragraph.".write(to: mdURL, atomically: true, encoding: .utf8)
        let mdRef = try extractor.extractFromFile(url: mdURL, videoId: videoId)
        #expect(mdRef.kind == .markdown)
        #expect(mdRef.title == "Lecture Notes")
        #expect(mdRef.extractedText.contains("Swift 6 Sendable rules."))

        // 2. TXT file
        let txtURL = tempDir.appendingPathComponent("glossary.txt")
        try "WhisperKit\nlibmpv\nVideoToolbox".write(to: txtURL, atomically: true, encoding: .utf8)
        let txtRef = try extractor.extractFromFile(url: txtURL, videoId: videoId)
        #expect(txtRef.kind == .text)
        #expect(txtRef.title == "glossary")
        #expect(txtRef.extractedText.contains("VideoToolbox"))

        // 3. Real PDF file generated via CoreGraphics + CoreText
        let pdfURL = tempDir.appendingPathComponent("slides.pdf")
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let consumer = try #require(CGDataConsumer(url: pdfURL as CFURL))
        let pdfCtx = try #require(CGContext(consumer: consumer, mediaBox: &box, [kCGPDFContextTitle: "PDF Spec Title"] as CFDictionary))
        pdfCtx.beginPDFPage(nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "Swift Concurrency and Actor Isolation Reference"))
        pdfCtx.textPosition = CGPoint(x: 72, y: 700)
        CTLineDraw(line, pdfCtx)
        pdfCtx.endPDFPage()
        pdfCtx.closePDF()

        let pdfRef = try extractor.extractFromFile(url: pdfURL, videoId: videoId)
        #expect(pdfRef.kind == .pdf)
        #expect(pdfRef.title == "PDF Spec Title")
        #expect(pdfRef.extractedText.contains("Actor Isolation"))

        // 4. Unsupported extension
        let badURL = tempDir.appendingPathComponent("archive.zip")
        try Data([0x50, 0x4B]).write(to: badURL)
        #expect(throws: ReferenceMaterialError.unsupportedFileType("zip")) {
            _ = try extractor.extractFromFile(url: badURL, videoId: videoId)
        }

        // 5. HTML URL & Markdown URL
        let webRef = try await extractor.extractFromURL("example.com/guide", videoId: videoId)
        #expect(webRef.kind == .webpage)
        #expect(webRef.title == "Swift Actors & Concurrency")
        #expect(webRef.sourceLocation == "https://example.com/guide")
        #expect(!webRef.extractedText.contains("ignore me"))
        #expect(webRef.extractedText.contains("Actor isolation prevents data races — safely."))

        let remoteMD = try await extractor.extractFromURL("https://example.com/notes.md", videoId: videoId)
        #expect(remoteMD.title == "Remote Markdown")
        #expect(remoteMD.extractedText.contains("GRDB details"))

        // 6. Invalid URL & HTTP error
        await #expect(throws: ReferenceMaterialError.invalidURL("not a url")) {
            _ = try await extractor.extractFromURL("not a url", videoId: videoId)
        }
        await #expect(throws: ReferenceMaterialError.httpError(statusCode: 404)) {
            _ = try await extractor.extractFromURL("https://example.com/404", videoId: videoId)
        }
    }

    @Test("ReferenceContextBuilder ranks relevant paragraphs by query and budgets multi-doc excerpts")
    func contextBuilderRanksAndBudgets() {
        let vid = UUID()
        let refs = [
            ReferenceMaterial(
                videoId: vid,
                kind: .pdf,
                title: "Audio Pipeline",
                sourceLocation: "/tmp/audio.pdf",
                extractedText: "Introductory overview.\n\nFFmpeg extracts 16kHz mono PCM audio for WhisperKit.\n\nUnrelated appendix."
            ),
            ReferenceMaterial(
                videoId: vid,
                kind: .webpage,
                title: "渲染架构文档",
                sourceLocation: "https://example.com/render",
                extractedText: "总体说明。\n\n视频渲染采用 libmpv 硬解与 VideoToolbox 管线。\n\n结尾。"
            )
        ]

        let queryHit = ReferenceContextBuilder.buildContext(from: refs, query: "VideoToolbox 渲染管线", maxCharacters: 400)
        #expect(queryHit.contains("《渲染架构文档》"))
        #expect(queryHit.contains("VideoToolbox"))

        let proportional = ReferenceContextBuilder.buildContext(from: refs, query: nil, maxCharacters: 600)
        #expect(proportional.contains("[参考资料 1 · PDF] 《Audio Pipeline》"))
        #expect(proportional.contains("[参考资料 2 · 网页] 《渲染架构文档》"))
        #expect(proportional.count <= 600)
    }

    @Test("VideoAnalysisPipeline injects references into summary, chapters, chapter summaries, Q&A, and calibrates subtitles safely")
    func pipelineUsesReferencesAndCalibratesSubtitles() async throws {
        let db = try AppDatabase.inMemory()
        let videoRepo = GRDBVideoRepository(database: db)
        let subRepo = GRDBSubtitleRepository(database: db)
        let analysisRepo = GRDBAnalysisRepository(database: db)
        let jobRepo = GRDBJobRepository(database: db)

        let video = VideoItem(contentHash: "cal-hash", filePath: "/tmp/cal.mp4", title: "Calibrate Lecture", durationMs: 60_000)
        try await videoRepo.upsert(video)

        let track = SubtitleTrack(videoId: video.id, sourceType: .aiASR, language: "en", label: "ASR", isActive: true)
        let seedCues = [
            SubtitleCue(trackId: track.id, seq: 1, startMs: 0, endMs: 5_000, text: "Welcome to lib mpv decoding."),
            SubtitleCue(trackId: track.id, seq: 2, startMs: 5_000, endMs: 12_000, text: "Next we cover whisper kit on ANE."),
            SubtitleCue(trackId: track.id, seq: 3, startMs: 12_000, endMs: 20_000, text: "Finally we inspect SQLite persistence.")
        ]
        try await subRepo.saveTrack(track, cues: seedCues)
        let cues = try await subRepo.fetchCues(trackId: track.id)

        let references = [
            ReferenceMaterial(
                videoId: video.id,
                kind: .markdown,
                title: "Glossary",
                sourceLocation: "/tmp/glossary.md",
                extractedText: "Official names: libmpv, WhisperKit, Apple Neural Engine (ANE), GRDB SQLite."
            )
        ]

        let provider = CapturingLLMProvider(responses: [
            // 1. calibrateSubtitles: includes valid fix (#1, #2), unchanged (#3), unknown seq (#999), and bloated fix (#3 rejected)
            """
            {
              "corrections": [
                {"seq": 1, "text": "Welcome to libmpv decoding."},
                {"seq": 2, "text": "Next we cover WhisperKit on ANE."},
                {"seq": 3, "text": "\(String(repeating: "runaway ", count: 40))"},
                {"seq": 999, "text": "Should be ignored"}
              ]
            }
            """,
            // 2. generateSummary
            """
            {
              "overview_markdown": "Covers libmpv and WhisperKit.",
              "key_points": [{"title": "libmpv", "detail": "Hardware decoding.", "cue_seq": 1}]
            }
            """,
            // 3. generateChapters
            """
            {
              "chapters": [
                {"title": "libmpv Decoding", "summary": "Intro", "cue_seq": 1},
                {"title": "WhisperKit on ANE", "summary": "ASR", "cue_seq": 2}
              ]
            }
            """,
            // 4. generateChapterSummaries (1 targeted chapter)
            """
            {
              "summary_markdown": "Detailed notes on libmpv decoding."
            }
            """,
            // 5. answerQuestion
            """
            {
              "answer_markdown": "It uses libmpv and WhisperKit.",
              "citations": [{"cue_seq": 1, "quote": "libmpv decoding"}]
            }
            """
        ])

        let pipeline = VideoAnalysisPipeline(provider: provider, analysisRepository: analysisRepo, modelName: "qwen2.5:14b")

        let calibration = try await pipeline.calibrateSubtitles(
            video: video,
            cues: cues,
            language: "en",
            references: references,
            subtitleRepository: subRepo
        )
        #expect(calibration.correctedCount == 2)
        #expect(calibration.updatedCues[0].text == "Welcome to libmpv decoding.")
        #expect(calibration.updatedCues[1].text == "Next we cover WhisperKit on ANE.")
        #expect(calibration.updatedCues[2].text == "Finally we inspect SQLite persistence.")

        let persistedCues = try await subRepo.fetchCues(trackId: track.id)
        #expect(persistedCues[0].text == "Welcome to libmpv decoding.")
        #expect(persistedCues[0].isEdited == true)
        #expect(persistedCues[0].startMs == 0 && persistedCues[0].endMs == 5_000)
        #expect(persistedCues[2].isEdited == false)

        _ = try await pipeline.generateSummary(video: video, cues: persistedCues, language: "en", references: references)
        let chapters = try await pipeline.generateChapters(video: video, cues: persistedCues, language: "en", references: references)
        _ = try await pipeline.generateChapterSummaries(video: video, chapters: chapters, cues: persistedCues, language: "en", chapterId: chapters.first?.id, references: references)
        _ = try await pipeline.answerQuestion(video: video, question: "Which tools are used?", cues: persistedCues, chapters: chapters, language: "en", references: references)

        let requests = await provider.requests
        #expect(requests.count == 5)
        for req in requests {
            #expect(req.userPrompt.contains("《Glossary》"))
            #expect(req.userPrompt.contains("WhisperKit"))
        }
        #expect(try await jobRepo.list(videoId: video.id).isEmpty)
    }
}
