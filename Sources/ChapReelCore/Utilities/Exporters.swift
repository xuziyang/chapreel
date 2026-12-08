import Foundation

/// Shared protocol for timeline items ordered by `(startMs, seq)`.
public protocol TimelineOrdered {
    var startMs: Int64 { get }
    var seq: Int { get }
}

extension SubtitleCue: TimelineOrdered {}
extension Chapter: TimelineOrdered {}

public extension Sequence where Element: TimelineOrdered {
    /// Returns elements sorted by `(startMs, seq)` ascending, skipping a sort allocation when already ordered.
    func sortedByTimeline() -> [Element] {
        let array = Array(self)
        guard array.count > 1 else { return array }
        let isSorted = (1..<array.count).allSatisfy { i in
            let a = array[i - 1], b = array[i]
            return a.startMs < b.startMs || (a.startMs == b.startMs && a.seq <= b.seq)
        }
        if isSorted { return array }
        return array.sorted { $0.startMs != $1.startMs ? $0.startMs < $1.startMs : $0.seq < $1.seq }
    }
}

/// Errors thrown while parsing SRT subtitle files.
public enum SRTParseError: Error, Equatable, Sendable { case invalidTimingLine(String) }

/// Encodes and decodes SubRip (`.srt`) subtitle content.
public enum SRTCodec {
    fileprivate static func exportCueBlocks(_ cues: [SubtitleCue], decimalSeparator: Character) -> String {
        let sorted = cues.sortedByTimeline()
        guard !sorted.isEmpty else { return "" }
        var output = String()
        output.reserveCapacity(sorted.count * 64)
        for (index, cue) in sorted.enumerated() {
            if index > 0 { output.append("\n\n") }
            let startMs = max(0, cue.startMs), endMs = max(startMs, cue.endMs)
            output.append("\(index + 1)\n\(TimestampFormatter.formatSubtitle(startMs, decimalSeparator: decimalSeparator)) --> \(TimestampFormatter.formatSubtitle(endMs, decimalSeparator: decimalSeparator))\n")
            output.append(sanitizeCueText(cue.text))
        }
        output.append("\n")
        return output
    }

    private static func sanitizeCueText(_ raw: String) -> String {
        if raw.utf8.allSatisfy({ $0 != 0x0D && $0 != 0x0A }) { return raw }
        return raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.allSatisfy(\.isWhitespace) }
            .joined(separator: "\n")
    }

    public static func export(_ cues: [SubtitleCue]) -> String { exportCueBlocks(cues, decimalSeparator: ",") }

    public static func parse(_ content: String, trackId: UUID) throws -> [SubtitleCue] {
        let source = content.hasPrefix("\u{FEFF}") ? content.dropFirst() : content[...]
        let utf8 = source.utf8
        var blocks: [[Substring]] = [], currentBlock: [Substring] = [], idx = utf8.startIndex

        while idx < utf8.endIndex {
            var lineEnd = idx
            while lineEnd < utf8.endIndex && utf8[lineEnd] != 0x0A && utf8[lineEnd] != 0x0D { lineEnd = utf8.index(after: lineEnd) }
            let line = Substring(utf8[idx..<lineEnd])
            if line.allSatisfy(\.isWhitespace) {
                if !currentBlock.isEmpty { blocks.append(currentBlock); currentBlock.removeAll(keepingCapacity: true) }
            } else { currentBlock.append(line) }
            if lineEnd < utf8.endIndex {
                let next = utf8.index(after: lineEnd)
                idx = (utf8[lineEnd] == 0x0D && next < utf8.endIndex && utf8[next] == 0x0A) ? utf8.index(after: next) : next
            } else { idx = lineEnd }
        }
        if !currentBlock.isEmpty { blocks.append(currentBlock) }

        var cues: [SubtitleCue] = []; cues.reserveCapacity(blocks.count)
        for (index, lines) in blocks.enumerated() {
            let timingIndex: Int
            if lines.count >= 2, !lines[0].contains("-->"), lines[1].contains("-->") { timingIndex = 1 }
            else if lines[0].contains("-->") { timingIndex = 0 }
            else { throw SRTParseError.invalidTimingLine(String(lines[0])) }

            let timingLine = lines[timingIndex]
            guard let arrow = timingLine.range(of: "-->"), !timingLine[arrow.upperBound...].contains("-->") else {
                throw SRTParseError.invalidTimingLine(String(timingLine))
            }
            let startMs = try TimestampFormatter.parseSubtitle(timingLine[..<arrow.lowerBound])
            let endToken = timingLine[arrow.upperBound...].drop(while: \.isWhitespace).prefix(while: { !$0.isWhitespace })
            let endMs = try TimestampFormatter.parseSubtitle(endToken)
            cues.append(SubtitleCue(trackId: trackId, seq: index + 1, startMs: startMs, endMs: max(startMs, endMs), text: lines[(timingIndex + 1)...].joined(separator: "\n")))
        }
        return cues
    }
}

/// Exports subtitle cues to WebVTT (`.vtt`) format.
public enum VTTExporter {
    public static func export(_ cues: [SubtitleCue]) -> String {
        let body = SRTCodec.exportCueBlocks(cues, decimalSeparator: ".")
        return body.isEmpty ? "WEBVTT\n" : "WEBVTT\n\n\(body)"
    }
}

/// Exports subtitle cues to plain text (`.txt`) with optional leading timestamps.
public enum TXTExporter {
    public static func export(_ cues: [SubtitleCue], includeTimestamps: Bool = true) -> String {
        let sorted = cues.sortedByTimeline()
        guard !sorted.isEmpty else { return "" }
        return sorted.map { includeTimestamps ? "[\(TimestampFormatter.formatDisplay($0.startMs))] \($0.text)" : $0.text }.joined(separator: "\n") + "\n"
    }
}

/// Exports a video's AI summary and chapters into a structured Markdown document.
public enum MarkdownSummaryExporter {
    public static func export(videoTitle: String, summary: VideoSummary, chapters: [Chapter]) -> String {
        var lines = ["# \(videoTitle)", "", "- **Language**: \(summary.language)", "- **Model**: \(summary.providerId) / \(summary.modelName)",
                     "", "## Summary", "", summary.overviewMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)]
        if !summary.keyPoints.isEmpty {
            lines.append(contentsOf: ["", "## Key Takeaways", ""] + summary.keyPoints.map { "- **[\(TimestampFormatter.formatDisplay($0.startMs))] \($0.title)**: \($0.detail)" })
        }
        if !chapters.isEmpty {
            lines.append(contentsOf: ["", "## Chapters", ""] + chapters.sortedByTimeline().map { ch in
                let range = "\(TimestampFormatter.formatDisplay(ch.startMs)) - \(TimestampFormatter.formatDisplay(ch.endMs))"
                return (ch.summary?.isEmpty == false) ? "- **[\(range)] \(ch.title)**: \(ch.summary!)" : "- **[\(range)] \(ch.title)**"
            })
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
