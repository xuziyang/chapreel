import Foundation

/// Sorted, O(log N) binary-search index over subtitle cues for smooth
/// real-time playback synchronization, navigation, and keyword filtering.
public struct SubtitleTimelineIndex: Sendable {
    public let cues: [SubtitleCue]
    private let prefixMaxEndMs: [Int64]
    private let estimatedEndMs: [Int64]

    public init(cues: [SubtitleCue]) {
        let sorted = cues.sortedByTimeline()
        self.cues = sorted
        var maxEnds: [Int64] = []
        var estEnds: [Int64] = []
        maxEnds.reserveCapacity(sorted.count)
        estEnds.reserveCapacity(sorted.count)
        var runningMax: Int64 = Int64.min
        for cue in sorted {
            if cue.endMs > runningMax {
                runningMax = cue.endMs
            }
            maxEnds.append(runningMax)
            let speechEnd = Self.saturatingAdd(cue.startMs, Self.estimatedSpeechDurationMs(for: cue.text))
            estEnds.append(max(cue.endMs, speechEnd))
        }
        self.prefixMaxEndMs = maxEnds
        self.estimatedEndMs = estEnds
    }

    /// Returns the first index where `predicate(cues[index])` is `false` (binary partition).
    private func partitionIndex(where predicate: (SubtitleCue) -> Bool) -> Int {
        var low = 0
        var high = cues.count
        while low < high {
            let mid = low + (high - low) / 2
            if predicate(cues[mid]) {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    /// Returns the array index of the active cue at `positionMs`, or `nil` when
    /// `positionMs` falls outside all cues (including silence gaps).
    public func activeCueIndex(atMs positionMs: Int64) -> Int? {
        guard !cues.isEmpty else { return nil }

        let upper = partitionIndex { $0.startMs <= positionMs } - 1
        guard upper >= 0 else { return nil }

        var idx = upper
        while idx >= 0 && prefixMaxEndMs[idx] >= positionMs {
            let cue = cues[idx]
            if positionMs >= cue.startMs && positionMs <= cue.endMs {
                return idx
            }
            idx -= 1
        }
        return nil
    }

    public func activeCue(atMs positionMs: Int64) -> SubtitleCue? {
        guard let index = activeCueIndex(atMs: positionMs) else { return nil }
        return cues[index]
    }

    /// Default tolerance used to keep the previous cue on screen across brief gaps.
    public static let defaultDisplayHoldMs: Int64 = 2_000

    /// Upper bound on estimated spoken duration for a single cue.
    public static let maxEstimatedSpeechDurationMs: Int64 = 120_000

    /// Estimates spoken duration in milliseconds from cue text so truncated/capped
    /// cue end timestamps (such as 8s-capped subtitles) stay visible until the
    /// utterance finishes, without changing persisted timestamps.
    public static func estimatedSpeechDurationMs(for text: String) -> Int64 {
        var totalMs: Int64 = 0
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace { continue }
            let stepMs: Int64
            if Self.isCJKSyllabicScalar(scalar) {
                stepMs = 400
            } else if Self.isPausePunctuationScalar(scalar) {
                stepMs = 160
            } else if scalar.properties.isAlphabetic || scalar.properties.numericType != nil {
                stepMs = 100
            } else {
                stepMs = 0
            }
            if stepMs > 0 {
                totalMs += stepMs
                if totalMs >= maxEstimatedSpeechDurationMs {
                    return maxEstimatedSpeechDurationMs
                }
            }
        }
        return totalMs
    }

    private static func isCJKSyllabicScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF,
             0x4E00...0x9FFF,
             0xF900...0xFAFF,
             0x20000...0x2FA1F,
             0x3040...0x30FF,
             0x31F0...0x31FF,
             0x1100...0x11FF,
             0x3130...0x318F,
             0xAC00...0xD7AF:
            return true
        default:
            return false
        }
    }

    private static func isPausePunctuationScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case ",", ".", "!", "?", ";", ":", "、", "。", "，", "！", "？", "；", "：", "…":
            return true
        default:
            return false
        }
    }

    private static func saturatingAdd(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        guard overflow else { return sum }
        return rhs >= 0 ? Int64.max : Int64.min
    }

    /// Returns the cue that should be rendered at `positionMs`, holding the previous
    /// cue across truncated end timestamps and brief gaps. Subtitle generators and
    /// Whisper segments often truncate `endMs` before the audible speech finishes, so
    /// display hold extends up to `max(endMs, startMs + estimatedSpeechDurationMs) + maxHoldMs`,
    /// capped strictly before the next cue's `startMs` so genuine silences still clear.
    public func displayCue(atMs positionMs: Int64, maxHoldMs: Int64 = SubtitleTimelineIndex.defaultDisplayHoldMs) -> SubtitleCue? {
        if let active = activeCue(atMs: positionMs) { return active }
        guard maxHoldMs > 0, !cues.isEmpty else { return nil }

        let lastStartedIndex = partitionIndex { $0.startMs <= positionMs } - 1
        guard lastStartedIndex >= 0 else { return nil }
        let candidate = cues[lastStartedIndex]
        guard positionMs > candidate.endMs else { return nil }

        let nextStartMs = lastStartedIndex + 1 < cues.count ? cues[lastStartedIndex + 1].startMs : Int64.max
        let holdLimitMs = min(Self.saturatingAdd(estimatedEndMs[lastStartedIndex], maxHoldMs), nextStartMs)
        return positionMs < holdLimitMs ? candidate : nil
    }

    /// Filters cues by case-insensitive substring match on `text`.
    public func filter(query: String) -> [SubtitleCue] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return cues }

        return cues.filter { cue in
            cue.text.localizedCaseInsensitiveContains(trimmed)
        }
    }

    /// Returns the cue immediately preceding `positionMs` (or the cue before the active cue),
    /// ensuring strict backward progress on `startMs` when seeking to the returned cue.
    public func previousCue(beforeMs positionMs: Int64) -> SubtitleCue? {
        guard !cues.isEmpty else { return nil }
        let beforePosIdx = partitionIndex { $0.startMs < positionMs } - 1
        if let activeIdx = activeCueIndex(atMs: positionMs) {
            if beforePosIdx > activeIdx {
                return cues[beforePosIdx]
            }
            let activeStart = cues[activeIdx].startMs
            let prevIdx = partitionIndex { $0.startMs < activeStart } - 1
            return prevIdx >= 0 ? cues[prevIdx] : nil
        }
        return beforePosIdx >= 0 ? cues[beforePosIdx] : nil
    }

    /// Returns the next cue whose `startMs` is strictly after `positionMs`.
    public func nextCue(afterMs positionMs: Int64) -> SubtitleCue? {
        guard !cues.isEmpty else { return nil }
        let idx = partitionIndex { $0.startMs <= positionMs }
        return idx < cues.count ? cues[idx] : nil
    }
}
