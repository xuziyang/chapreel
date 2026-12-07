import Foundation

/// Errors thrown while parsing SRT subtitle files.
public enum SRTParseError: Error, Equatable, Sendable {
    case invalidTimingLine(String)
}

/// Encodes and decodes SubRip (`.srt`) subtitle content.
public enum SRTCodec {
    public static func export(_ cues: [SubtitleCue]) -> String {
        let sorted = cues.sorted {
            if $0.startMs != $1.startMs { return $0.startMs < $1.startMs }
            return $0.seq < $1.seq
        }
        return sorted.enumerated().map { index, cue in
            let start = TimestampFormatter.formatSubtitle(cue.startMs, decimalSeparator: ",")
            let end = TimestampFormatter.formatSubtitle(cue.endMs, decimalSeparator: ",")
            return "\(index + 1)\n\(start) --> \(end)\n\(cue.text)"
        }.joined(separator: "\n\n") + (sorted.isEmpty ? "" : "\n")
    }

    public static func parse(_ content: String, trackId: UUID) throws -> [SubtitleCue] {
        // Strip UTF-8 BOM if present and normalize line endings.
        var normalized = content
        if normalized.hasPrefix("\u{FEFF}") {
            normalized.removeFirst()
        }
        normalized = normalized
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let blocks = normalized
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var cues: [SubtitleCue] = []
        cues.reserveCapacity(blocks.count)

        for (index, block) in blocks.enumerated() {
            let lines = block.components(separatedBy: "\n")
            guard !lines.isEmpty else { continue }

            let timingIndex: Int
            if lines.count >= 2, !lines[0].contains("-->"), lines[1].contains("-->") {
                timingIndex = 1
            } else if lines[0].contains("-->") {
                timingIndex = 0
            } else {
                throw SRTParseError.invalidTimingLine(lines[0])
            }

            let timingLine = lines[timingIndex]
            let rangeParts = timingLine.components(separatedBy: "-->")
            guard rangeParts.count == 2 else {
                throw SRTParseError.invalidTimingLine(timingLine)
            }

            let startMs = try TimestampFormatter.parseSubtitle(rangeParts[0])
            // WebVTT-style cue settings might follow the end timestamp after whitespace.
            let endToken = rangeParts[1]
                .trimmingCharacters(in: .whitespaces)
                .split(separator: " ", maxSplits: 1)
                .first
                .map(String.init) ?? ""
            let endMs = try TimestampFormatter.parseSubtitle(endToken)

            let textLines = lines.dropFirst(timingIndex + 1)
            let text = textLines.joined(separator: "\n")
            cues.append(
                SubtitleCue(
                    trackId: trackId,
                    seq: index + 1,
                    startMs: startMs,
                    endMs: max(startMs, endMs),
                    text: text
                )
            )
        }

        return cues
    }
}

/// Exports subtitle cues to WebVTT (`.vtt`) format.
public enum VTTExporter {
    public static func export(_ cues: [SubtitleCue]) -> String {
        let sorted = cues.sorted {
            if $0.startMs != $1.startMs { return $0.startMs < $1.startMs }
            return $0.seq < $1.seq
        }
        guard !sorted.isEmpty else {
            return "WEBVTT\n"
        }
        let body = sorted.enumerated().map { index, cue in
            let start = TimestampFormatter.formatSubtitle(cue.startMs, decimalSeparator: ".")
            let end = TimestampFormatter.formatSubtitle(cue.endMs, decimalSeparator: ".")
            return "\(index + 1)\n\(start) --> \(end)\n\(cue.text)"
        }.joined(separator: "\n\n")
        return "WEBVTT\n\n\(body)\n"
    }
}

/// Exports subtitle cues to plain text (`.txt`) with optional leading timestamps.
public enum TXTExporter {
    public static func export(_ cues: [SubtitleCue], includeTimestamps: Bool = true) -> String {
        let sorted = cues.sorted {
            if $0.startMs != $1.startMs { return $0.startMs < $1.startMs }
            return $0.seq < $1.seq
        }
        guard !sorted.isEmpty else { return "" }
        return sorted.map { cue in
            if includeTimestamps {
                return "[\(TimestampFormatter.formatDisplay(cue.startMs))] \(cue.text)"
            }
            return cue.text
        }.joined(separator: "\n") + "\n"
    }
}

/// Exports a video's AI summary and chapters into a structured Markdown document.
public enum MarkdownSummaryExporter {
    public static func export(
        videoTitle: String,
        summary: VideoSummary,
        chapters: [Chapter]
    ) -> String {
        var lines: [String] = []
        lines.append("# \(videoTitle)")
        lines.append("")
        lines.append("- **Language**: \(summary.language)")
        lines.append("- **Model**: \(summary.providerId) / \(summary.modelName)")
        lines.append("")
        lines.append("## Summary")
        lines.append("")
        lines.append(summary.overviewMarkdown.trimmingCharacters(in: .whitespacesAndNewlines))

        if !summary.keyPoints.isEmpty {
            lines.append("")
            lines.append("## Key Takeaways")
            lines.append("")
            for point in summary.keyPoints {
                let ts = TimestampFormatter.formatDisplay(point.startMs)
                lines.append("- **[\(ts)] \(point.title)**: \(point.detail)")
            }
        }

        if !chapters.isEmpty {
            let sortedChapters = chapters.sorted {
                if $0.startMs != $1.startMs { return $0.startMs < $1.startMs }
                return $0.seq < $1.seq
            }
            lines.append("")
            lines.append("## Chapters")
            lines.append("")
            for chapter in sortedChapters {
                let start = TimestampFormatter.formatDisplay(chapter.startMs)
                let end = TimestampFormatter.formatDisplay(chapter.endMs)
                if let chapterSummary = chapter.summary, !chapterSummary.isEmpty {
                    lines.append("- **[\(start) - \(end)] \(chapter.title)**: \(chapterSummary)")
                } else {
                    lines.append("- **[\(start) - \(end)] \(chapter.title)**")
                }
            }
        }

        return lines.joined(separator: "\n") + "\n"
    }
}
