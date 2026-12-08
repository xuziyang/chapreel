import ChapReelCore
import Foundation

/// A contiguous window of timestamped subtitle lines formatted for an LLM prompt.
public struct TranscriptChunk: Equatable, Sendable {
    public let index: Int; public let cues: [SubtitleCue]; public let formattedText: String
    public let startMs: Int64; public let endMs: Int64
    public init(index: Int, cues: [SubtitleCue], formattedText: String, startMs: Int64, endMs: Int64) {
        self.index = index; self.cues = cues; self.formattedText = formattedText; self.startMs = startMs; self.endMs = endMs
    }
}

/// Formats timestamped subtitle cues and splits long transcripts into context-safe chunks.
public enum TranscriptChunker {
    private static func cleanCueText(_ text: String) -> String {
        let u = text.utf8
        if let f = u.first, let l = u.last, f > 0x20, l > 0x20, u.allSatisfy({ $0 != 0x0A && $0 != 0x0D }) {
            return text
        }
        return text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func formatLine(for cue: SubtitleCue) -> String {
        "[#\(cue.seq) \(TimestampFormatter.formatDisplay(cue.startMs))] \(cleanCueText(cue.text))"
    }

    public static func chunk(cues: [SubtitleCue], maxCharactersPerChunk: Int = 12_000, overlapCueCount: Int = 2) -> [TranscriptChunk] {
        let sorted = cues.sortedByTimeline()
        guard !sorted.isEmpty else { return [] }
        let limit = max(200, maxCharactersPerChunk), overlap = max(0, overlapCueCount)
        var chunks: [TranscriptChunk] = [], cursor = 0, chunkIndex = 0

        while cursor < sorted.count {
            var selected: [SubtitleCue] = [], lines: [String] = [], currentLen = 0, nextIdx = cursor
            while nextIdx < sorted.count {
                let cue = sorted[nextIdx], line = formatLine(for: cue)
                let add = (lines.isEmpty ? 0 : 1) + line.count
                if !lines.isEmpty, currentLen + add > limit { break }
                selected.append(cue); lines.append(line); currentLen += add; nextIdx += 1
            }
            if let first = selected.first {
                chunks.append(TranscriptChunk(index: chunkIndex, cues: selected, formattedText: lines.joined(separator: "\n"),
                    startMs: first.startMs, endMs: selected.reduce(first.startMs) { max($0, $1.endMs) }))
                chunkIndex += 1
            }
            if nextIdx >= sorted.count { break }
            cursor += max(1, selected.count - min(overlap, selected.count - 1))
        }
        return chunks
    }

    /// Groups dense consecutive cues into timestamp-anchored blocks for faster chaptering, then splits into chunks.
    public static func chunkForChaptering(
        cues: [SubtitleCue],
        maxCharactersPerChunk: Int = 12_000,
        overlapBlockCount: Int = 1,
        maxWindowMs: Int64? = nil,
        maxBlockCharacters: Int? = nil,
        pauseBreakMs: Int64 = 1_500,
        sentenceBreakMinMs: Int64 = 6_000
    ) -> [TranscriptChunk] {
        chunkPreSortedForChaptering(
            sortedCues: cues.sortedByTimeline(),
            maxCharactersPerChunk: maxCharactersPerChunk,
            overlapBlockCount: overlapBlockCount,
            maxWindowMs: maxWindowMs,
            maxBlockCharacters: maxBlockCharacters,
            pauseBreakMs: pauseBreakMs,
            sentenceBreakMinMs: sentenceBreakMinMs
        )
    }

    internal static func chunkPreSortedForChaptering(
        sortedCues: [SubtitleCue],
        maxCharactersPerChunk: Int = 12_000,
        overlapBlockCount: Int = 1,
        maxWindowMs: Int64? = nil,
        maxBlockCharacters: Int? = nil,
        pauseBreakMs: Int64 = 1_500,
        sentenceBreakMinMs: Int64 = 6_000
    ) -> [TranscriptChunk] {
        guard let firstCue = sortedCues.first, let lastCue = sortedCues.last else { return [] }

        let lastEnd = max(lastCue.startMs, lastCue.endMs)
        let (spanDiff, spanOverflow) = lastEnd.subtractingReportingOverflow(firstCue.startMs)
        let spanMs: Int64 = spanOverflow ? Int64.max : max(0, spanDiff)
        let isLongTranscript = sortedCues.count > 1_200 || spanMs > 3_600_000
        let effectiveWindowMs = max(1_000, maxWindowMs ?? (isLongTranscript ? 25_000 : 15_000))
        let effectiveMaxBlockChars = max(60, maxBlockCharacters ?? (isLongTranscript ? 380 : 260))

        struct CompactedBlock {
            let cues: [SubtitleCue]
            let startMs: Int64
            let endMs: Int64
            let formattedLine: String
        }

        var blocks: [CompactedBlock] = []
        blocks.reserveCapacity(max(1, sortedCues.count / 3))

        var blockCues: [SubtitleCue] = [firstCue]
        var anchorSeq = firstCue.seq
        var blockStartMs = firstCue.startMs
        var blockEndMs = max(firstCue.startMs, firstCue.endMs)
        var lastEndMs = blockEndMs
        var blockText = cleanCueText(firstCue.text)

        func flushBlock() {
            let line = "[#\(anchorSeq) \(TimestampFormatter.formatDisplay(blockStartMs))] \(blockText)"
            blocks.append(CompactedBlock(cues: blockCues, startMs: blockStartMs, endMs: blockEndMs, formattedLine: line))
        }

        for cue in sortedCues.dropFirst() {
            let clean = cleanCueText(cue.text)
            let (gapDiff, gapOverflow) = cue.startMs.subtractingReportingOverflow(lastEndMs)
            let gapMs: Int64 = gapOverflow ? Int64.max : gapDiff
            let (elapsedDiff, elapsedOverflow) = cue.startMs.subtractingReportingOverflow(blockStartMs)
            let elapsedMs: Int64 = elapsedOverflow ? Int64.max : elapsedDiff

            let exceedsPause = gapMs >= pauseBreakMs
            let exceedsWindow = elapsedMs >= effectiveWindowMs
            let endsSentenceAfterMinWindow = elapsedMs >= sentenceBreakMinMs && endsWithSentencePunctuation(blockText)
            let exceedsChars = !blockText.isEmpty && !clean.isEmpty && (blockText.count + 1 + clean.count > effectiveMaxBlockChars)

            if exceedsPause || exceedsWindow || endsSentenceAfterMinWindow || exceedsChars {
                flushBlock()
                blockCues = [cue]
                anchorSeq = cue.seq
                blockStartMs = cue.startMs
                blockEndMs = max(cue.startMs, cue.endMs)
                lastEndMs = blockEndMs
                blockText = clean
            } else {
                blockCues.append(cue)
                if !clean.isEmpty {
                    if blockText.isEmpty {
                        blockText = clean
                    } else {
                        let separator = (isCJKScalar(blockText.unicodeScalars.last) || isCJKScalar(clean.unicodeScalars.first)) ? "" : " "
                        blockText += separator + clean
                    }
                }
                let cueEnd = max(cue.startMs, cue.endMs)
                blockEndMs = max(blockEndMs, cueEnd)
                lastEndMs = max(lastEndMs, cueEnd)
            }
        }
        flushBlock()

        let limit = max(200, maxCharactersPerChunk)
        let overlap = max(0, overlapBlockCount)
        var chunks: [TranscriptChunk] = []
        var cursor = 0
        var chunkIndex = 0

        while cursor < blocks.count {
            var selectedBlocks: [CompactedBlock] = []
            var lines: [String] = []
            var currentLen = 0
            var nextIdx = cursor

            while nextIdx < blocks.count {
                let block = blocks[nextIdx]
                let add = (lines.isEmpty ? 0 : 1) + block.formattedLine.count
                if !lines.isEmpty, currentLen + add > limit { break }
                selectedBlocks.append(block)
                lines.append(block.formattedLine)
                currentLen += add
                nextIdx += 1
            }

            if let first = selectedBlocks.first {
                let cuesInChunk = selectedBlocks.flatMap(\.cues)
                let endMs = selectedBlocks.reduce(first.startMs) { max($0, $1.endMs) }
                chunks.append(TranscriptChunk(
                    index: chunkIndex,
                    cues: cuesInChunk,
                    formattedText: lines.joined(separator: "\n"),
                    startMs: first.startMs,
                    endMs: endMs
                ))
                chunkIndex += 1
            }
            if nextIdx >= blocks.count { break }
            cursor += max(1, selectedBlocks.count - min(overlap, selectedBlocks.count - 1))
        }

        return chunks
    }

    private static func endsWithSentencePunctuation(_ text: String) -> Bool {
        guard let lastScalar = text.unicodeScalars.last else { return false }
        switch lastScalar.value {
        case 0x2E, 0x3F, 0x21, 0x3002, 0xFF1F, 0xFF01, 0x2026:
            return true
        default:
            return false
        }
    }

    private static func isCJKScalar(_ scalar: Unicode.Scalar?) -> Bool {
        guard let v = scalar?.value else { return false }
        return (0x4E00...0x9FFF).contains(v)
            || (0x3400...0x4DBF).contains(v)
            || (0x3000...0x30FF).contains(v)
            || (0xFF00...0xFFEF).contains(v)
            || (0xAC00...0xD7AF).contains(v)
    }
}

/// Extracts structured JSON from raw LLM completions (handling `<think>` tags, markdown fences, or prose wrappers).
public enum LLMJSONExtractor {
    private static let sharedDecoder = JSONDecoder()

    public static func extractJSONString(from raw: String) throws -> String {
        let cleaned = stripThinkingBlocks(raw)
        var lastCandidate: String?, found: String?
        scanJSONCandidates(in: cleaned) { slice in
            lastCandidate = slice
            if let data = slice.data(using: .utf8), (try? JSONSerialization.jsonObject(with: data)) != nil { found = slice; return true }
            return false
        }
        if let found { return found }
        if let lastCandidate { return lastCandidate }
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LLMError.decodingFailed("Empty LLM response") }
        throw LLMError.decodingFailed("No balanced JSON object or array found (response: \"\(responseSnippet(trimmed))\")")
    }

    public static func decode<T: Decodable>(_ type: T.Type, from raw: String) throws -> T {
        let cleaned = stripThinkingBlocks(raw), trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LLMError.decodingFailed("Empty LLM response") }
        if let first = trimmed.first, (first == "{" || first == "["),
           let data = trimmed.data(using: .utf8), let direct = try? sharedDecoder.decode(T.self, from: data) {
            return direct
        }
        var decodedValue: T?; var sawBalanced = false
        scanJSONCandidates(in: cleaned) { candidate in
            sawBalanced = true
            if let data = candidate.data(using: .utf8), let val = try? sharedDecoder.decode(T.self, from: data) { decodedValue = val; return true }
            return false
        }
        if let decodedValue { return decodedValue }
        throw LLMError.decodingFailed("\(sawBalanced ? "LLM JSON did not match the expected schema" : "No balanced JSON object or array found") (response: \"\(responseSnippet(trimmed))\")")
    }

    private static func responseSnippet(_ text: String, maxLength: Int = 400) -> String {
        text.count <= maxLength ? text : String(text.prefix(maxLength / 2)) + " … " + String(text.suffix(maxLength / 2))
    }

    private static func stripThinkingBlocks(_ input: String) -> String {
        guard input.contains("<think>") else { return input }
        var result = input
        while let open = result.range(of: "<think>") {
            if let close = result.range(of: "</think>", range: open.upperBound..<result.endIndex) { result.removeSubrange(open.lowerBound..<close.upperBound) }
            else { result.removeSubrange(open.lowerBound..<result.endIndex); break }
        }
        return result
    }

    private static func scanJSONCandidates(in text: String, stopWhen: (String) -> Bool) {
        let utf8 = text.utf8; var cursor = utf8.startIndex
        while cursor < utf8.endIndex {
            while cursor < utf8.endIndex && utf8[cursor] != 0x7B && utf8[cursor] != 0x5B { cursor = utf8.index(after: cursor) }
            guard cursor < utf8.endIndex else { break }
            if utf8[cursor] == 0x5B {
                var peek = utf8.index(after: cursor)
                while peek < utf8.endIndex && (utf8[peek] == 0x20 || utf8[peek] == 0x09 || utf8[peek] == 0x0A || utf8[peek] == 0x0D) { peek = utf8.index(after: peek) }
                if peek < utf8.endIndex {
                    let b = utf8[peek]
                    if !(b == 0x7B || b == 0x5B || b == 0x5D || b == 0x22 || b == 0x2D || (b >= 0x30 && b <= 0x39) || b == 0x74 || b == 0x66 || b == 0x6E) {
                        cursor = utf8.index(after: cursor); continue
                    }
                }
            }
            if let end = matchingJSONEnd(in: utf8, from: cursor), stopWhen(String(decoding: utf8[cursor...end], as: UTF8.self)) { return }
            cursor = utf8.index(after: cursor)
        }
    }

    private static func matchingJSONEnd(in utf8: String.UTF8View, from start: String.UTF8View.Index) -> String.UTF8View.Index? {
        var stack: [UInt8] = [utf8[start] == 0x7B ? 0x7D : 0x5D], inString = false, escaped = false, index = utf8.index(after: start)
        while index < utf8.endIndex {
            let b = utf8[index]
            if inString {
                if escaped { escaped = false } else if b == 0x5C { escaped = true } else if b == 0x22 { inString = false }
            } else {
                switch b {
                case 0x22: inString = true; case 0x7B: stack.append(0x7D); case 0x5B: stack.append(0x5D)
                case 0x7D, 0x5D: guard stack.last == b else { return nil }; stack.removeLast(); if stack.isEmpty { return index }
                default: break
                }
            }
            index = utf8.index(after: index)
        }
        return nil
    }
}
