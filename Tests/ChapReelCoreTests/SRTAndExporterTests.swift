@testable import ChapReelCore
import Foundation
import Testing

@Suite("SRT, Timestamps & Exporters Tests")
struct SRTAndExporterTests {
    @Test("Timestamp formatter edge cases (0ms and >= 1h)")
    func timestampFormatterEdgeCases() throws {
        #expect(TimestampFormatter.formatSubtitle(0) == "00:00:00,000")
        #expect(TimestampFormatter.formatSubtitle(0, decimalSeparator: ".") == "00:00:00.000")
        #expect(TimestampFormatter.formatDisplay(0) == "00:00")
        #expect(TimestampFormatter.formatDisplay(65_000) == "01:05")
        #expect(TimestampFormatter.formatDisplay(3_661_000) == "01:01:01")
        #expect(TimestampFormatter.formatSubtitle(3_723_045) == "01:02:03,045")

        #expect(try TimestampFormatter.parseSubtitle("00:00:00,000") == 0)
        #expect(try TimestampFormatter.parseSubtitle("01:02:03.045") == 3_723_045)
        #expect(try TimestampFormatter.parseSubtitle("05:10.5") == 310_500)
    }

    @Test("SRT parse with BOM, CRLF, and multi-line cue round-trip")
    func srtParseWithBOMCRLFAndMultiLineRoundTrip() throws {
        let trackId = UUID()
        let rawSRT = "\u{FEFF}1\r\n00:00:01,200 --> 00:00:04,500\r\nHello world\r\nSecond line\r\n\r\n2\r\n01:05:10,050 --> 01:05:12,000\r\n梯度下降推导\r\n"

        let cues = try SRTCodec.parse(rawSRT, trackId: trackId)
        #expect(cues.count == 2)
        #expect(cues[0].startMs == 1_200)
        #expect(cues[0].endMs == 4_500)
        #expect(cues[0].text == "Hello world\nSecond line")
        #expect(cues[1].startMs == 3_910_050)
        #expect(cues[1].text == "梯度下降推导")

        let exported = SRTCodec.export(cues)
        let reparsed = try SRTCodec.parse(exported, trackId: trackId)
        #expect(reparsed.count == 2)
        #expect(reparsed[0].text == cues[0].text)
        #expect(reparsed[1].startMs == cues[1].startMs)
    }

    @Test("VTT and TXT exporters")
    func vttAndTXTExporters() {
        let trackId = UUID()
        let cues = [
            SubtitleCue(trackId: trackId, seq: 1, startMs: 1_000, endMs: 3_500, text: "First line"),
            SubtitleCue(trackId: trackId, seq: 2, startMs: 65_000, endMs: 68_000, text: "Second line")
        ]

        let vtt = VTTExporter.export(cues)
        #expect(vtt.hasPrefix("WEBVTT\n\n"))
        #expect(vtt.contains("00:00:01.000 --> 00:00:03.500"))
        #expect(vtt.contains("00:01:05.000 --> 00:01:08.000"))

        let txtWithTimestamps = TXTExporter.export(cues, includeTimestamps: true)
        #expect(txtWithTimestamps == "[00:01] First line\n[01:05] Second line\n")

        let txtPlain = TXTExporter.export(cues, includeTimestamps: false)
        #expect(txtPlain == "First line\nSecond line\n")
    }

    @Test("Markdown summary and chapters exporter")
    func markdownSummaryExporter() {
        let videoId = UUID()
        let summary = VideoSummary(
            videoId: videoId,
            language: "zh",
            providerId: "ollama",
            modelName: "qwen2.5:7b",
            overviewMarkdown: "本视频讲解了梯度下降的核心直觉与收敛条件。",
            keyPoints: [
                SummaryKeyPoint(title: "学习率选择", detail: "步长过大导致震荡", startMs: 125_000)
            ]
        )
        let chapters = [
            Chapter(
                videoId: videoId,
                source: .ai,
                seq: 1,
                title: "课程导论",
                summary: "介绍监督学习目标函数",
                startMs: 0,
                endMs: 120_000
            ),
            Chapter(
                videoId: videoId,
                source: .ai,
                seq: 2,
                title: "梯度下降推导",
                summary: nil,
                startMs: 120_000,
                endMs: 420_000
            )
        ]

        let md = MarkdownSummaryExporter.export(
            videoTitle: "CS229 Lecture 04",
            summary: summary,
            chapters: chapters
        )

        #expect(md.contains("# CS229 Lecture 04"))
        #expect(md.contains("**[02:05] 学习率选择**: 步长过大导致震荡"))
        #expect(md.contains("**[00:00 - 02:00] 课程导论**: 介绍监督学习目标函数"))
        #expect(md.contains("**[02:00 - 07:00] 梯度下降推导**"))
    }
}
