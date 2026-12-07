import Foundation

/// Sorted, O(log N) binary-search index over subtitle cues for smooth
/// real-time playback synchronization, navigation, and keyword filtering.
public struct SubtitleTimelineIndex: Sendable {
    public let cues: [SubtitleCue]

    public init(cues: [SubtitleCue]) {
        self.cues = cues.sorted {
            if $0.startMs != $1.startMs {
                return $0.startMs < $1.startMs
            }
            return $0.seq < $1.seq
        }
    }

    /// Returns the array index of the active cue at `positionMs`, or `nil` when
    /// `positionMs` falls outside all cues (including silence gaps).
    public func activeCueIndex(atMs positionMs: Int64) -> Int? {
        guard !cues.isEmpty else { return nil }

        // Binary search for the upper bound (first index where startMs > positionMs).
        var low = 0
        var high = cues.count
        while low < high {
            let mid = low + (high - low) / 2
            if cues[mid].startMs <= positionMs {
                low = mid + 1
            } else {
                high = mid
            }
        }

        let candidateUpper = low - 1
        guard candidateUpper >= 0 else { return nil }

        // Prefer the latest cue among overlapping cues that covers `positionMs`,
        // walking back a bounded window if the latest cue already ended.
        var idx = candidateUpper
        var inspected = 0
        while idx >= 0 && inspected < 16 {
            let cue = cues[idx]
            if positionMs >= cue.startMs && positionMs <= cue.endMs {
                return idx
            }
            idx -= 1
            inspected += 1
        }
        return nil
    }

    public func activeCue(atMs positionMs: Int64) -> SubtitleCue? {
        guard let index = activeCueIndex(atMs: positionMs) else { return nil }
        return cues[index]
    }

    /// Filters cues by case-insensitive substring match on `text` or `translatedText`.
    public func filter(query: String) -> [SubtitleCue] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return cues }

        return cues.filter { cue in
            if cue.text.localizedCaseInsensitiveContains(trimmed) {
                return true
            }
            if let translated = cue.translatedText,
               translated.localizedCaseInsensitiveContains(trimmed) {
                return true
            }
            return false
        }
    }

    /// Returns the cue immediately preceding `positionMs` (or the cue before the active cue).
    public func previousCue(beforeMs positionMs: Int64) -> SubtitleCue? {
        guard !cues.isEmpty else { return nil }
        if let activeIdx = activeCueIndex(atMs: positionMs) {
            return activeIdx > 0 ? cues[activeIdx - 1] : cues[0]
        }

        var low = 0
        var high = cues.count
        while low < high {
            let mid = low + (high - low) / 2
            if cues[mid].startMs < positionMs {
                low = mid + 1
            } else {
                high = mid
            }
        }
        let prevIdx = low - 1
        return prevIdx >= 0 ? cues[prevIdx] : nil
    }

    /// Returns the next cue whose `startMs` is strictly after `positionMs`.
    public func nextCue(afterMs positionMs: Int64) -> SubtitleCue? {
        guard !cues.isEmpty else { return nil }

        var low = 0
        var high = cues.count
        while low < high {
            let mid = low + (high - low) / 2
            if cues[mid].startMs <= positionMs {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low < cues.count ? cues[low] : nil
    }
}
