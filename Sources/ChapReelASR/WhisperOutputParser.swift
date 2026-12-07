import ChapReelCore
import Foundation

/// Pure parsers for WhisperKit JSON reports, SRT output, and CLI progress lines.
public enum WhisperOutputParser {
    private struct WhisperKitReportPayload: Decodable {
        struct Segment: Decodable {
            let start: Double?
            let end: Double?
            let text: String?
        }

        let segments: [Segment]?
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
            guard let start = segment.start, let end = segment.end, let rawText = segment.text else {
                continue
            }
            let cleaned = stripSpecialTokens(rawText).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            let startMs = Int64(max(0.0, (start * 1000.0).rounded()))
            let endMs = max(startMs + 100, Int64(max(0.0, (end * 1000.0).rounded())))
            drafts.append(SubtitleCueDraft(startMs: startMs, endMs: endMs, text: cleaned))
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
            return SubtitleCueDraft(
                startMs: cue.startMs,
                endMs: max(cue.startMs, cue.endMs),
                text: cleaned
            )
        }
    }

    /// Extracts a normalized `0.0...1.0` progress value from a CLI log line containing a percentage.
    public static func parseProgressFraction(from line: String) -> Double? {
        guard let percentIndex = line.firstIndex(of: "%") else {
            return nil
        }

        let prefix = line[..<percentIndex]
        var digits = ""
        var seenDecimal = false
        for ch in prefix.reversed() {
            if ch.isNumber {
                digits.append(ch)
            } else if ch == "." && !seenDecimal {
                seenDecimal = true
                digits.append(ch)
            } else if ch == " " && digits.isEmpty {
                continue
            } else {
                break
            }
        }

        let numberString = String(digits.reversed())
        guard let percent = Double(numberString) else { return nil }
        return min(1.0, max(0.0, percent / 100.0))
    }

    /// Removes Whisper special tokens like `<|startoftranscript|>`, `<|0.00|>`, `<|endoftext|>`.
    public static func stripSpecialTokens(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var index = text.startIndex
        while index < text.endIndex {
            if text[index...].hasPrefix("<|"),
               let closeRange = text[index...].range(of: "|>") {
                index = closeRange.upperBound
            } else {
                result.append(text[index])
                index = text.index(after: index)
            }
        }
        return result
    }
}
