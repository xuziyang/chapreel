@testable import ChapReelCore
import Foundation
import Testing

@Suite("SubtitleTimelineIndex Tests")
struct SubtitleTimelineIndexTests {
    private func makeCue(
        seq: Int,
        startMs: Int64,
        endMs: Int64,
        text: String,
        translated: String? = nil
    ) -> SubtitleCue {
        SubtitleCue(
            id: Int64(seq),
            trackId: UUID(),
            seq: seq,
            startMs: startMs,
            endMs: endMs,
            text: text,
            translatedText: translated
        )
    }

    @Test("Boundary lookups, silence gaps, and overlapping cues")
    func boundaryAndOverlapLookups() {
        let cues = [
            makeCue(seq: 1, startMs: 1_000, endMs: 3_000, text: "First"),
            makeCue(seq: 2, startMs: 5_000, endMs: 8_000, text: "Second"),
            makeCue(seq: 3, startMs: 7_000, endMs: 10_000, text: "Overlapping Third")
        ]
        let index = SubtitleTimelineIndex(cues: cues.reversed())

        #expect(index.activeCue(atMs: 500) == nil)
        #expect(index.activeCue(atMs: 1_000)?.seq == 1)
        #expect(index.activeCue(atMs: 2_000)?.seq == 1)
        #expect(index.activeCue(atMs: 3_000)?.seq == 1)
        #expect(index.activeCue(atMs: 4_000) == nil)
        #expect(index.activeCue(atMs: 5_500)?.seq == 2)
        #expect(index.activeCue(atMs: 7_500)?.seq == 3)
        #expect(index.activeCue(atMs: 10_000)?.seq == 3)
        #expect(index.activeCue(atMs: 12_000) == nil)
    }

    @Test("Filtering handles English case-insensitive, Chinese, translated text, and empty query")
    func keywordFiltering() {
        let cues = [
            makeCue(seq: 1, startMs: 0, endMs: 1_000, text: "Welcome to Swift Concurrency", translated: "欢迎来到 Swift 并发"),
            makeCue(seq: 2, startMs: 1_000, endMs: 2_000, text: "梯度下降推导", translated: "Gradient descent derivation"),
            makeCue(seq: 3, startMs: 2_000, endMs: 3_000, text: "Closing remarks")
        ]
        let index = SubtitleTimelineIndex(cues: cues)

        #expect(index.filter(query: "   ").count == 3)
        #expect(index.filter(query: "concurrency").map(\.seq) == [1])
        #expect(index.filter(query: "梯度").map(\.seq) == [2])
        #expect(index.filter(query: "gradient").map(\.seq) == [2])
        #expect(index.filter(query: "nonexistent").isEmpty)
    }

    @Test("Previous and next cue navigation")
    func previousAndNextNavigation() {
        let cues = [
            makeCue(seq: 1, startMs: 1_000, endMs: 2_000, text: "One"),
            makeCue(seq: 2, startMs: 5_000, endMs: 6_000, text: "Two"),
            makeCue(seq: 3, startMs: 9_000, endMs: 10_000, text: "Three")
        ]
        let index = SubtitleTimelineIndex(cues: cues)

        #expect(index.nextCue(afterMs: 0)?.seq == 1)
        #expect(index.nextCue(afterMs: 1_500)?.seq == 2)
        #expect(index.nextCue(afterMs: 9_500) == nil)

        #expect(index.previousCue(beforeMs: 500) == nil)
        #expect(index.previousCue(beforeMs: 5_500)?.seq == 1)
        #expect(index.previousCue(beforeMs: 7_000)?.seq == 2)
        #expect(index.previousCue(beforeMs: 12_000)?.seq == 3)
    }

    @Test("Scale lookup across 3000 cues completes well under 0.2s")
    func largeScaleBinarySearchPerformance() {
        let cues = (1...3_000).map { i in
            let start = Int64(i * 2_000)
            return makeCue(seq: i, startMs: start, endMs: start + 1_500, text: "Cue \(i)")
        }
        let index = SubtitleTimelineIndex(cues: cues)

        let started = ContinuousClock.now
        var hits = 0
        for step in 0..<10_000 {
            let pos = Int64(((step % 3_000) + 1) * 2_000 + 500)
            if let cue = index.activeCue(atMs: pos), cue.seq == (step % 3_000) + 1 {
                hits += 1
            }
        }
        let elapsed = started.duration(to: .now)
        #expect(hits == 10_000)
        #expect(elapsed < .milliseconds(200))
    }
}
