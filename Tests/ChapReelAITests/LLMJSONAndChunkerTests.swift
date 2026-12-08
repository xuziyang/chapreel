@testable import ChapReelAI
import ChapReelCore
import Foundation
import Testing

@Suite("TranscriptChunker & LLMJSONExtractor")
struct LLMJSONAndChunkerTests {
    @Test("TranscriptChunker formats cues with seq and timestamp and splits with overlap")
    func chunkingWithOverlap() {
        let trackId = UUID()
        let cues = (1...6).map { index in
            SubtitleCue(
                trackId: trackId,
                seq: index,
                startMs: Int64(index - 1) * 15_000,
                endMs: Int64(index) * 15_000,
                text: String(repeating: "Segment \(index) spoken content. ", count: 4)
            )
        }

        let chunks = TranscriptChunker.chunk(
            cues: cues,
            maxCharactersPerChunk: 280,
            overlapCueCount: 1
        )

        #expect(chunks.count > 1)
        #expect(chunks[0].formattedText.contains("[#1 00:00]"))
        #expect(chunks[0].cues.last?.seq == chunks[1].cues.first?.seq)
        #expect(chunks.last?.cues.last?.seq == 6)
    }

    @Test("TranscriptChunker keeps oversized single cue without dropping")
    func oversizedSingleCue() {
        let cue = SubtitleCue(
            trackId: UUID(),
            seq: 1,
            startMs: 5_000,
            endMs: 12_000,
            text: String(repeating: "long ", count: 120)
        )

        let chunks = TranscriptChunker.chunk(cues: [cue], maxCharactersPerChunk: 200)
        #expect(chunks.count == 1)
        #expect(chunks[0].cues.count == 1)
    }

    @Test("LLMJSONExtractor strips think blocks, markdown fences, and prose wrappers")
    func extractsJSONFromWrappedResponses() throws {
        struct Payload: Decodable, Equatable {
            let title: String
            let cueSeq: Int

            enum CodingKeys: String, CodingKey {
                case title
                case cueSeq = "cue_seq"
            }
        }

        let raw = """
        <think>Let me analyze the transcript with {braces} inside reasoning.</think>
        Here is the structured output:
        ```json
        {
          "title": "Architecture {Overview}",
          "cue_seq": 4
        }
        ```
        Hope this helps!
        """

        let decoded = try LLMJSONExtractor.decode(Payload.self, from: raw)
        #expect(decoded == Payload(title: "Architecture {Overview}", cueSeq: 4))
    }

    @Test("LLMJSONExtractor skips balanced non-JSON fragments and decodes a later candidate")
    func skipsBalancedNonJSONFragments() throws {
        struct Payload: Decodable, Equatable {
            let ok: Bool
        }

        // Reasoning text can contain balanced bracket fragments ([#12 00:01:02])
        // and schema-mismatched objects before the real answer.
        let raw = """
        The chapter starts at [#12 00:01:02] and continues [until the end].
        Draft: {"note": "not the schema"}
        Final answer:
        {"ok": true}
        """

        let decoded = try LLMJSONExtractor.decode(Payload.self, from: raw)
        #expect(decoded == Payload(ok: true))
    }

    @Test("Chapters envelope accepts string cue_seq and a bare chapter array")
    func chaptersEnvelopeLeniency() throws {
        let wrapped = try JSONDecoder().decode(
            ChaptersEnvelopeJSON.self,
            from: Data(#"{"chapters":[{"title":"Intro","cue_seq":"12"}]}"#.utf8)
        )
        #expect(wrapped.chapters.first?.cueSeq == 12)

        let bare = try JSONDecoder().decode(
            ChaptersEnvelopeJSON.self,
            from: Data(#"[{"title":"A"},{"title":"B"}]"#.utf8)
        )
        #expect(bare.chapters.map(\.title) == ["A", "B"])
    }

    @Test("LLMConfiguration accurately identifies local vs cloud endpoints")
    func localEndpointDetection() {
        #expect(LLMConfiguration.ollamaDefault.isLocalEndpoint)
        #expect(
            LLMConfiguration(
                kind: .openAICompatible,
                baseURL: URL(string: "http://localhost:1234/v1")!,
                modelName: "local-model"
            ).isLocalEndpoint
        )
        #expect(
            LLMConfiguration(
                kind: .openAICompatible,
                baseURL: URL(string: "http://mac-studio.local:8080/v1")!,
                modelName: "qwen"
            ).isLocalEndpoint
        )
        #expect(!LLMConfiguration.openAIDefault.isLocalEndpoint)
        #expect(!LLMConfiguration.deepSeekDefault.isLocalEndpoint)
        #expect(!LLMConfiguration.anthropicDefault.isLocalEndpoint)
    }

    @Test("TranscriptChunker.chunkForChaptering compacts dense cues, splits on pauses/sentences, and respects INV-AI-03")
    func chapterCueCompaction() {
        let trackId = UUID()
        // 1) Dense 3-second English cues with a sentence boundary after >= 6s and a 2s pause later.
        let englishCues = [
            SubtitleCue(trackId: trackId, seq: 1, startMs: 0, endMs: 2_800, text: "First we introduce"),
            SubtitleCue(trackId: trackId, seq: 2, startMs: 3_000, endMs: 5_800, text: "the core idea"),
            SubtitleCue(trackId: trackId, seq: 3, startMs: 6_000, endMs: 8_800, text: "of chaptering."),
            SubtitleCue(trackId: trackId, seq: 4, startMs: 9_000, endMs: 11_800, text: "Next sentence continues here"),
            SubtitleCue(trackId: trackId, seq: 5, startMs: 14_000, endMs: 16_800, text: "after a 2.2s pause.")
        ]

        let perCue = TranscriptChunker.chunk(cues: englishCues, maxCharactersPerChunk: 10_000, overlapCueCount: 0)
        let compacted = TranscriptChunker.chunkForChaptering(cues: englishCues, maxCharactersPerChunk: 10_000, overlapBlockCount: 0)
        #expect(compacted.count == 1)
        let lines = compacted[0].formattedText.split(separator: "\n").map(String.init)
        #expect(lines.count == 3)
        #expect(lines[0] == "[#1 00:00] First we introduce the core idea of chaptering.")
        #expect(lines[1] == "[#4 00:09] Next sentence continues here")
        #expect(lines[2] == "[#5 00:14] after a 2.2s pause.")
        #expect(compacted[0].formattedText.count < perCue[0].formattedText.count)

        // 2) Dense CJK cues join without redundant spaces and achieve >25% size reduction over per-cue formatting.
        let cjkCues = (1...30).map { i in
            SubtitleCue(
                trackId: trackId,
                seq: i,
                startMs: Int64(i - 1) * 2_500,
                endMs: Int64(i) * 2_500 - 200,
                text: "这是第\(i)句字幕内容"
            )
        }
        let perCueCJK = TranscriptChunker.chunk(cues: cjkCues, maxCharactersPerChunk: 10_000, overlapCueCount: 0)
        let compactedCJK = TranscriptChunker.chunkForChaptering(cues: cjkCues, maxCharactersPerChunk: 10_000, overlapBlockCount: 0)
        #expect(compactedCJK.count == 1)
        #expect(Double(compactedCJK[0].formattedText.count) < Double(perCueCJK[0].formattedText.count) * 0.75)
        #expect(compactedCJK[0].formattedText.contains("这是第1句字幕内容这是第2句字幕内容"))

        // 3) Sparse cues (18s apart) stay unmerged.
        let sparseCues = (1...4).map { i in
            SubtitleCue(trackId: trackId, seq: i, startMs: Int64(i - 1) * 18_000, endMs: Int64(i - 1) * 18_000 + 3_000, text: "Sparse \(i)")
        }
        let compactedSparse = TranscriptChunker.chunkForChaptering(cues: sparseCues, maxCharactersPerChunk: 10_000, overlapBlockCount: 0)
        #expect(compactedSparse[0].formattedText.split(separator: "\n").count == 4)

        // 4) Oversized single cue is retained & INV-AI-03 holds on overlapping cues.
        let overlapping = [
            SubtitleCue(trackId: trackId, seq: 1, startMs: 0, endMs: 50_000, text: String(repeating: "long ", count: 80)),
            SubtitleCue(trackId: trackId, seq: 2, startMs: 2_000, endMs: 4_000, text: "Nested inner cue")
        ]
        let overlapChunks = TranscriptChunker.chunkForChaptering(cues: overlapping, maxCharactersPerChunk: 200, overlapBlockCount: 1)
        #expect(!overlapChunks.isEmpty)
        for chunk in overlapChunks {
            #expect(chunk.endMs == chunk.cues.map(\.endMs).max())
            #expect(chunk.endMs >= chunk.startMs)
        }
    }
}
