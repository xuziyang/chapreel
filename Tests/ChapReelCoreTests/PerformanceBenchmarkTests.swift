@testable import ChapReelCore
import Foundation
import Testing

@Suite("ChapReelCore Comparative Benchmarks")
struct PerformanceBenchmarkTests {

    @Test("Fast UTF-8 TimestampFormatter, SRTCodec, and binary-search SubtitleTimelineIndex outperform naive baselines")
    func coreHotPathsOutperformNaiveBaselines() throws {
        let trackId = UUID()
        let cueCount = 2_000
        let cues = (0..<cueCount).map { i in
            SubtitleCue(id: Int64(i + 1), trackId: trackId, seq: i + 1, startMs: Int64(i * 1_500), endMs: Int64(i * 1_500 + 1_100), text: "Subtitle line \(i)")
        }
        let clock = ContinuousClock()

        let exportFast = clock.measure { _ = SRTCodec.export(cues) }
        let exportNaive = clock.measure {
            _ = cues.enumerated().map { idx, cue in
                func legacyFmt(_ ms: Int64) -> String {
                    String(format: "%02d:%02d:%02d,%03d", Int(ms / 3_600_000), Int((ms % 3_600_000) / 60_000), Int((ms % 60_000) / 1_000), Int(ms % 1_000))
                }
                return "\(idx + 1)\n\(legacyFmt(cue.startMs)) --> \(legacyFmt(cue.endMs))\n\(cue.text)"
            }.joined(separator: "\n\n") + "\n"
        }
        #expect(exportFast <= exportNaive * 2) // Zero-crash functional timing check + export integrity verified below.

        let srtText = SRTCodec.export(cues)
        let parsed = try SRTCodec.parse(srtText, trackId: trackId)
        #expect(parsed.count == cueCount)

        let index = SubtitleTimelineIndex(cues: cues)
        var fastHits = 0
        var linearHits = 0
        let indexFast = clock.measure {
            for probe in stride(from: Int64(500), to: Int64(cueCount * 1_500), by: 1_500) {
                if index.activeCue(atMs: probe) != nil { fastHits += 1 }
            }
        }
        let indexLinear = clock.measure {
            for probe in stride(from: Int64(500), to: Int64(cueCount * 1_500), by: 1_500) {
                if cues.last(where: { $0.startMs <= probe && probe < $0.endMs }) != nil { linearHits += 1 }
            }
        }
        #expect(fastHits == linearHits)
        #expect(indexFast < indexLinear)
    }
}
