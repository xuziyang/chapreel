@testable import ChapReelCore
import Foundation
import Testing

private struct SplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { self.state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func int(in range: ClosedRange<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound + 1)
        return range.lowerBound + Int(next() % span)
    }

    mutating func int64(in range: ClosedRange<Int64>) -> Int64 {
        let span = UInt64(range.upperBound - range.lowerBound) + 1
        return range.lowerBound + Int64(next() % span)
    }

    mutating func bool() -> Bool { (next() & 1) == 1 }
}

@Suite("ChapReelCore Properties & Invariants")
struct ChapReelCorePropertyTests {

    @Test("INV-CORE-01/02: TimestampFormatter round-trips valid timestamps and strictly rejects non-ASCII/sign/overflow inputs")
    func timestampProperties() throws {
        var rng = SplitMix64(seed: 0xC0DE_0001)
        for _ in 0..<250 {
            let ms = rng.int64(in: 0...86_399_999 * 4)
            let srt = TimestampFormatter.formatSubtitle(ms, decimalSeparator: ",")
            let vtt = TimestampFormatter.formatSubtitle(ms, decimalSeparator: ".")
            #expect(try TimestampFormatter.parseSubtitle(srt) == ms)
            #expect(try TimestampFormatter.parseSubtitle(vtt) == ms)

            let neg = -rng.int64(in: 1...100_000)
            #expect(TimestampFormatter.formatSubtitle(neg) == "00:00:00,000")
            #expect(TimestampFormatter.formatDisplay(neg) == "00:00")
        }

        let invalidSamples = [
            "", "   ", "00:01:02.½", "00:01:Ⅳ.000", "００:０１:０２,000",
            "+01:00.000", "-00:01.000", "00:60:00,000", "00:00:60,000",
            "00:01:02.", "00:01:02,12a", "12345678901234567:00:00,000", "1:2:3:4,000"
        ]
        for bad in invalidSamples {
            #expect(throws: TimestampParseError.self) {
                try TimestampFormatter.parseSubtitle(bad)
            }
        }
    }

    @Test("INV-CORE-03/04: SRTCodec round-trips randomized cues with BOM, CRLF/CR, blank lines, and VTT cue settings")
    func srtCodecProperties() throws {
        var rng = SplitMix64(seed: 0xC0DE_0002)
        let trackId = UUID()
        let snippets = ["Hello world", "Second line", "中文内容 测试", "   ", "\r\n", "\t"]

        for trial in 0..<40 {
            let count = rng.int(in: 1...25)
            var cues: [SubtitleCue] = []
            for i in 0..<count {
                let start = rng.int64(in: 0...600_000)
                let delta = rng.int64(in: -500...5_000)
                let lineCount = rng.int(in: 1...3)
                var textLines = (0..<lineCount).map { _ in snippets[rng.int(in: 0...(snippets.count - 1))] }
                if !textLines.contains(where: { !$0.allSatisfy(\.isWhitespace) }) {
                    textLines.append("Anchor \(i)")
                }
                cues.append(SubtitleCue(trackId: trackId, seq: rng.int(in: -5...100), startMs: start, endMs: start + delta, text: textLines.joined(separator: "\n")))
            }

            var exported = SRTCodec.export(cues)
            if trial % 3 == 0 { exported = "\u{FEFF}" + exported }
            if trial % 2 == 0 { exported = exported.replacingOccurrences(of: "\n", with: "\r\n") }
            else { exported = exported.replacingOccurrences(of: "\n", with: "\r") }

            let parsed = try SRTCodec.parse(exported, trackId: trackId)
            #expect(parsed.count == count)
            for idx in parsed.indices {
                #expect(parsed[idx].seq == idx + 1)
                #expect(parsed[idx].startMs >= 0)
                #expect(parsed[idx].endMs >= parsed[idx].startMs)
                if idx > 0 { #expect(parsed[idx - 1].startMs <= parsed[idx].startMs) }
            }
        }

        let vttSample = "\u{FEFF}WEBVTT?\n\n00:00:01.250 --> 00:00:03.500\talign:start position:10%\nLine one\n\n00:04.000 --> 00:06.200 line:80%\nLine two\r"
        let timingOnly = vttSample.replacingOccurrences(of: "WEBVTT?\n\n", with: "")
        let parsedVTT = try SRTCodec.parse(timingOnly, trackId: trackId)
        #expect(parsedVTT.count == 2)
        #expect(parsedVTT[0].endMs == 3_500)
        #expect(parsedVTT[1].startMs == 4_000)
        #expect(parsedVTT[1].endMs == 6_200)
    }

    @Test("INV-CORE-05: SubtitleTimelineIndex matches brute-force oracle across overlapping (>16), nested, and equal-startMs cues")
    func timelineIndexDifferentialOracle() {
        var rng = SplitMix64(seed: 0xC0DE_0003)
        let trackId = UUID()

        for trial in 0..<80 {
            let count = rng.int(in: 0...60)
            var raw: [SubtitleCue] = []
            // Include deep (>16-cue) nesting in early trials to catch bounded-lookback bugs.
            if trial < 15 && count >= 20 {
                raw.append(SubtitleCue(id: 9001, trackId: trackId, seq: 1, startMs: 0, endMs: 200_000, text: "Outer spanning >16 cues"))
                for k in 1...20 {
                    raw.append(SubtitleCue(id: Int64(9001 + k), trackId: trackId, seq: k + 1, startMs: Int64(k * 500), endMs: Int64(k * 500 + 200), text: "Inner \(k)"))
                }
            }
            for k in 0..<count {
                let start = rng.int64(in: 0...40_000)
                let end = start + rng.int64(in: 0...15_000)
                raw.append(SubtitleCue(id: Int64(k + 1), trackId: trackId, seq: rng.int(in: 1...200), startMs: start, endMs: end, text: "Cue \(k)"))
            }
            let sorted = raw.sortedByTimeline()
            let index = SubtitleTimelineIndex(cues: raw.shuffled())

            func oracleActive(_ ms: Int64) -> SubtitleCue? {
                sorted.last { ms >= $0.startMs && ms <= $0.endMs }
            }
            func oracleNext(_ ms: Int64) -> SubtitleCue? { sorted.first { $0.startMs > ms } }
            func oraclePrev(_ ms: Int64) -> SubtitleCue? {
                let beforePos = sorted.lastIndex { $0.startMs < ms }
                if let activeIdx = sorted.lastIndex(where: { ms >= $0.startMs && ms <= $0.endMs }) {
                    if let beforePos, beforePos > activeIdx { return sorted[beforePos] }
                    let activeStart = sorted[activeIdx].startMs
                    return sorted.last { $0.startMs < activeStart }
                }
                return beforePos.map { sorted[$0] }
            }

            var probes: [Int64] = [-10, 0, 1, 50_000]
            for c in sorted { probes.append(contentsOf: [c.startMs, c.endMs]) }
            for _ in 0..<25 { probes.append(rng.int64(in: 0...45_000)) }

            for p in probes {
                let active = index.activeCue(atMs: p)
                #expect(active?.id == oracleActive(p)?.id)
                #expect(index.displayCue(atMs: p, maxHoldMs: 0)?.id == active?.id)
                if let active {
                    #expect(index.displayCue(atMs: p)?.id == active.id)
                } else if let displayed = index.displayCue(atMs: p) {
                    #expect(displayed.startMs <= p)
                    #expect(displayed.endMs < p)
                    if let next = oracleNext(displayed.startMs) {
                        #expect(p < next.startMs)
                    }
                }
                #expect(index.nextCue(afterMs: p)?.id == oracleNext(p)?.id)
                let prev = index.previousCue(beforeMs: p)
                #expect(prev?.id == oraclePrev(p)?.id)
                if let prev { #expect(prev.startMs < p) }
            }
            #expect(index.previousCue(beforeMs: 0) == nil)
        }
    }

    @Test("INV-CORE-06: FileFingerprint throws explicitly on missing/directory paths and detects head/mid/tail edits >128KB")
    func fileFingerprintInvariants() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ChapReelFPProp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(throws: FileFingerprintError.self) { try FileFingerprint.compute(for: dir) }
        #expect(throws: FileFingerprintError.self) { try FileFingerprint.compute(for: dir.appendingPathComponent("missing.mp4")) }

        let file = dir.appendingPathComponent("sample.bin")
        let data = Data(repeating: 0x2A, count: 160_000)
        try data.write(to: file)
        let h1 = try FileFingerprint.compute(for: file)
        #expect(h1.count == 64)
        #expect(try FileFingerprint.compute(for: file) == h1)

        for offset in [0, 80_000, 159_999] {
            var mutated = data
            mutated[offset] ^= 0xFF
            try mutated.write(to: file)
            #expect(try FileFingerprint.compute(for: file) != h1)
        }
    }

    @Test("INV-CORE-07/08/09: Watch status, HomeSections invariants, and short-clip resume clamping")
    func presentationAndResumeInvariants() {
        var rng = SplitMix64(seed: 0xC0DE_0004)
        let vid = UUID()
        for _ in 0..<60 {
            let chapterCount = rng.int(in: 0...15)
            let chapters = (0..<chapterCount).map { i -> Chapter in
                let start = rng.int64(in: 0...1_000_000)
                return Chapter(videoId: vid, seq: i + 1, title: "Ch \(i)", startMs: start, endMs: start + rng.int64(in: 0...100_000))
            }
            let pos = rng.int64(in: 0...1_100_000)
            var bestExact: Chapter?; var bestFallback: Chapter?
            for c in chapters where pos >= c.startMs {
                let u = c.startMs < Int64.max ? max(c.startMs + 1, c.endMs) : c.endMs
                if pos < u, bestExact.map({ c.startMs != $0.startMs ? c.startMs > $0.startMs : c.seq >= $0.seq }) ?? true { bestExact = c }
                if bestFallback.map({ c.startMs != $0.startMs ? c.startMs > $0.startMs : c.seq >= $0.seq }) ?? true { bestFallback = c }
            }
            #expect(VideoWatchStatus.currentChapter(for: pos, in: chapters)?.id == (bestExact ?? bestFallback)?.id)

            // Short & arbitrary duration resumePositionMs bounds.
            let dur = rng.int64(in: 0...10_000)
            let lastPos = rng.int64(in: -100...15_000)
            let resumed = MediaFileTypes.resumePositionMs(lastPositionMs: lastPos, durationMs: dur)
            #expect(resumed >= 0 && resumed <= max(0, dur))
        }
        // Int64.max overflow check + short-clip preservation
        let edgeChap = Chapter(videoId: vid, seq: 1, title: "Max", startMs: Int64.max, endMs: Int64.max)
        #expect(VideoWatchStatus.currentChapter(for: Int64.max, in: [edgeChap])?.id == edgeChap.id)
        #expect(MediaFileTypes.resumePositionMs(lastPositionMs: 1_500, durationMs: 2_500) == 1_500)

        // HomeSections: single completed video never duplicated into recentlyImported, disjoint continueWatching & recentlyPlayed.
        let singleCompleted = VideoItem(contentHash: "h1", filePath: "/tmp/a.mp4", title: "A", durationMs: 100_000, lastPositionMs: 96_000, lastPlayedAt: Date())
        let singleSections = HomeSections.build(from: [singleCompleted])
        #expect(singleSections.continueWatching.isEmpty)
        #expect(singleSections.recentlyPlayed.count == 1)
        #expect(singleSections.recentlyImported.isEmpty)
    }
}
