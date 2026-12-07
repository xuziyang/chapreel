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
}
