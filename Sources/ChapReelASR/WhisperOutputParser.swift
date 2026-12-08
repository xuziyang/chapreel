import ChapReelCore
import Foundation

/// Pure parsers for WhisperKit JSON reports, SRT output, and CLI progress lines.
public enum WhisperOutputParser {
    private struct WhisperKitReportPayload: Decodable {
        struct Segment: Decodable { let start: Double?; let end: Double?; let text: String? }
        let segments: [Segment]?
    }

    private static func safeMillis(_ seconds: Double) -> Int64? {
        guard seconds.isFinite else { return nil }
        let scaled = (seconds * 1000.0).rounded()
        guard scaled.isFinite, scaled < Double(Int64.max - 100) else { return nil }
        return Int64(max(0.0, scaled))
    }

    /// Parses a WhisperKit JSON report file into normalized `SubtitleCueDraft` entries.
    public static func parseWhisperKitJSON(_ data: Data) throws -> [SubtitleCueDraft] {
        let payload: WhisperKitReportPayload
        do {
            payload = try JSONDecoder().decode(WhisperKitReportPayload.self, from: data)
        } catch {
            throw ASRError.invalidOutput("无法解析 WhisperKit JSON 输出：\(error.localizedDescription)")
        }

        guard let segments = payload.segments else {
            throw ASRError.invalidOutput("WhisperKit JSON 缺少 segments 字段")
        }

        var drafts: [SubtitleCueDraft] = []
        drafts.reserveCapacity(segments.count)

        for segment in segments {
            guard let start = segment.start, let end = segment.end, let rawText = segment.text,
                  let startMs = safeMillis(start), let endRawMs = safeMillis(end)
            else { continue }
            let cleaned = stripSpecialTokens(rawText).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            drafts.append(SubtitleCueDraft(startMs: startMs, endMs: max(startMs + 100, endRawMs), text: cleaned))
        }
        return drafts
    }

    /// Parses SRT text into `SubtitleCueDraft` entries.
    public static func parseSRTOutput(_ text: String) throws -> [SubtitleCueDraft] {
        let parsed: [SubtitleCue]
        do {
            parsed = try SRTCodec.parse(text, trackId: UUID())
        } catch {
            throw ASRError.invalidOutput("无法解析 SRT 字幕输出：\(error)")
        }
        return parsed.compactMap { cue in
            let cleaned = stripSpecialTokens(cue.text).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return nil }
            return SubtitleCueDraft(startMs: cue.startMs, endMs: max(cue.startMs, cue.endMs), text: cleaned)
        }
    }

    /// Extracts a normalized `0.0...1.0` progress value from a CLI log line containing a percentage.
    public static func parseProgressFraction(from line: String) -> Double? {
        guard let percentIndex = line.firstIndex(of: "%") else { return nil }
        let prefix = line[..<percentIndex]
        var cursor = prefix.endIndex
        while cursor > prefix.startIndex {
            let prev = prefix.index(before: cursor)
            if prefix[prev] == " " { cursor = prev } else { break }
        }
        let numEnd = cursor
        var seenDecimal = false
        while cursor > prefix.startIndex {
            let prev = prefix.index(before: cursor)
            let b = prefix[prev].asciiValue ?? 0
            if b >= 48 && b <= 57 {
                cursor = prev
            } else if b == 46 && !seenDecimal {
                seenDecimal = true
                cursor = prev
            } else {
                break
            }
        }
        guard cursor < numEnd else { return nil }
        if cursor > prefix.startIndex {
            let before = prefix[prefix.index(before: cursor)]
            if before == "-" || before.isLetter || before.isNumber { return nil }
        }
        guard let percent = Double(prefix[cursor..<numEnd]), percent.isFinite, percent >= 0, percent <= 100 else { return nil }
        return percent / 100.0
    }

    /// Removes Whisper special tokens like `<|startoftranscript|>`, `<|0.00|>`, `<|endoftext|>`.
    public static func stripSpecialTokens(_ text: String) -> String {
        guard text.contains("<|") else { return text }
        var result = ""
        result.reserveCapacity(text.count)
        var index = text.startIndex
        while index < text.endIndex {
            if let openRange = text.range(of: "<|", range: index..<text.endIndex) {
                result.append(contentsOf: text[index..<openRange.lowerBound])
                if let closeRange = text.range(of: "|>", range: openRange.upperBound..<text.endIndex) {
                    index = closeRange.upperBound
                } else {
                    result.append(contentsOf: text[openRange.lowerBound..<text.endIndex])
                    break
                }
            } else {
                result.append(contentsOf: text[index..<text.endIndex])
                break
            }
        }
        return result
    }
}
