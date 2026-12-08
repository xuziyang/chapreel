#if canImport(CoreFoundation)
import CoreFoundation
#endif
import Foundation

/// Errors thrown while importing external subtitle files (`.srt`, `.vtt`, `.ass`, `.ssa`).
public enum SubtitleImportError: Error, Equatable, Sendable, LocalizedError {
    case unreadableFile(String)
    case unsupportedEncoding
    case emptySubtitles
    case invalidFormat(String)

    public var errorDescription: String? {
        switch self {
        case .unreadableFile(let name): return "无法读取字幕文件：\(name)"
        case .unsupportedEncoding: return "无法识别字幕文件编码（支持 UTF-8 / UTF-16 / GB18030）"
        case .emptySubtitles: return "字幕文件中没有可用的字幕条目"
        case .invalidFormat(let detail): return "字幕格式无效：\(detail)"
        }
    }
}

/// Multi-format subtitle importer supporting `.srt`, `.vtt`, `.ass`, and `.ssa`.
public enum SubtitleFileParser {
    /// Decodes raw subtitle file bytes trying BOM-aware UTF-16/UTF-8, strict UTF-8, GB18030, and ISO-Latin-1.
    public static func decodeText(from data: Data) throws -> String {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            if let utf16 = String(data: data, encoding: .utf16) { return utf16 }
        }
        if let utf8 = String(data: data, encoding: .utf8) { return utf8 }
        if data.count >= 2 && data.count.isMultiple(of: 2) && data.contains(0x00) {
            if let utf16 = String(data: data, encoding: .utf16LittleEndian) ?? String(data: data, encoding: .utf16BigEndian) {
                return utf16
            }
        }
        #if canImport(CoreFoundation)
        let gb18030Encoding = CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        )
        if let gb18030 = String(data: data, encoding: String.Encoding(rawValue: gb18030Encoding)) {
            return gb18030
        }
        #endif
        if let utf16 = String(data: data, encoding: .utf16) { return utf16 }
        if let latin1 = String(data: data, encoding: .isoLatin1) { return latin1 }
        throw SubtitleImportError.unsupportedEncoding
    }

    /// Reads and parses a subtitle file from disk into timeline-ordered `SubtitleCue` items.
    public static func parseFile(at url: URL, trackId: UUID) throws -> [SubtitleCue] {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw SubtitleImportError.unreadableFile(url.lastPathComponent)
        }
        let content = try decodeText(from: data)
        return try parse(content, fileExtension: url.pathExtension, trackId: trackId)
    }

    /// Parses subtitle text for the given file extension (`srt`, `vtt`, `ass`, `ssa`).
    public static func parse(_ content: String, fileExtension: String, trackId: UUID) throws -> [SubtitleCue] {
        let cleaned = content.hasPrefix("\u{FEFF}") ? String(content.dropFirst()) : content
        let ext = fileExtension.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let cues: [SubtitleCue]
        switch ext {
        case "srt":
            cues = try parseSRT(cleaned, trackId: trackId)
        case "vtt":
            cues = try parseVTT(cleaned, trackId: trackId)
        case "ass", "ssa":
            cues = try parseASS(cleaned, trackId: trackId)
        default:
            let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("WEBVTT") {
                cues = try parseVTT(cleaned, trackId: trackId)
            } else if trimmed.contains("[Events]") || trimmed.contains("[Script Info]") || trimmed.hasPrefix("Dialogue:") || trimmed.contains("\nDialogue:") {
                cues = try parseASS(cleaned, trackId: trackId)
            } else {
                cues = try parseSRT(cleaned, trackId: trackId)
            }
        }

        guard !cues.isEmpty else { throw SubtitleImportError.emptySubtitles }
        return cues
    }

    private static func parseSRT(_ content: String, trackId: UUID) throws -> [SubtitleCue] {
        do {
            let parsed = try SRTCodec.parse(content, trackId: trackId)
            return normalizeImportedCues(parsed, trackId: trackId)
        } catch let error as SRTParseError {
            switch error {
            case .invalidTimingLine(let line): throw SubtitleImportError.invalidFormat(line)
            }
        } catch let error as TimestampParseError {
            switch error {
            case .invalidFormat(let raw): throw SubtitleImportError.invalidFormat(raw)
            }
        }
    }

    private static func parseVTT(_ content: String, trackId: UUID) throws -> [SubtitleCue] {
        let normalized = content.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let blocks = splitBlocks(normalized)
        var parsed: [SubtitleCue] = []
        parsed.reserveCapacity(blocks.count)

        for lines in blocks {
            guard let first = lines.first else { continue }
            let headerToken = first.trimmingCharacters(in: .whitespaces)
            if headerToken == "WEBVTT" || headerToken.hasPrefix("WEBVTT ") || headerToken.hasPrefix("WEBVTT\t")
                || headerToken == "NOTE" || headerToken.hasPrefix("NOTE ") || headerToken.hasPrefix("NOTE\t")
                || headerToken == "STYLE" || headerToken.hasPrefix("STYLE ") || headerToken.hasPrefix("STYLE\t")
                || headerToken == "REGION" || headerToken.hasPrefix("REGION ") || headerToken.hasPrefix("REGION\t") {
                continue
            }

            let timingIndex: Int
            if lines.count >= 2, !lines[0].contains("-->"), lines[1].contains("-->") {
                timingIndex = 1
            } else if lines[0].contains("-->") {
                timingIndex = 0
            } else {
                throw SubtitleImportError.invalidFormat(String(lines[0]))
            }

            let timingLine = lines[timingIndex]
            guard let arrow = timingLine.range(of: "-->"), !timingLine[arrow.upperBound...].contains("-->") else {
                throw SubtitleImportError.invalidFormat(String(timingLine))
            }

            let startMs: Int64
            let endMs: Int64
            do {
                startMs = try TimestampFormatter.parseSubtitle(timingLine[..<arrow.lowerBound])
                let endToken = timingLine[arrow.upperBound...].drop(while: \.isWhitespace).prefix(while: { !$0.isWhitespace })
                endMs = try TimestampFormatter.parseSubtitle(endToken)
            } catch {
                throw SubtitleImportError.invalidFormat(String(timingLine))
            }

            let rawText = lines[(timingIndex + 1)...].joined(separator: "\n")
            let text = stripVTTTags(rawText).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }

            parsed.append(SubtitleCue(
                trackId: trackId,
                seq: parsed.count + 1,
                startMs: max(0, startMs),
                endMs: max(max(0, startMs), endMs),
                text: text
            ))
        }

        return normalizeImportedCues(parsed, trackId: trackId)
    }

    private static func parseASS(_ content: String, trackId: UUID) throws -> [SubtitleCue] {
        let normalized = content.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var currentSection = ""
        var startIndex = 1
        var endIndex = 2
        var textIndex = 9
        var parsed: [SubtitleCue] = []

        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix(";") { continue }
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                currentSection = trimmed.lowercased()
                continue
            }

            let allowEvents = currentSection.isEmpty || currentSection == "[events]"
            guard allowEvents else { continue }

            if trimmed.lowercased().hasPrefix("format:") {
                let fields = trimmed.dropFirst(7).split(separator: ",", omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                if let s = fields.firstIndex(of: "start") { startIndex = s }
                if let e = fields.firstIndex(of: "end") { endIndex = e }
                if let t = fields.firstIndex(of: "text") { textIndex = t }
                continue
            }

            if trimmed.lowercased().hasPrefix("dialogue:") {
                let payload = trimmed.dropFirst(9).drop(while: \.isWhitespace)
                let requiredMinCount = max(startIndex, endIndex, textIndex) + 1
                let fields = payload.split(separator: ",", maxSplits: textIndex, omittingEmptySubsequences: false)
                guard fields.count >= requiredMinCount else {
                    throw SubtitleImportError.invalidFormat(trimmed)
                }

                let startMs: Int64
                let endMs: Int64
                do {
                    startMs = try TimestampFormatter.parseSubtitle(fields[startIndex])
                    endMs = try TimestampFormatter.parseSubtitle(fields[endIndex])
                } catch {
                    throw SubtitleImportError.invalidFormat(trimmed)
                }

                let cleanedText = cleanASSDialogueText(String(fields[textIndex]))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleanedText.isEmpty else { continue }

                parsed.append(SubtitleCue(
                    trackId: trackId,
                    seq: parsed.count + 1,
                    startMs: max(0, startMs),
                    endMs: max(max(0, startMs), endMs),
                    text: cleanedText
                ))
            }
        }

        return normalizeImportedCues(parsed, trackId: trackId)
    }

    private static func splitBlocks(_ normalizedContent: String) -> [[Substring]] {
        var blocks: [[Substring]] = []
        var current: [Substring] = []
        for line in normalizedContent.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.allSatisfy(\.isWhitespace) {
                if !current.isEmpty {
                    blocks.append(current)
                    current.removeAll(keepingCapacity: true)
                }
            } else {
                current.append(line)
            }
        }
        if !current.isEmpty { blocks.append(current) }
        return blocks
    }

    /// Strips `<tag>` / `</tag>` VTT formatting spans while preserving plain `<` expressions like `a < b`.
    private static func stripVTTTags(_ input: String) -> String {
        guard input.contains("<") else { return input }
        var output = String()
        output.reserveCapacity(input.count)
        var idx = input.startIndex
        while idx < input.endIndex {
            let ch = input[idx]
            if ch == "<" {
                let afterOpen = input.index(after: idx)
                if afterOpen < input.endIndex {
                    let next = input[afterOpen]
                    let isTagStart = next == "/" || next.isASCII && (next.isLetter || next.isNumber)
                    if isTagStart, let closeIdx = input[afterOpen...].firstIndex(where: { $0 == ">" || $0 == "\n" }), input[closeIdx] == ">" {
                        idx = input.index(after: closeIdx)
                        continue
                    }
                }
            }
            output.append(ch)
            idx = input.index(after: idx)
        }
        return output
    }

    private static func cleanASSDialogueText(_ raw: String) -> String {
        var stripped = String()
        stripped.reserveCapacity(raw.count)
        var idx = raw.startIndex
        while idx < raw.endIndex {
            let ch = raw[idx]
            if ch == "{", let closeIdx = raw[idx...].firstIndex(of: "}") {
                idx = raw.index(after: closeIdx)
                continue
            }
            stripped.append(ch)
            idx = raw.index(after: idx)
        }
        return stripped
            .replacingOccurrences(of: "\\N", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\h", with: " ")
    }

    private static func normalizeImportedCues(_ cues: [SubtitleCue], trackId: UUID) -> [SubtitleCue] {
        let nonEmpty = cues.compactMap { cue -> SubtitleCue? in
            let trimmed = cue.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return SubtitleCue(
                trackId: trackId,
                seq: cue.seq,
                startMs: max(0, cue.startMs),
                endMs: max(max(0, cue.startMs), cue.endMs),
                text: trimmed
            )
        }.sortedByTimeline()

        return nonEmpty.enumerated().map { idx, cue in
            SubtitleCue(trackId: trackId, seq: idx + 1, startMs: cue.startMs, endMs: cue.endMs, text: cue.text)
        }
    }
}
