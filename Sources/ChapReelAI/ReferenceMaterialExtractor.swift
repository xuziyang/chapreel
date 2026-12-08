import ChapReelCore
import Foundation
import PDFKit

/// Errors thrown while extracting text from attached reference materials.
public enum ReferenceMaterialError: Error, LocalizedError, Equatable, Sendable {
    case fileNotFound(String)
    case unsupportedFileType(String)
    case unreadablePDF
    case invalidURL(String)
    case httpError(statusCode: Int)
    case emptyContent

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let path):
            return "找不到参考资料文件：\(path)"
        case .unsupportedFileType(let ext):
            let label = ext.isEmpty ? "未知格式" : ".\(ext)"
            return "不支持的文件格式（\(label)），请选择 PDF、Markdown (.md) 或文本 (.txt) 文件。"
        case .unreadablePDF:
            return "无法读取或解析该 PDF 文件。"
        case .invalidURL(let raw):
            return "无效的网页地址：\(raw)"
        case .httpError(let code):
            return "获取网页内容失败（HTTP \(code)）。"
        case .emptyContent:
            return "未能从该资料中提取到有效文本内容。"
        }
    }
}

/// Extracts normalized plain text from PDFs, Markdown/text files, and web URLs.
public struct ReferenceMaterialExtractor: Sendable {
    public static let maxExtractedCharacters = 120_000
    private static let maxWebPayloadBytes = 2 * 1024 * 1024

    private let transport: any HTTPTransport

    public init(transport: any HTTPTransport = URLSessionHTTPTransport()) {
        self.transport = transport
    }

    public func extractFromFile(url: URL, videoId: UUID) throws -> ReferenceMaterial {
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        guard FileManager.default.fileExists(atPath: resolved.path) else {
            AppLog.ai.warning("Reference file not found: \(resolved.lastPathComponent)")
            throw ReferenceMaterialError.fileNotFound(resolved.path)
        }

        let ext = resolved.pathExtension.lowercased()
        let fallbackTitle = resolved.deletingPathExtension().lastPathComponent
        let kind: ReferenceMaterialKind
        let rawTitle: String?
        let rawText: String

        switch ext {
        case "pdf":
            kind = .pdf
            guard let document = PDFDocument(url: resolved) else {
                AppLog.ai.error("Failed to open PDF reference: \(resolved.lastPathComponent)")
                throw ReferenceMaterialError.unreadablePDF
            }
            var pages: [String] = []
            pages.reserveCapacity(document.pageCount)
            for idx in 0..<document.pageCount {
                if let pageText = document.page(at: idx)?.string {
                    let trimmedPage = pageText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmedPage.isEmpty { pages.append(trimmedPage) }
                }
            }
            rawTitle = (document.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            rawText = pages.joined(separator: "\n\n")

        case "md", "markdown", "mdx":
            kind = .markdown
            let decoded = try readTextFile(at: resolved)
            rawTitle = Self.extractMarkdownTitle(from: decoded)
            rawText = decoded

        case "txt", "text":
            kind = .text
            rawTitle = nil
            rawText = try readTextFile(at: resolved)

        default:
            AppLog.ai.warning("Unsupported reference file extension: .\(ext)")
            throw ReferenceMaterialError.unsupportedFileType(ext)
        }

        let normalized = Self.normalizeText(rawText)
        guard !normalized.isEmpty else {
            AppLog.ai.warning("Reference file contained no extractable text: \(resolved.lastPathComponent)")
            throw ReferenceMaterialError.emptyContent
        }

        let finalTitle = (rawTitle?.isEmpty == false) ? rawTitle! : (fallbackTitle.isEmpty ? resolved.lastPathComponent : fallbackTitle)
        AppLog.ai.info("Extracted reference file kind=\(kind.rawValue) file=\(resolved.lastPathComponent) chars=\(normalized.count)")
        return ReferenceMaterial(
            videoId: videoId,
            kind: kind,
            title: finalTitle,
            sourceLocation: resolved.path,
            extractedText: normalized
        )
    }

    public func extractFromURL(_ rawURL: String, videoId: UUID) async throws -> ReferenceMaterial {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            AppLog.ai.warning("Empty reference URL rejected")
            throw ReferenceMaterialError.invalidURL(rawURL)
        }

        let normalizedInput = (!trimmed.contains("://") && trimmed.contains(".")) ? "https://\(trimmed)" : trimmed
        guard let url = URL(string: normalizedInput),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            AppLog.ai.warning("Invalid reference URL rejected")
            throw ReferenceMaterialError.invalidURL(rawURL)
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("ChapReel/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("text/html, text/markdown, text/plain;q=0.9, */*;q=0.1", forHTTPHeaderField: "Accept")

        let response = try await transport.data(for: request)
        guard (200..<300).contains(response.statusCode) else {
            AppLog.ai.error("Reference URL fetch failed host=\(host) status=\(response.statusCode)")
            throw ReferenceMaterialError.httpError(statusCode: response.statusCode)
        }

        let cappedData = response.data.prefix(Self.maxWebPayloadBytes)
        let rawBody = String(data: cappedData, encoding: .utf8)
            ?? String(data: cappedData, encoding: .isoLatin1)
            ?? ""

        let extractedTitle: String?
        let rawText: String
        if Self.looksLikeHTML(rawBody) {
            extractedTitle = Self.extractHTMLTitle(from: rawBody)
            rawText = Self.stripHTML(rawBody)
        } else {
            extractedTitle = Self.extractMarkdownTitle(from: rawBody)
            rawText = rawBody
        }

        let normalized = Self.normalizeText(rawText)
        guard !normalized.isEmpty else {
            AppLog.ai.warning("Reference URL returned empty content host=\(host)")
            throw ReferenceMaterialError.emptyContent
        }

        let path = (url.path == "/" || url.path.isEmpty) ? "" : url.path
        let fallbackTitle = host + path
        let finalTitle = (extractedTitle?.isEmpty == false) ? extractedTitle! : fallbackTitle
        AppLog.ai.info("Extracted reference webpage host=\(host) status=\(response.statusCode) chars=\(normalized.count)")
        return ReferenceMaterial(
            videoId: videoId,
            kind: .webpage,
            title: finalTitle,
            sourceLocation: url.absoluteString,
            extractedText: normalized
        )
    }

    private func readTextFile(at url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .utf16)
            ?? String(data: data, encoding: .isoLatin1)
            ?? ""
    }

    internal static func normalizeText(_ raw: String) -> String {
        let unified = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var lines: [String] = []
        var blankRun = 0
        for line in unified.split(separator: "\n", omittingEmptySubsequences: false) {
            var s = String(line)
            while let last = s.last, last == " " || last == "\t" { s.removeLast() }
            if s.isEmpty {
                blankRun += 1
                if blankRun <= 1 && !lines.isEmpty { lines.append("") }
            } else {
                blankRun = 0
                lines.append(s)
            }
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        let joined = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if joined.count <= maxExtractedCharacters { return joined }
        return String(joined.prefix(maxExtractedCharacters))
    }

    private static func extractMarkdownTitle(from text: String) -> String? {
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") {
                let heading = trimmed.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)
                if !heading.isEmpty { return heading }
            }
        }
        return nil
    }

    private static func looksLikeHTML(_ text: String) -> Bool {
        let sample = String(text.prefix(4096)).lowercased()
        let markers = ["<!doctype", "<html", "<head", "<body", "<title", "<article", "<div", "<p>"]
        return markers.contains { sample.contains($0) }
    }

    private static func extractHTMLTitle(from html: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "<title[^>]*>([\\s\\S]*?)</title>", options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        guard let match = regex.firstMatch(in: html, options: [], range: range),
              let contentRange = Range(match.range(at: 1), in: html) else {
            return nil
        }
        let decoded = decodeHTMLEntities(String(html[contentRange]))
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return decoded.isEmpty ? nil : decoded
    }

    internal static func stripHTML(_ html: String) -> String {
        var working = html
        let stripPatterns = [
            "<!--[\\s\\S]*?-->",
            "<(script|style|noscript|svg|template)\\b[^>]*>[\\s\\S]*?</\\1>"
        ]
        for pattern in stripPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(working.startIndex..<working.endIndex, in: working)
                working = regex.stringByReplacingMatches(in: working, options: [], range: range, withTemplate: " ")
            }
        }
        if let blockRegex = try? NSRegularExpression(
            pattern: "</?(?:p|div|li|h[1-6]|tr|blockquote|section|article|header|footer|pre|br|hr)\\b[^>]*>",
            options: [.caseInsensitive]
        ) {
            let range = NSRange(working.startIndex..<working.endIndex, in: working)
            working = blockRegex.stringByReplacingMatches(in: working, options: [], range: range, withTemplate: "\n")
        }
        if let tagRegex = try? NSRegularExpression(pattern: "<[^>]+>", options: []) {
            let range = NSRange(working.startIndex..<working.endIndex, in: working)
            working = tagRegex.stringByReplacingMatches(in: working, options: [], range: range, withTemplate: " ")
        }
        return decodeHTMLEntities(working)
    }

    private static func decodeHTMLEntities(_ text: String) -> String {
        var result = text
        let named: [(String, String)] = [
            ("&nbsp;", " "), ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"),
            ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"),
            ("&mdash;", "—"), ("&ndash;", "–"), ("&hellip;", "…")
        ]
        for (entity, replacement) in named {
            result = result.replacingOccurrences(of: entity, with: replacement)
        }
        guard let numericRegex = try? NSRegularExpression(pattern: "&#(x[0-9a-fA-F]+|[0-9]+);", options: []) else {
            return result
        }
        let ns = result as NSString
        let matches = numericRegex.matches(in: result, options: [], range: NSRange(location: 0, length: ns.length))
        if matches.isEmpty { return result }
        let mutable = NSMutableString(string: result)
        for match in matches.reversed() {
            let codeStr = ns.substring(with: match.range(at: 1))
            let scalarValue: UInt32? = codeStr.hasPrefix("x") || codeStr.hasPrefix("X")
                ? UInt32(codeStr.dropFirst(), radix: 16)
                : UInt32(codeStr, radix: 10)
            if let scalarValue, let scalar = UnicodeScalar(scalarValue) {
                mutable.replaceCharacters(in: match.range, with: String(scalar))
            }
        }
        return mutable as String
    }
}

/// Builds budget-bounded, query-relevant reference excerpts for LLM prompts.
public enum ReferenceContextBuilder {
    public static func defaultMaxCharacters(isLocalEndpoint: Bool) -> Int {
        isLocalEndpoint ? 4_000 : 12_000
    }

    public static func buildContext(from references: [ReferenceMaterial], query: String? = nil, maxCharacters: Int) -> String {
        guard !references.isEmpty, maxCharacters > 0 else { return "" }

        let cleanedRefs: [(index: Int, material: ReferenceMaterial, paragraphs: [String])] = references.enumerated().compactMap { idx, ref in
            let paras = splitParagraphs(ref.extractedText)
            return paras.isEmpty ? nil : (idx, ref, paras)
        }
        guard !cleanedRefs.isEmpty else { return "" }

        let trimmedQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedQuery.isEmpty {
            let tokens = VideoAnalysisPipeline.questionTokens(trimmedQuery)
            if !tokens.isEmpty {
                let querySelected = selectByQuery(refs: cleanedRefs, tokens: tokens, maxCharacters: maxCharacters)
                if !querySelected.isEmpty { return querySelected }
            }
        }

        return buildProportionalExcerpts(refs: cleanedRefs, maxCharacters: maxCharacters)
    }

    private static func selectByQuery(
        refs: [(index: Int, material: ReferenceMaterial, paragraphs: [String])],
        tokens: [String],
        maxCharacters: Int
    ) -> String {
        struct ScoredParagraph {
            let refPosition: Int
            let paragraphIndex: Int
            let score: Int
            let text: String
        }

        var scored: [ScoredParagraph] = []
        for (refPos, entry) in refs.enumerated() {
            for (pIdx, para) in entry.paragraphs.enumerated() {
                var hits = 0
                for token in tokens where para.localizedCaseInsensitiveContains(token) { hits += 1 }
                guard hits > 0 else { continue }
                let score = hits * 10 + (pIdx == 0 ? 2 : 0)
                scored.append(ScoredParagraph(refPosition: refPos, paragraphIndex: pIdx, score: score, text: para))
            }
        }
        guard !scored.isEmpty else { return "" }

        scored.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.refPosition != $1.refPosition { return $0.refPosition < $1.refPosition }
            return $0.paragraphIndex < $1.paragraphIndex
        }

        var chosenByRef: [Int: [(Int, String)]] = [:]
        var usedChars = 0

        for item in scored {
            let headerCost = chosenByRef[item.refPosition] == nil ? headerLine(for: refs[item.refPosition].material, number: item.refPosition + 1).count + 3 : 2
            let needed = headerCost + item.text.count
            if usedChars + needed <= maxCharacters {
                chosenByRef[item.refPosition, default: []].append((item.paragraphIndex, item.text))
                usedChars += needed
            } else if chosenByRef.isEmpty {
                let avail = max(80, maxCharacters - headerCost - 1)
                chosenByRef[item.refPosition] = [(item.paragraphIndex, String(item.text.prefix(avail)) + "…")]
                break
            }
        }

        var sections: [String] = []
        for refPos in chosenByRef.keys.sorted() {
            let header = headerLine(for: refs[refPos].material, number: refPos + 1)
            let body = (chosenByRef[refPos] ?? []).sorted { $0.0 < $1.0 }.map(\.1).joined(separator: "\n\n")
            sections.append("\(header)\n\(body)")
        }
        return sections.joined(separator: "\n\n")
    }

    private static func buildProportionalExcerpts(
        refs: [(index: Int, material: ReferenceMaterial, paragraphs: [String])],
        maxCharacters: Int
    ) -> String {
        let count = refs.count
        var budgets = [Int](repeating: 0, count: count)
        let headers = refs.enumerated().map { idx, item in headerLine(for: item.material, number: idx + 1) }

        // Allocate evenly while redistributing surplus from shorter documents to longer ones.
        let totalRaw = refs.enumerated().map { idx, item in
            headers[idx].count + 2 + item.material.extractedText.count
        }
        var remainingIndices = Array(0..<count)
        var remainingBudget = maxCharacters

        while !remainingIndices.isEmpty && remainingBudget > 0 {
            let share = max(1, remainingBudget / remainingIndices.count)
            var nextRemaining: [Int] = []
            var consumedInPass = 0
            for idx in remainingIndices {
                if totalRaw[idx] <= share {
                    budgets[idx] = totalRaw[idx]
                    consumedInPass += totalRaw[idx]
                } else {
                    nextRemaining.append(idx)
                }
            }
            if nextRemaining.count == remainingIndices.count {
                let even = remainingBudget / remainingIndices.count
                var remainder = remainingBudget % remainingIndices.count
                for idx in remainingIndices {
                    budgets[idx] = even + (remainder > 0 ? 1 : 0)
                    if remainder > 0 { remainder -= 1 }
                }
                break
            }
            remainingBudget -= consumedInPass
            remainingIndices = nextRemaining
        }

        var sections: [String] = []
        for (idx, item) in refs.enumerated() {
            let header = headers[idx]
            let bodyBudget = budgets[idx] - header.count - 2
            guard bodyBudget > 20 else { continue }
            let excerpt = takeOpeningExcerpt(paragraphs: item.paragraphs, budget: bodyBudget)
            if !excerpt.isEmpty {
                sections.append("\(header)\n\(excerpt)")
            }
        }
        return sections.joined(separator: "\n\n")
    }

    private static func takeOpeningExcerpt(paragraphs: [String], budget: Int) -> String {
        var kept: [String] = []
        var used = 0
        for para in paragraphs {
            let sep = kept.isEmpty ? 0 : 2
            if used + sep + para.count <= budget {
                kept.append(para)
                used += sep + para.count
            } else {
                let remaining = budget - used - sep
                if kept.isEmpty && remaining > 24 {
                    kept.append(String(para.prefix(remaining - 1)) + "…")
                } else if remaining > 80 {
                    kept.append(String(para.prefix(remaining - 1)) + "…")
                }
                break
            }
        }
        return kept.joined(separator: "\n\n")
    }

    private static func splitParagraphs(_ text: String) -> [String] {
        var result: [String] = []
        let rawParas = text.components(separatedBy: "\n\n")
        for raw in rawParas {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if trimmed.count <= 800 {
                result.append(trimmed)
            } else {
                var current = ""
                for line in trimmed.split(separator: "\n", omittingEmptySubsequences: true) {
                    let s = String(line).trimmingCharacters(in: .whitespaces)
                    guard !s.isEmpty else { continue }
                    if s.count > 800 {
                        if !current.isEmpty { result.append(current); current = "" }
                        var idx = s.startIndex
                        while idx < s.endIndex {
                            let end = s.index(idx, offsetBy: 800, limitedBy: s.endIndex) ?? s.endIndex
                            result.append(String(s[idx..<end]))
                            idx = end
                        }
                    } else if current.isEmpty {
                        current = s
                    } else if current.count + 1 + s.count <= 800 {
                        current += "\n" + s
                    } else {
                        result.append(current)
                        current = s
                    }
                }
                if !current.isEmpty { result.append(current) }
            }
        }
        return result
    }

    private static func headerLine(for material: ReferenceMaterial, number: Int) -> String {
        let kindLabel = switch material.kind {
        case .pdf: "PDF"
        case .markdown: "MD"
        case .text: "文本"
        case .webpage: "网页"
        }
        return "[参考资料 \(number) · \(kindLabel)] 《\(material.title)》"
    }
}
