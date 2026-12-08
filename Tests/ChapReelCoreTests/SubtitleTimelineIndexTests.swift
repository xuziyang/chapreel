@testable import ChapReelCore
import Foundation
import Testing

@Suite("SubtitleTimelineIndex Tests")
struct SubtitleTimelineIndexTests {
    private func makeCue(
        seq: Int,
        startMs: Int64,
        endMs: Int64,
        text: String
    ) -> SubtitleCue {
        SubtitleCue(
            id: Int64(seq),
            trackId: UUID(),
            seq: seq,
            startMs: startMs,
            endMs: endMs,
            text: text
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

    @Test("Display lookup holds previous cue across brief gaps but clears long silences")
    func displayCueHoldsAcrossBriefGaps() {
        let cues = [
            makeCue(seq: 1, startMs: 1_000, endMs: 2_000, text: "First"),
            makeCue(seq: 2, startMs: 2_500, endMs: 3_500, text: "Second"),
            makeCue(seq: 3, startMs: 8_000, endMs: 9_000, text: "Third")
        ]
        let index = SubtitleTimelineIndex(cues: cues)

        // Brief gap: keep the previous line until the next cue starts.
        #expect(index.displayCue(atMs: 2_200, maxHoldMs: 1_000)?.seq == 1)
        #expect(index.displayCue(atMs: 2_499, maxHoldMs: 1_000)?.seq == 1)
        #expect(index.displayCue(atMs: 2_500, maxHoldMs: 1_000)?.seq == 2)

        // Long silence: hold only up to the tolerance, then clear.
        #expect(index.displayCue(atMs: 4_400, maxHoldMs: 1_000)?.seq == 2)
        #expect(index.displayCue(atMs: 4_500, maxHoldMs: 1_000) == nil)
        #expect(index.displayCue(atMs: 6_000, maxHoldMs: 1_000) == nil)

        // The final cue also holds briefly after its end.
        #expect(index.displayCue(atMs: 9_500, maxHoldMs: 1_000)?.seq == 3)
        #expect(index.displayCue(atMs: 10_100, maxHoldMs: 1_000) == nil)

        // Active cue and default tolerance remain unchanged.
        #expect(index.activeCue(atMs: 4_000) == nil)
        #expect(index.displayCue(atMs: 4_500)?.seq == 2)
    }

    @Test("Display lookup keeps long truncated Chinese and English cues visible while clearing genuine silences")
    func displayCueExtendsTruncatedLongUtterancesWithoutHoldingRealSilences() {
        let longChinese = String(repeating: "然后我们继续来看一下这个案例的细节", count: 5) + "。" // 86 scalars
        let longEnglish = String(repeating: "This sentence continues well past the eight second mark ", count: 3) + "today."
        let cues = [
            makeCue(seq: 1, startMs: 16_860, endMs: 24_860, text: "我们再等 1分钟啊。"),
            makeCue(seq: 2, startMs: 47_880, endMs: 55_880, text: longChinese),
            makeCue(seq: 3, startMs: 70_920, endMs: 73_920, text: longEnglish),
            makeCue(seq: 4, startMs: 85_000, endMs: 87_000, text: "Okay thanks.")
        ]
        let index = SubtitleTimelineIndex(cues: cues)

        // Short Chinese cue followed by a 23s silence still clears after defaultDisplayHoldMs (2s).
        #expect(index.displayCue(atMs: 25_500)?.seq == 1)
        #expect(index.displayCue(atMs: 26_859)?.seq == 1)
        #expect(index.displayCue(atMs: 26_860) == nil)
        #expect(index.displayCue(atMs: 35_000) == nil)

        // Long Chinese cue capped at 8s stays visible until the next cue begins.
        #expect(index.displayCue(atMs: 56_000)?.seq == 2)
        #expect(index.displayCue(atMs: 65_000)?.seq == 2)
        #expect(index.displayCue(atMs: 70_919)?.seq == 2)
        #expect(index.displayCue(atMs: 70_920)?.seq == 3)

        // Long English cue with truncated endMs stays visible until the next cue begins.
        #expect(index.displayCue(atMs: 75_000)?.seq == 3)
        #expect(index.displayCue(atMs: 84_999)?.seq == 3)
        #expect(index.displayCue(atMs: 85_000)?.seq == 4)

        // Short English cue clears after endMs + defaultDisplayHoldMs.
        #expect(index.displayCue(atMs: 88_999)?.seq == 4)
        #expect(index.displayCue(atMs: 89_000) == nil)

        // maxHoldMs == 0 strictly disables post-endMs extension even for long cues.
        #expect(index.displayCue(atMs: 56_000, maxHoldMs: 0) == nil)
        #expect(index.displayCue(atMs: 75_000, maxHoldMs: 0) == nil)
    }

    @Test("Speech duration estimation caps safely and handles near-Int64.max timestamps")
    func speechDurationCapAndOverflowSafety() {
        let hugeChinese = String(repeating: "中", count: 1_000)
        let hugeEnglish = String(repeating: "word ", count: 500)
        #expect(SubtitleTimelineIndex.estimatedSpeechDurationMs(for: hugeChinese) == SubtitleTimelineIndex.maxEstimatedSpeechDurationMs)
        #expect(SubtitleTimelineIndex.estimatedSpeechDurationMs(for: hugeEnglish) == SubtitleTimelineIndex.maxEstimatedSpeechDurationMs)
        #expect(SubtitleTimelineIndex.estimatedSpeechDurationMs(for: "   \n\t  ") == 0)

        let nearMaxCue = makeCue(seq: 1, startMs: Int64.max - 500, endMs: Int64.max - 100, text: hugeChinese)
        let index = SubtitleTimelineIndex(cues: [nearMaxCue])
        #expect(index.displayCue(atMs: Int64.max - 50)?.seq == 1)
        #expect(index.displayCue(atMs: Int64.max) == nil)
    }

    @Test("Filtering handles English case-insensitive, Chinese, and empty query")
    func keywordFiltering() {
        let cues = [
            makeCue(seq: 1, startMs: 0, endMs: 1_000, text: "Welcome to Swift Concurrency"),
            makeCue(seq: 2, startMs: 1_000, endMs: 2_000, text: "梯度下降推导"),
            makeCue(seq: 3, startMs: 2_000, endMs: 3_000, text: "Closing remarks")
        ]
        let index = SubtitleTimelineIndex(cues: cues)

        #expect(index.filter(query: "   ").count == 3)
        #expect(index.filter(query: "concurrency").map(\.seq) == [1])
        #expect(index.filter(query: "梯度").map(\.seq) == [2])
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
