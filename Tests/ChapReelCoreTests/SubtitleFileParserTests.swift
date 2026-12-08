@testable import ChapReelCore
import CoreFoundation
import Foundation
import Testing

@Suite("SubtitleFileParser Tests")
struct SubtitleFileParserTests {
    @Test("Parses SRT with UTF-8 BOM")
    func parsesSRTWithBOM() throws {
        let trackId = UUID()
        let srt = "\u{FEFF}1\r\n00:00:01,000 --> 00:00:02,500\r\nHello SRT\r\n\r\n2\r\n00:00:03,000 --> 00:00:04,000\r\nSecond line\r\n"
        let cues = try SubtitleFileParser.parse(srt, fileExtension: "srt", trackId: trackId)
        #expect(cues.count == 2)
        #expect(cues[0].seq == 1)
        #expect(cues[0].startMs == 1_000)
        #expect(cues[0].endMs == 2_500)
        #expect(cues[0].text == "Hello SRT")
        #expect(cues[1].text == "Second line")
    }

    @Test("Parses WebVTT skipping metadata, NOTE, STYLE, cue settings, and inline tags while preserving math comparisons")
    func parsesWebVTT() throws {
        let trackId = UUID()
        let vtt = """
        WEBVTT - Demo Title

        NOTE This comment block should be ignored
        across multiple lines

        STYLE
        ::cue { color: white; }

        intro
        00:01.200 --> 00:03.500 align:start position:10%
        <i>Welcome</i> and check x < y

        00:00:05.000 --> 00:00:07.250
        <c.highlight>Second cue</c> with <00:00:05.500>timing tag
        """
        let cues = try SubtitleFileParser.parse(vtt, fileExtension: "vtt", trackId: trackId)
        #expect(cues.count == 2)
        #expect(cues[0].startMs == 1_200)
        #expect(cues[0].endMs == 3_500)
        #expect(cues[0].text == "Welcome and check x < y")
        #expect(cues[1].startMs == 5_000)
        #expect(cues[1].endMs == 7_250)
        #expect(cues[1].text == "Second cue with timing tag")
    }

    @Test("Parses ASS/SSA with custom Format order, commas in text, override tags, and escapes")
    func parsesASSAndSSA() throws {
        let trackId = UUID()
        let ass = """
        [Script Info]
        Title: Demo

        [V4+ Styles]
        Format: Name, Fontname, Fontsize

        [Events]
        Format: Layer, End, Start, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Comment: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,Ignored comment
        Dialogue: 0,0:00:08.50,0:00:05.00,Default,,0,0,0,,{\\pos(100,200)}Second line\\NNext\\hline
        Dialogue: 0,0:00:03.25,0:00:01.10,Default,,0,0,0,,{\\i1}First, with comma{\\i0}
        """
        let cues = try SubtitleFileParser.parse(ass, fileExtension: "ass", trackId: trackId)
        #expect(cues.count == 2)
        #expect(cues[0].seq == 1)
        #expect(cues[0].startMs == 1_100)
        #expect(cues[0].endMs == 3_250)
        #expect(cues[0].text == "First, with comma")
        #expect(cues[1].seq == 2)
        #expect(cues[1].startMs == 5_000)
        #expect(cues[1].endMs == 8_500)
        #expect(cues[1].text == "Second line\nNext line")
    }

    @Test("Decodes UTF-16 and GB18030 subtitle files from disk")
    func decodesUTF16AndGB18030Files() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("ChapReelSubParser-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let srt = "1\n00:00:00,500 --> 00:00:02,000\n你好，字幕导入\n"

        let utf16URL = tempDir.appendingPathComponent("utf16.srt")
        let utf16Data = try #require(srt.data(using: .utf16))
        try utf16Data.write(to: utf16URL)
        let utf16Cues = try SubtitleFileParser.parseFile(at: utf16URL, trackId: UUID())
        #expect(utf16Cues.map(\.text) == ["你好，字幕导入"])

        let gbEncoding = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
            )
        )
        let gbURL = tempDir.appendingPathComponent("gb18030.srt")
        let gbData = try #require(srt.data(using: gbEncoding))
        try gbData.write(to: gbURL)
        let gbCues = try SubtitleFileParser.parseFile(at: gbURL, trackId: UUID())
        #expect(gbCues.map(\.text) == ["你好，字幕导入"])
    }

    @Test("Empty subtitle file throws emptySubtitles")
    func emptySubtitleThrows() {
        #expect(throws: SubtitleImportError.emptySubtitles) {
            try SubtitleFileParser.parse("WEBVTT\n\nNOTE only comments\n", fileExtension: "vtt", trackId: UUID())
        }
        #expect(throws: SubtitleImportError.emptySubtitles) {
            try SubtitleFileParser.parse("   \n\n", fileExtension: "srt", trackId: UUID())
        }
    }
}
