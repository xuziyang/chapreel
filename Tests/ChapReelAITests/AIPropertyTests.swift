@testable import ChapReelAI
@testable import ChapReelCore
@testable import ChapReelPersistence
import Foundation
import Testing

private struct AIPRNG {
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
}

private struct MockAIProvider: LLMProvider {
    let id = "mock"
    let displayName = "Mock"
    let reply: String
    func complete(_ request: LLMRequest) async throws -> String { reply }
    func streamComplete(_ request: LLMRequest) -> AsyncThrowingStream<String, Error> { AsyncThrowingStream { $0.finish() } }
}

@Suite("ChapReelAI Properties & Invariants")
struct AIPropertyTests {

    @Test("INV-AI-01: isLocalEndpoint enforces strict IPv4/loopback/RFC1918 and rejects spoofed prefix hosts")
    func localEndpointHostProperties() {
        var rng = AIPRNG(seed: 0xA1_0001)
        let alwaysLocal = [
            "http://localhost:11434/v1", "http://127.0.0.1:11434/v1", "http://127.255.0.1/v1",
            "http://[::1]:11434/v1", "http://0.0.0.0:11434/v1", "http://my-mac.local:8080/v1",
            "http://10.0.0.42:11434/v1", "http://192.168.1.99:11434/v1",
            "http://172.16.0.1/v1", "http://172.31.255.254/v1"
        ]
        for u in alwaysLocal {
            #expect(LLMConfiguration(kind: .openAICompatible, baseURL: URL(string: u)!, modelName: "m").isLocalEndpoint, "Expected local: \(u)")
        }

        let spoofedOrCloud = [
            "https://10.evil.com/v1", "https://127.attacker.org/v1", "https://192.168.evil.com/v1",
            "https://172.16.evil.com/v1", "http://172.15.255.255/v1", "http://172.32.0.1/v1",
            "http://192.169.0.1/v1", "https://local/v1", "https://api.openai.com/v1", "https://api.anthropic.com/v1"
        ]
        for u in spoofedOrCloud {
            #expect(!LLMConfiguration(kind: .openAICompatible, baseURL: URL(string: u)!, modelName: "m").isLocalEndpoint, "Expected remote: \(u)")
        }

        for _ in 0..<100 {
            let a = rng.int(0...255), b = rng.int(0...255), c = rng.int(0...255), d = rng.int(0...255)
            let url = URL(string: "http://\(a).\(b).\(c).\(d):8080/v1")!
            let expected = (a == 127) || (a == 10) || (a == 192 && b == 168) || (a == 172 && (16...31).contains(b))
            #expect(LLMConfiguration(kind: .openAICompatible, baseURL: url, modelName: "m").isLocalEndpoint == expected)
        }
    }

    @Test("INV-AI-01b: LLMConfiguration decodes legacy JSON without reasoningEffort and round-trips when set")
    func llmConfigurationCodableEvolution() throws {
        // JSON persisted before the reasoningEffort field existed must decode with reasoningEffort == nil.
        let legacyJSON = Data("""
        {"kind":"openai_compatible","baseURL":"http://127.0.0.1:11434/v1","modelName":"reasoning-model","maxTokens":4096,"contextWindowTokens":1000000}
        """.utf8)
        let legacy = try JSONDecoder().decode(LLMConfiguration.self, from: legacyJSON)
        #expect(legacy.reasoningEffort == nil)
        #expect(legacy.modelName == "reasoning-model")

        var configured = legacy
        configured.reasoningEffort = "low"
        let roundTrip = try JSONDecoder().decode(LLMConfiguration.self, from: JSONEncoder().encode(configured))
        #expect(roundTrip.reasoningEffort == "low")
    }

    @Test("INV-AI-02/04: LLMJSONExtractor handles think blocks, nested ``` inside strings, >200 citations, and FlexibleInt64 bounds")
    func jsonExtractorAndFlexibleIntProperties() throws {
        // Closed + unclosed think blocks & internal code fences inside JSON strings
        let withFenceInsideJSON = """
        <think>reasoning</think>
        {"overview_markdown":"Summary with ```swift\\nlet x = 1\\n``` inline code","key_points":[{"title":"Point","detail":"Details","cue_seq":"#12"}]}
        """
        let decodedSummary = try LLMJSONExtractor.decode(SummaryJSON.self, from: withFenceInsideJSON)
        #expect(decodedSummary.overviewMarkdown.contains("```swift"))
        #expect(decodedSummary.keyPoints.first?.cueSeq == 12)

        // > 200 citation brackets before the real JSON payload + unclosed trailing <think>
        let prefixCitations = (1...250).map { "[#\($0) 00:01]" }.joined(separator: " ")
        let buriedPayload = "\(prefixCitations)\n{\"chapters\":[{\"title\":\"Intro\",\"summary\":\"Begin\",\"cue_seq\":5.0}]}\n<think>unclosed tail"
        let decodedChaps = try LLMJSONExtractor.decode(ChaptersEnvelopeJSON.self, from: buriedPayload)
        #expect(decodedChaps.chapters.count == 1 && decodedChaps.chapters[0].cueSeq == 5)

        // FlexibleInt64 bounds: huge finite Double outside Int64 range yields nil without trapping.
        let oobJSON = #"{"answer_markdown":"Ok","citations":[{"cue_seq":1e30,"start_ms":"  #4500 ","quote":"hi"}]}"#
        let qa = try LLMJSONExtractor.decode(QAJSON.self, from: oobJSON)
        #expect(qa.citations.count == 1)
        #expect(qa.citations[0].cueSeq == nil)
        #expect(qa.citations[0].startMs == 4_500)
    }

    @Test("INV-AI-03/05: TranscriptChunker endMs, duplicate cue seq safety, chapter normalization, empty AI preservation, and Q&A budget/tokenizer")
    func pipelineInvariants() async throws {
        var rng = AIPRNG(seed: 0xA1_0002)
        let tid = UUID(), vid = UUID()
        let video = VideoItem(id: vid, contentHash: "aih1", filePath: "/tmp/ai.mp4", title: "AI", durationMs: 120_000)

        // Overlapping cue whose endMs exceeds subsequent cues
        let overlapCues = [
            SubtitleCue(trackId: tid, seq: 1, startMs: 0, endMs: 50_000, text: "Long overlap"),
            SubtitleCue(trackId: tid, seq: 1, startMs: 2_000, endMs: 4_000, text: "Duplicate seq Swift 并发 模型")
        ]
        let chunks = TranscriptChunker.chunk(cues: overlapCues, maxCharactersPerChunk: 500, overlapCueCount: 1)
        #expect(chunks.count == 1)
        #expect(chunks[0].endMs == 50_000)

        // Question tokens handle 2-char ASCII terms ("go", "ai"), CJK bigrams, Kana, Hangul
        let tokens = VideoAnalysisPipeline.questionTokens("AI Go Swift 微服务 プログラミング 한국어 the and")
        #expect(tokens.contains("ai") && tokens.contains("go") && tokens.contains("swift"))
        #expect(tokens.contains("微服") && tokens.contains("服務".lowercased()) == false) // contains "服务"
        #expect(tokens.contains("服务") && tokens.contains("プロ") && tokens.contains("한국"))
        #expect(!tokens.contains("the") && !tokens.contains("and"))

        // selectCuesForQuestion determinism & character budget invariant across random sets
        var bigCues: [SubtitleCue] = []
        for i in 0..<250 {
            bigCues.append(SubtitleCue(id: Int64(i + 1), trackId: tid, seq: i + 1, startMs: Int64(i * 400), endMs: Int64(i * 400 + 350), text: "Line \(i) topic \(rng.int(1...20))"))
        }
        let s1 = VideoAnalysisPipeline.selectCuesForQuestion(question: "topic 7?", cues: bigCues, chapters: [], focusMs: 10_000, maxCharacters: 1_200)
        let s2 = VideoAnalysisPipeline.selectCuesForQuestion(question: "topic 7?", cues: bigCues, chapters: [], focusMs: 10_000, maxCharacters: 1_200)
        #expect(s1.map(\.seq) == s2.map(\.seq))
        let totalChars = s1.map(TranscriptChunker.formatLine).joined(separator: "\n").count
        #expect(totalChars <= 1_200 || s1.count == 1)

        // Empty/out-of-range chapters generation throws without wiping existing AI/manual chapters in DB
        let db = try AppDatabase.inMemory()
        try await GRDBVideoRepository(database: db).upsert(video)
        let aRepo = GRDBAnalysisRepository(database: db)
        let existingAI = Chapter(videoId: vid, source: .ai, seq: 1, title: "Existing AI", startMs: 0, endMs: 120_000)
        try await aRepo.replaceChapters(videoId: vid, source: .ai, chapters: [existingAI])
        let zeroDurCands = [ChapterCandidateJSON(jsonStart: 120_000, title: "At End")]
        #expect(VideoAnalysisPipeline.normalizeChapters(zeroDurCands, videoId: vid, cueBySeq: [:], effectiveDurationMs: 120_000).isEmpty)

        let emptyProvider = MockAIProvider(reply: #"{"chapters":[{"title":"TooLate","start_ms":120000}]}"#)
        let pipeline = VideoAnalysisPipeline(provider: emptyProvider, analysisRepository: aRepo, modelName: "m")
        await #expect(throws: LLMError.self) {
            _ = try await pipeline.generateChapters(video: video, cues: overlapCues, language: "en")
        }
        #expect(try await aRepo.fetchChapters(videoId: vid).map(\.title) == ["Existing AI"])
    }
}

private extension ChapterCandidateJSON {
    init(jsonStart: Int64, title: String) {
        let data = #"{"title":"\#(title)","start_ms":\#(jsonStart)}"#.data(using: .utf8)!
        self = try! JSONDecoder().decode(ChapterCandidateJSON.self, from: data)
    }
}
