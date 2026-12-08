@testable import ChapReelASR
@testable import ChapReelCore
@testable import ChapReelPersistence
import Foundation
import Testing

private struct ASRPRNG {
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

private struct UnorderedProgressASREngine: ASREngine {
    let engineId = "mock-unordered"
    let reportedFractions: [Double]
    func transcribe(audioURL: URL, language: String?, onProgress: @escaping @Sendable (Double, String) -> Void) async throws -> [SubtitleCueDraft] {
        for f in reportedFractions { onProgress(f, "step \(f)") }
        return [SubtitleCueDraft(startMs: 0, endMs: 1_000, text: "Hello")]
    }
}

private struct DummyExtractor: AudioExtracting {
    func extractAudioToWAV(videoURL: URL, durationMs: Int64, outputURL: URL, onProgress: @escaping @Sendable (Double) -> Void) async throws {
        onProgress(1.0)
        try Data("RIFF".utf8).write(to: outputURL)
    }
}

private actor RecordedProgress {
    var values: [Double] = []
    func add(_ v: Double) { values.append(v) }
}

@Suite("ChapReelASR Properties & Invariants")
struct ASRPropertyTests {

    @Test("INV-ASR-01: BoundedLineLogBuffer matches reference line splitter across arbitrary chunk splits and respects memory bound")
    func boundedLineBufferDifferentialTest() {
        var rng = ASRPRNG(seed: 0xA5A5_0001)
        let fragments = ["hello", "world", "progress 42%\r", "next line\n", "  \n", "foo bar", "baz\n", "中文\r\n"]

        for trial in 0..<50 {
            let splitCR = (trial % 2 == 0)
            let stream = (0..<60).map { _ in fragments[rng.int(0...(fragments.count - 1))] }.joined()
            let bytes = Array(stream.utf8)
            let buffer = BoundedLineLogBuffer(maxTailBytes: 128)
            var actualLines: [String] = []

            var pos = 0
            while pos < bytes.count {
                let step = min(bytes.count - pos, rng.int(1...11))
                buffer.append(Data(bytes[pos..<(pos + step)]), splitOnCarriageReturn: splitCR) { actualLines.append($0) }
                pos += step
            }

            // Reference oracle splitting exact UTF-8 bytes the same way
            var expectedLines: [String] = []
            var lineStart = 0
            for i in 0..<bytes.count {
                if bytes[i] == 0x0A || (splitCR && bytes[i] == 0x0D) {
                    if i > lineStart,
                       let line = String(data: Data(bytes[lineStart..<i]), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !line.isEmpty { expectedLines.append(line) }
                    lineStart = i + 1
                }
            }
            #expect(actualLines == expectedLines)
            #expect(buffer.tailText(maxLength: 1_000).utf8.count <= 128)
        }
    }

    @Test("INV-ASR-02: WhisperOutputParser strips tokens safely, parses valid progress, and rejects non-progress numbers")
    func whisperOutputParserInvariants() throws {
        // Special token stripping with incomplete/odd brackets
        #expect(WhisperOutputParser.stripSpecialTokens("<|startoftranscript|>Hello <|0.00|>world<|endoftext|>") == "Hello world")
        #expect(WhisperOutputParser.stripSpecialTokens("Broken <|tag without close") == "Broken <|tag without close")
        #expect(WhisperOutputParser.stripSpecialTokens("Plain ascii text") == "Plain ascii text")

        // Strict parseProgressFraction
        #expect(WhisperOutputParser.parseProgressFraction(from: "progress: 42%") == 0.42)
        #expect(WhisperOutputParser.parseProgressFraction(from: "[00:00 -> 00:05] 75%") == 0.75)
        #expect(WhisperOutputParser.parseProgressFraction(from: "foo50%") == nil)
        #expect(WhisperOutputParser.parseProgressFraction(from: "-5%") == nil)
        #expect(WhisperOutputParser.parseProgressFraction(from: "123:45") == nil)
        #expect(WhisperOutputParser.parseProgressFraction(from: "250%") == nil)

        // Overflow-safe safeMillis via JSON decoding: overflowing segment is dropped safely while valid segment clamps
        let json = #"{"segments":[{"start":0.0,"end":1e25,"text":"Overflow"},{"start":-5.0,"end":2.5,"text":"<|en|>Hi"}]}"#.data(using: .utf8)!
        let cues = try WhisperOutputParser.parseWhisperKitJSON(json)
        #expect(cues.count == 1)
        #expect(cues[0].startMs == 0)
        #expect(cues[0].endMs == 2_500)
        #expect(cues[0].text == "Hi")
    }

    @Test("INV-ASR-03/04: MonotonicProgressReporter enforces [0,1] monotonicity and cache hit verifies modelPreset")
    func pipelineMonotonicProgressAndPresetCache() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ChapReelASRProp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let videoURL = dir.appendingPathComponent("clip.mp4")
        try Data("video".utf8).write(to: videoURL)
        let db = try AppDatabase.inMemory()
        let vRepo = GRDBVideoRepository(database: db)
        let sRepo = GRDBSubtitleRepository(database: db)
        let video = VideoItem(contentHash: "asr1", filePath: videoURL.path, title: "Clip", durationMs: 5_000)
        try await vRepo.upsert(video)

        let engine = UnorderedProgressASREngine(reportedFractions: [0.8, 0.2, .nan, -0.5, 0.9, 0.4, 2.5])
        let pipeline = TranscriptionPipeline(audioExtractor: DummyExtractor(), asrEngine: engine, subtitleRepository: sRepo, tempDirectory: dir)
        let recorder = RecordedProgress()

        let r1 = try await pipeline.run(video: video, videoURL: videoURL, options: ASROptions(modelPreset: .tiny, languageHint: "en"), modelLabel: "WhisperKit tiny") { _, p in
            await recorder.add(p)
        }
        #expect(!r1.fromCache)
        let values = await recorder.values
        var prev = 0.0
        for p in values {
            #expect(p >= 0.0 && p <= 1.0 && p >= prev)
            prev = p
        }

        // Same preset -> cache hit; different preset -> cache miss
        let r2 = try await pipeline.run(video: video, videoURL: videoURL, options: ASROptions(modelPreset: .tiny, languageHint: "en"), modelLabel: "WhisperKit tiny") { _, _ in }
        #expect(r2.fromCache)
        let r3 = try await pipeline.run(video: video, videoURL: videoURL, options: ASROptions(modelPreset: .small, languageHint: "en"), modelLabel: "WhisperKit small") { _, _ in }
        #expect(!r3.fromCache)
    }
}
