import ChapReelCore
import Foundation

/// A contiguous window of timestamped subtitle lines formatted for an LLM prompt.
public struct TranscriptChunk: Equatable, Sendable {
    public let index: Int
    public let cues: [SubtitleCue]
    public let formattedText: String
    public let startMs: Int64
    public let endMs: Int64

    public init(
        index: Int,
        cues: [SubtitleCue],
        formattedText: String,
        startMs: Int64,
        endMs: Int64
    ) {
        self.index = index
        self.cues = cues
        self.formattedText = formattedText
        self.startMs = startMs
        self.endMs = endMs
    }
}

/// Formats timestamped subtitle cues and splits long transcripts into context-safe chunks.
public enum TranscriptChunker {
    public static func formatLine(for cue: SubtitleCue) -> String {
        let cleaned = cue.text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return "[#\(cue.seq) \(TimestampFormatter.formatDisplay(cue.startMs))] \(cleaned)"
    }

    public static func chunk(
        cues: [SubtitleCue],
        maxCharactersPerChunk: Int = 12_000,
        overlapCueCount: Int = 2
    ) -> [TranscriptChunk] {
        let sorted = cues.sorted {
            if $0.startMs != $1.startMs { return $0.startMs < $1.startMs }
            return $0.seq < $1.seq
        }
        guard !sorted.isEmpty else { return [] }

        let limit = max(200, maxCharactersPerChunk)
        let overlap = max(0, overlapCueCount)

        var chunks: [TranscriptChunk] = []
        var cursor = 0
        var chunkIndex = 0

        while cursor < sorted.count {
            var selected: [SubtitleCue] = []
            var lines: [String] = []
            var currentLength = 0
            var nextIndex = cursor

            while nextIndex < sorted.count {
                let cue = sorted[nextIndex]
                let line = formatLine(for: cue)
                let addition = (lines.isEmpty ? 0 : 1) + line.count

                if !lines.isEmpty, currentLength + addition > limit {
                    break
                }

                selected.append(cue)
                lines.append(line)
                currentLength += addition
                nextIndex += 1
            }

            if let first = selected.first, let last = selected.last {
                chunks.append(
                    TranscriptChunk(
                        index: chunkIndex,
                        cues: selected,
                        formattedText: lines.joined(separator: "\n"),
                        startMs: first.startMs,
                        endMs: max(first.startMs, last.endMs)
                    )
                )
                chunkIndex += 1
            }

            if nextIndex >= sorted.count {
                break
            }

            let step = max(1, selected.count - min(overlap, selected.count - 1))
            cursor += step
        }

        return chunks
    }
}

/// Extracts structured JSON from raw LLM completions (handling `<think>` tags, markdown fences, or prose wrappers).
public enum LLMJSONExtractor {
    public static func extractJSONString(from raw: String) throws -> String {
        var text = stripThinkingBlocks(raw)
        text = stripMarkdownFences(text)

        if let balanced = extractFirstBalancedJSON(in: text) {
            return balanced
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LLMError.decodingFailed("Empty LLM response")
        }
        throw LLMError.decodingFailed("No balanced JSON object or array found")
    }

    public static func decode<T: Decodable>(_ type: T.Type, from raw: String) throws -> T {
        let jsonString = try extractJSONString(from: raw)
        guard let data = jsonString.data(using: .utf8) else {
            throw LLMError.decodingFailed("Invalid UTF-8 in extracted JSON")
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw LLMError.decodingFailed(error.localizedDescription)
        }
    }

    private static func stripThinkingBlocks(_ input: String) -> String {
        var result = input
        while let openRange = result.range(of: "<think>"),
              let closeRange = result.range(of: "</think>", range: openRange.upperBound..<result.endIndex)
        {
            result.removeSubrange(openRange.lowerBound..<closeRange.upperBound)
        }
        return result
    }

    private static func stripMarkdownFences(_ input: String) -> String {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let fenceStart = trimmed.range(of: "```") else {
            return trimmed
        }

        var afterFence = trimmed[fenceStart.upperBound...]
        if let newlineIndex = afterFence.firstIndex(of: "\n") {
            let header = afterFence[..<newlineIndex].trimmingCharacters(in: .whitespaces)
            if header.isEmpty || header.lowercased() == "json" {
                afterFence = afterFence[afterFence.index(after: newlineIndex)...]
            }
        }
        if let fenceEnd = afterFence.range(of: "```") {
            return String(afterFence[..<fenceEnd.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return String(afterFence).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func extractFirstBalancedJSON(in text: String) -> String? {
        guard let startIndex = text.firstIndex(where: { $0 == "{" || $0 == "[" }) else {
            return nil
        }

        let opening = text[startIndex]
        let closing: Character = (opening == "{") ? "}" : "]"

        var depth = 0
        var inString = false
        var escaped = false
        var index = startIndex

        while index < text.endIndex {
            let ch = text[index]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    inString = true
                } else if ch == opening {
                    depth += 1
                } else if ch == closing {
                    depth -= 1
                    if depth == 0 {
                        return String(text[startIndex...index])
                    }
                }
            }
            index = text.index(after: index)
        }

        return nil
    }
}
