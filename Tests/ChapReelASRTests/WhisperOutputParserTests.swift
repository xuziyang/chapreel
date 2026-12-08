@testable import ChapReelASR
@testable import ChapReelCore
import Foundation
import Testing

@Suite("WhisperOutputParser & Preset Tests")
struct WhisperOutputParserTests {
    @Test("Parse WhisperKit JSON strips special tokens and drops empty cues")
    func parseWhisperKitJSON() throws {
        let json = """
        {
          "segments": [
            {
              "start": 0.0,
              "end": 2.45,
              "text": "<|startoftranscript|><|en|><|0.00|> Welcome to ChapReel <|2.45|>"
            },
            {
              "start": 2.5,
              "end": 3.0,
              "text": "   <|nospeech|>  "
            },
            {
              "start": 3.125,
              "end": 6.0,
              "text": "梯度下降核心推导"
            }
          ]
        }
        """
        let cues = try WhisperOutputParser.parseWhisperKitJSON(Data(json.utf8))
        #expect(cues.count == 2)
        #expect(cues[0] == SubtitleCueDraft(startMs: 0, endMs: 2_450, text: "Welcome to ChapReel"))
        #expect(cues[1] == SubtitleCueDraft(startMs: 3_125, endMs: 6_000, text: "梯度下降核心推导"))
    }

    @Test("Parse SRT output delegates cleanly to SRTCodec")
    func parseSRTOutput() throws {
        let srt = """
        1
        00:00:01,000 --> 00:00:03,200
        <|0.00|> First segment

        2
        00:00:04,000 --> 00:00:05,500
        Second segment
        """
        let cues = try WhisperOutputParser.parseSRTOutput(srt)
        #expect(cues.count == 2)
        #expect(cues[0].text == "First segment")
        #expect(cues[0].startMs == 1_000)
        #expect(cues[1].endMs == 5_500)
    }

    @Test("Parse CLI progress percentage lines")
    func parseProgressFraction() {
        #expect(WhisperOutputParser.parseProgressFraction(from: "42%") == 0.42)
        #expect(WhisperOutputParser.parseProgressFraction(from: "whisper_print_progress_callback: progress = 85%") == 0.85)
        #expect(WhisperOutputParser.parseProgressFraction(from: "[ 63.5%] transcribing") == 0.635)
        #expect(WhisperOutputParser.parseProgressFraction(from: "Loading model...") == nil)
    }

    @Test("Recommended ASR preset scales with physical memory")
    func recommendedPresetByRAM() {
        let gib: UInt64 = 1024 * 1024 * 1024
        #expect(ASRModelPreset.recommended(forPhysicalMemoryBytes: 8 * gib) == .base)
        #expect(ASRModelPreset.recommended(forPhysicalMemoryBytes: 16 * gib) == .small)
        #expect(ASRModelPreset.recommended(forPhysicalMemoryBytes: 32 * gib) == .largeV3Turbo)
    }

    @Test("WhisperKit CLI arguments adapt to the installed CLI interface")
    func whisperKitCLIArguments() {
        let models = URL(fileURLWithPath: "/tmp/models")
        let reports = URL(fileURLWithPath: "/tmp/reports")

        let legacy = WhisperKitCLIEngine.transcribeArguments(
            audioPath: "/tmp/audio.wav",
            modelPreset: .largeV3Turbo,
            modelCacheDirectory: models,
            reportDirectory: reports,
            language: "zh",
            supportsModelPrefix: false
        )
        #expect(legacy.contains("openai_whisper-large-v3_turbo"))
        #expect(!legacy.contains("--model-prefix"))
        #expect(legacy.contains("--language"))

        let modern = WhisperKitCLIEngine.transcribeArguments(
            audioPath: "/tmp/audio.wav",
            modelPreset: .largeV3Turbo,
            modelCacheDirectory: models,
            reportDirectory: reports,
            language: nil,
            supportsModelPrefix: true
        )
        #expect(modern.contains("whisper-large-v3_turbo"))
        #expect(!modern.contains("openai_whisper-large-v3_turbo"))
        #expect(modern.contains("--model-prefix"))
        #expect(modern.contains("openai"))
        #expect(!modern.contains("--language"))
    }
}
