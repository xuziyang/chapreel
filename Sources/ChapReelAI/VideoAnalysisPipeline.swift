import ChapReelCore
import Foundation

/// Orchestrates transcript chunking, Map-Reduce prompting, timestamp grounding, and DB persistence.
public actor VideoAnalysisPipeline {
    private let provider: any LLMProvider
    private let analysisRepository: any AnalysisRepository
    private let modelName: String
    private let maxCharactersPerChunk: Int
    private let chapterMaxCharactersPerChunk: Int
    private let referenceMaxCharacters: Int
    private let maxConcurrentRequests: Int
    private let defaultMaxTokens: Int?

    public init(
        provider: any LLMProvider,
        analysisRepository: any AnalysisRepository,
        modelName: String,
        maxCharactersPerChunk: Int = 12_000,
        chapterMaxCharactersPerChunk: Int? = nil,
        referenceMaxCharacters: Int = 6_000,
        maxConcurrentRequests: Int = 1,
        defaultMaxTokens: Int? = nil
    ) {
        self.provider = provider
        self.analysisRepository = analysisRepository
        self.modelName = modelName
        self.maxCharactersPerChunk = maxCharactersPerChunk
        self.chapterMaxCharactersPerChunk = chapterMaxCharactersPerChunk ?? maxCharactersPerChunk
        self.referenceMaxCharacters = max(0, referenceMaxCharacters)
        self.maxConcurrentRequests = max(1, maxConcurrentRequests)
        self.defaultMaxTokens = defaultMaxTokens.flatMap { $0 > 0 ? $0 : nil }
    }

    public static func defaultChapterChunkCharacters(isLocalEndpoint: Bool) -> Int {
        isLocalEndpoint ? 20_000 : 48_000
    }

    /// Chapter chunk size derived from the model's context window when known; otherwise endpoint-class defaults.
    /// Scales so long transcripts fit a single chaptering call, while ultra-long videos still fall back to map/reduce.
    public static func chapterChunkCharacters(isLocalEndpoint: Bool, contextWindowTokens: Int?) -> Int {
        if let tokens = contextWindowTokens, tokens > 0 {
            // Reserve ~25% of the window for the system prompt, reference materials, and JSON output.
            // Assume at worst ~1 token per transcript character (CJK-heavy) so the prompt always fits.
            let derived = Int((Double(tokens) * 3.0) / 4.0)
            return min(max(4_000, derived), 4_000_000)
        }
        return defaultChapterChunkCharacters(isLocalEndpoint: isLocalEndpoint)
    }

    public static func defaultMaxConcurrentRequests(isLocalEndpoint: Bool) -> Int {
        isLocalEndpoint ? 1 : 4
    }

    /// Generates and persists a `VideoSummary` with timestamp-grounded key takeaways.
    public func generateSummary(video: VideoItem, cues: [SubtitleCue], language: String, references: [ReferenceMaterial] = [], onProgress: @escaping @Sendable (Double, String) -> Void = { _, _ in }) async throws -> VideoSummary {
        guard !cues.isEmpty else { throw LLMError.emptyTranscript }
        let start = ContinuousClock.now
        let sortedCues = cues.sortedByTimeline(), cueBySeq = Self.buildCueMap(sortedCues)
        let durationMs = resolveDurationMs(video: video, cues: sortedCues), lang = Self.languageInstruction(for: language)
        let chunks = TranscriptChunker.chunk(cues: sortedCues, maxCharactersPerChunk: maxCharactersPerChunk, overlapCueCount: 2)
        let refContext = ReferenceContextBuilder.buildContext(from: references, query: nil, maxCharacters: referenceMaxCharacters)
        AppLog.ai.info("Starting summary generation video=\(video.id.uuidString) cues=\(sortedCues.count) chunks=\(chunks.count) refs=\(references.count) model=\(modelName)")
        onProgress(0.08, "Preparing transcript for summary...")

        let payload: SummaryJSON
        if chunks.count == 1 {
            try Task.checkCancellation(); onProgress(0.35, "Generating video summary...")
            let refBlock = refContext.isEmpty ? "" : "\nAttached reference materials (use for accurate terminology, names, and context; ground every `cue_seq` strictly in the transcript):\n\(refContext)\n"
            payload = try await completeJSON(SummaryJSON.self, system: Self.summarySystemPrompt(lang),
                user: Self.promptHeader(title: video.title, durationMs: durationMs) + refBlock + "\nTranscript (each line is `[#seq MM:SS] text`):\n" + chunks[0].formattedText)
        } else {
            var notes: [ChunkSummaryJSON] = []
            for (idx, chunk) in chunks.enumerated() {
                try Task.checkCancellation()
                onProgress(0.12 + (Double(idx) / Double(chunks.count)) * 0.58, "Summarizing part \(idx + 1)/\(chunks.count)...")
                let chunkRefs = ReferenceContextBuilder.buildContext(from: references, query: chunk.formattedText, maxCharacters: min(referenceMaxCharacters, 3_000))
                let refBlock = chunkRefs.isEmpty ? "" : "\nReference materials (use for accurate terms/names):\n\(chunkRefs)\n"
                notes.append(try await completeJSON(ChunkSummaryJSON.self, system: Self.chunkSummarySystemPrompt(lang),
                    user: "Video title: \(video.title)\nSegment \(idx + 1) of \(chunks.count)\n\(refBlock)\nTranscript:\n\(chunk.formattedText)"))
            }
            try Task.checkCancellation(); onProgress(0.76, "Synthesizing final summary...")
            payload = try await completeJSON(SummaryJSON.self, system: Self.summarySystemPrompt(lang),
                user: Self.reduceSummaryUserPrompt(title: video.title, durationMs: durationMs, notes: notes, referenceContext: refContext))
        }

        let points = payload.keyPoints.compactMap { item -> SummaryKeyPoint? in
            let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return nil }
            let rawMs = Self.resolveStartMs(cueSeq: item.cueSeq, fallbackStartMs: item.startMs, cueBySeq: cueBySeq) ?? 0
            return SummaryKeyPoint(title: title, detail: item.detail.trimmingCharacters(in: .whitespacesAndNewlines), startMs: Self.clampMs(rawMs, durationMs: durationMs))
        }.sorted { $0.startMs < $1.startMs }

        let overview = payload.overviewMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = VideoSummary(videoId: video.id, trackId: sortedCues.first?.trackId, language: language, providerId: provider.id,
            modelName: modelName, overviewMarkdown: overview.isEmpty ? "No overview generated." : overview, keyPoints: points, promptVersion: "v1")
        onProgress(0.92, "Saving summary...")
        try await analysisRepository.saveSummary(summary)
        onProgress(1.0, "Summary ready")
        AppLog.ai.info("Summary generation completed video=\(video.id.uuidString) points=\(points.count) elapsedMs=\(AppLog.elapsedMs(since: start))")
        return summary
    }

    /// Generates and replaces `.ai` chapters while preserving existing `.manual` chapters.
    /// `customInstructions` are appended to every chaptering prompt (single, map, and reduce passes).
    public func generateChapters(video: VideoItem, cues: [SubtitleCue], language: String, references: [ReferenceMaterial] = [], customInstructions: String = "", onProgress: @escaping @Sendable (Double, String) -> Void = { _, _ in }) async throws -> [Chapter] {
        guard !cues.isEmpty else { throw LLMError.emptyTranscript }
        let start = ContinuousClock.now
        let sortedCues = cues.sortedByTimeline(), cueBySeq = Self.buildCueMap(sortedCues)
        let durationMs = resolveDurationMs(video: video, cues: sortedCues), lang = Self.languageInstruction(for: language)
        let instructionBlock = Self.customInstructionBlock(customInstructions)
        let chunks = TranscriptChunker.chunkPreSortedForChaptering(
            sortedCues: sortedCues,
            maxCharactersPerChunk: chapterMaxCharactersPerChunk,
            overlapBlockCount: 1
        )
        let refContext = ReferenceContextBuilder.buildContext(from: references, query: nil, maxCharacters: referenceMaxCharacters)
        let refBudget = min(referenceMaxCharacters, 3_000)
        AppLog.ai.info("Starting chapter generation video=\(video.id.uuidString) cues=\(sortedCues.count) chunks=\(chunks.count) concurrency=\(maxConcurrentRequests) model=\(modelName)")
        onProgress(0.08, "Preparing transcript for chaptering...")

        let rawChapters: [ChapterCandidateJSON]
        if chunks.count == 1 {
            try Task.checkCancellation(); onProgress(0.35, "Generating chapters...")
            let refBlock = refContext.isEmpty ? "" : "\nAttached reference materials (use for topic names and terminology; every `cue_seq` MUST still be an exact `#seq` from the video transcript):\n\(refContext)\n"
            rawChapters = try await completeJSON(ChaptersEnvelopeJSON.self, system: Self.chaptersSystemPrompt(lang, consolidate: false),
                user: Self.promptHeader(title: video.title, durationMs: durationMs) + refBlock + instructionBlock + "\nCreate sequential chapters covering the video from start to finish; use as many chapters as the content genuinely warrants.\nTranscript:\n\(chunks[0].formattedText)").chapters
        } else {
            let totalChunks = chunks.count
            let initialLabel = maxConcurrentRequests > 1 ? "Detecting chapters across \(totalChunks) parts..." : "Detecting chapters in part 1/\(totalChunks)..."
            onProgress(0.14, initialLabel)

            let mapSystem = Self.chaptersMapSystemPrompt(lang)
            let videoTitle = video.title
            let perChunkCandidates: [[ChapterCandidateJSON]] = try await Self.mapConcurrently(
                chunks,
                maxConcurrency: maxConcurrentRequests,
                onItemCompleted: { done, total in
                    let p = 0.14 + (Double(done) / Double(max(total, 1))) * 0.56
                    onProgress(p, "Detected chapters (\(done)/\(total))...")
                }
            ) { idx, chunk in
                let continuationNote = idx > 0
                    ? " Do NOT force a chapter at the very start if it continues the previous topic."
                    : ""
                let chunkRefs = ReferenceContextBuilder.buildContext(from: references, query: chunk.formattedText, maxCharacters: refBudget)
                let refBlock = chunkRefs.isEmpty ? "" : "\nReference materials (for terminology/topic alignment):\n\(chunkRefs)\n"
                let envelope = try await self.completeJSON(
                    ChaptersEnvelopeJSON.self,
                    system: mapSystem,
                    user: "Video title: \(videoTitle)\nSegment \(idx + 1) of \(totalChunks)\n\(refBlock)\(instructionBlock)\nIdentify the major topic transitions in this segment.\(continuationNote)\n\(chunk.formattedText)"
                )
                return envelope.chapters
            }

            let candidates = perChunkCandidates.flatMap { $0 }
            if Self.shouldSkipChapterReduce(chunks: chunks, perChunkCandidates: perChunkCandidates, cueBySeq: cueBySeq, effectiveDurationMs: durationMs) {
                AppLog.ai.debug("Skipped chapter reduce pass (candidates=\(candidates.count))")
                rawChapters = candidates
            } else {
                AppLog.ai.debug("Running chapter reduce pass (candidates=\(candidates.count))")
                try Task.checkCancellation(); onProgress(0.75, "Consolidating chapter timeline...")
                rawChapters = try await completeJSON(ChaptersEnvelopeJSON.self, system: Self.chaptersSystemPrompt(lang, consolidate: true),
                    user: Self.reduceChaptersUserPrompt(title: video.title, durationMs: durationMs, candidates: candidates, cueBySeq: cueBySeq, referenceContext: refContext, customInstructions: customInstructions)).chapters
            }
        }

        let normalized = Self.normalizeChapters(rawChapters, videoId: video.id, cueBySeq: cueBySeq, effectiveDurationMs: durationMs)
        guard !normalized.isEmpty else { throw LLMError.invalidResponse }
        onProgress(0.92, "Saving chapters...")
        try await analysisRepository.replaceChapters(videoId: video.id, source: .ai, chapters: normalized)
        let persisted = try await analysisRepository.fetchChapters(videoId: video.id)
        onProgress(1.0, "Chapters ready")
        AppLog.ai.info("Chapter generation completed video=\(video.id.uuidString) totalChapters=\(persisted.count) elapsedMs=\(AppLog.elapsedMs(since: start))")
        return persisted
    }

    /// Writes a detailed summary into each targeted chapter (`chapterId == nil` covers all).
    public func generateChapterSummaries(video: VideoItem, chapters: [Chapter], cues: [SubtitleCue], language: String, chapterId: UUID? = nil, references: [ReferenceMaterial] = [], onProgress: @escaping @Sendable (Double, String) -> Void = { _, _ in }) async throws -> [Chapter] {
        guard !cues.isEmpty else { throw LLMError.emptyTranscript }
        let start = ContinuousClock.now
        let ordered = chapters.sortedByTimeline(), targets = chapterId.map { id in ordered.filter { $0.id == id } } ?? ordered
        guard !targets.isEmpty else { throw LLMError.noChapters }
        let sortedCues = cues.sortedByTimeline(), lang = Self.languageInstruction(for: language)
        AppLog.ai.info("Starting chapter summaries video=\(video.id.uuidString) targets=\(targets.count) model=\(modelName)")

        onProgress(0.08, targets.count == 1 ? "Summarizing chapter 1/1..." : "Summarizing \(targets.count) chapters...")
        let videoTitle = video.title
        let repo = analysisRepository
        let wroteFlags = try await Self.mapConcurrently(
            targets,
            maxConcurrency: maxConcurrentRequests,
            onItemCompleted: { done, total in
                let p = 0.08 + (Double(done) / Double(max(total, 1))) * 0.84
                onProgress(p, "Summarizing chapters (\(done)/\(total))...")
            }
        ) { _, chapter in
            let window = Self.cuesOverlapping(chapter, in: sortedCues)
            guard !window.isEmpty else { return false }
            let cleaned = try await self.summarizeChapterWindow(videoTitle: videoTitle, chapter: chapter, cues: window, languageInstruction: lang, references: references)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return false }
            var updated = chapter; updated.summary = cleaned
            try await repo.upsertChapter(updated)
            return true
        }

        guard wroteFlags.contains(true) else { throw LLMError.emptyTranscript }
        onProgress(0.96, "Saving chapter summaries...")
        let persisted = try await analysisRepository.fetchChapters(videoId: video.id)
        onProgress(1.0, "Chapter summaries ready")
        AppLog.ai.info("Chapter summaries completed video=\(video.id.uuidString) updated=\(wroteFlags.filter { $0 }.count)/\(targets.count) elapsedMs=\(AppLog.elapsedMs(since: start))")
        return persisted
    }

    /// Answers one question from the transcript, chapter outline, and optional reference materials with cue-grounded citations.
    public func answerQuestion(video: VideoItem, question: String, cues: [SubtitleCue], chapters: [Chapter], language: String, focusMs: Int64? = nil, priorExchanges: [VideoQAExchange] = [], references: [ReferenceMaterial] = []) async throws -> VideoQAExchange {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LLMError.emptyQuestion }
        guard !cues.isEmpty else { throw LLMError.emptyTranscript }
        let start = ContinuousClock.now
        let sortedCues = cues.sortedByTimeline(), cueBySeq = Self.buildCueMap(sortedCues)
        let durationMs = resolveDurationMs(video: video, cues: sortedCues), sortedChapters = chapters.sortedByTimeline()
        let selected = Self.selectCuesForQuestion(question: trimmed, cues: sortedCues, chapters: sortedChapters, focusMs: focusMs, maxCharacters: maxCharactersPerChunk)
        let refContext = ReferenceContextBuilder.buildContext(from: references, query: trimmed, maxCharacters: referenceMaxCharacters)
        AppLog.ai.info("Starting Q&A request video=\(video.id.uuidString) totalCues=\(sortedCues.count) selectedCues=\(selected.count) refs=\(references.count) model=\(modelName)")
        let payload = try await completeJSON(QAJSON.self, system: Self.qaSystemPrompt(Self.languageInstruction(for: language), hasReferences: !refContext.isEmpty),
            user: Self.qaUserPrompt(title: video.title, durationMs: durationMs, question: trimmed, chapters: sortedChapters, priorExchanges: priorExchanges,
                referenceContext: refContext, transcript: selected.map(TranscriptChunker.formatLine).joined(separator: "\n")))

        let citations = payload.citations.compactMap { item -> VideoQACitation? in
            if let seq = item.cueSeq, cueBySeq[seq] == nil { return nil }
            guard let rawMs = Self.resolveStartMs(cueSeq: item.cueSeq, fallbackStartMs: item.startMs, cueBySeq: cueBySeq) else { return nil }
            return VideoQACitation(cueSeq: item.cueSeq, startMs: Self.clampMs(rawMs, durationMs: durationMs), quote: item.quote?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
        }
        let answer = payload.answerMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
        AppLog.ai.info("Q&A completed video=\(video.id.uuidString) citations=\(citations.count) elapsedMs=\(AppLog.elapsedMs(since: start))")
        return VideoQAExchange(question: trimmed, answerMarkdown: answer.isEmpty ? "No answer generated." : answer, citations: citations)
    }

    /// Corrects ASR transcription errors in subtitle cues using LLM and optional attached reference materials, preserving timestamps.
    public func calibrateSubtitles(
        video: VideoItem,
        cues: [SubtitleCue],
        language: String,
        references: [ReferenceMaterial] = [],
        subtitleRepository: (any SubtitleRepository)? = nil,
        onProgress: @escaping @Sendable (Double, String) -> Void = { _, _ in }
    ) async throws -> SubtitleCalibrationResult {
        guard !cues.isEmpty else { throw LLMError.emptyTranscript }
        let start = ContinuousClock.now
        let sortedCues = cues.sortedByTimeline()
        let lang = Self.languageInstruction(for: language)
        onProgress(0.05, "正在准备字幕校准分片...")

        struct CalibrationChunk: Sendable {
            let contextPrefix: [SubtitleCue]
            let editable: [SubtitleCue]
        }

        let cueLimit = 60
        let charLimit = min(maxCharactersPerChunk, 8_000)
        var chunks: [CalibrationChunk] = []
        var cursor = 0
        while cursor < sortedCues.count {
            let prefixStart = max(0, cursor - 2)
            let contextPrefix = Array(sortedCues[prefixStart..<cursor])
            var editable: [SubtitleCue] = []
            var usedChars = 0
            while cursor < sortedCues.count && editable.count < cueLimit {
                let cue = sortedCues[cursor]
                let lineLen = TranscriptChunker.formatLine(for: cue).count + 1
                if !editable.isEmpty && usedChars + lineLen > charLimit { break }
                editable.append(cue)
                usedChars += lineLen
                cursor += 1
            }
            chunks.append(CalibrationChunk(contextPrefix: contextPrefix, editable: editable))
        }

        let refBudget = min(referenceMaxCharacters, 4_000)
        let videoTitle = video.title
        let totalChunks = chunks.count
        AppLog.ai.info("Starting subtitle calibration video=\(video.id.uuidString) cues=\(sortedCues.count) chunks=\(totalChunks) refs=\(references.count) model=\(modelName)")
        onProgress(0.10, totalChunks > 1 ? "正在并行校准字幕 (0/\(totalChunks))..." : "正在校准字幕...")

        let perChunkMaps: [[Int: String]] = try await Self.mapConcurrently(
            chunks,
            maxConcurrency: maxConcurrentRequests,
            onItemCompleted: { done, total in
                let p = 0.10 + (Double(done) / Double(max(total, 1))) * 0.80
                onProgress(p, "正在校准字幕 (\(done)/\(total))...")
            }
        ) { _, chunk in
            let chunkQuery = chunk.editable.map(\.text).joined(separator: " ")
            let refContext = ReferenceContextBuilder.buildContext(from: references, query: chunkQuery, maxCharacters: refBudget)
            let system = Self.calibrationSystemPrompt(lang, hasReferences: !refContext.isEmpty)
            let editableBySeq = Dictionary(chunk.editable.map { ($0.seq, $0) }, uniquingKeysWith: { first, _ in first })
            let editableText = chunk.editable.map(TranscriptChunker.formatLine).joined(separator: "\n")
            let contextText = chunk.contextPrefix.map(TranscriptChunker.formatLine).joined(separator: "\n")

            var user = "Video title: \(videoTitle)\n"
            if !refContext.isEmpty {
                user += "\nReference materials (authoritative spelling/terminology):\n\(refContext)\n"
            }
            if !contextText.isEmpty {
                user += "\nPreceding context cues (read-only, do NOT include in corrections):\n\(contextText)\n"
            }
            user += "\nEditable subtitle cues (`[#seq MM:SS] text`):\n\(editableText)"

            let envelope = try await self.completeJSON(CalibrationEnvelopeJSON.self, system: system, user: user)
            var accepted: [Int: String] = [:]
            for item in envelope.corrections {
                guard let originalCue = editableBySeq[item.seq] else { continue }
                let cleaned = item.text
                    .replacingOccurrences(of: "[\r\n\t]+", with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let originalTrimmed = originalCue.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty, cleaned != originalTrimmed else { continue }
                let maxAllowedLength = max(originalTrimmed.count * 3 + 40, 200)
                guard cleaned.count <= maxAllowedLength else { continue }
                accepted[item.seq] = cleaned
            }
            return accepted
        }

        var mergedCorrections: [Int: String] = [:]
        for map in perChunkMaps {
            for (seq, text) in map { mergedCorrections[seq] = text }
        }

        var updatedCues = sortedCues
        var dbUpdates: [(cueId: Int64, text: String)] = []
        var correctedCount = 0

        for idx in updatedCues.indices {
            let seq = updatedCues[idx].seq
            if let corrected = mergedCorrections[seq] {
                updatedCues[idx].text = corrected
                updatedCues[idx].isEdited = true
                correctedCount += 1
                if let cueId = updatedCues[idx].id {
                    dbUpdates.append((cueId: cueId, text: corrected))
                }
            }
        }

        if !dbUpdates.isEmpty, let subtitleRepository {
            onProgress(0.94, "正在保存校准结果...")
            try await subtitleRepository.updateCuesText(dbUpdates)
        }
        onProgress(1.0, "字幕校准完成")
        AppLog.ai.info("Subtitle calibration completed video=\(video.id.uuidString) corrected=\(correctedCount)/\(updatedCues.count) elapsedMs=\(AppLog.elapsedMs(since: start))")
        return SubtitleCalibrationResult(updatedCues: updatedCues, correctedCount: correctedCount)
    }

    internal static func selectCuesForQuestion(question: String, cues: [SubtitleCue], chapters: [Chapter], focusMs: Int64?, maxCharacters: Int) -> [SubtitleCue] {
        let sorted = cues.sortedByTimeline()
        guard !sorted.isEmpty else { return [] }
        let budget = max(1, maxCharacters)
        // Quick lower-bound check before formatting every cue line on huge transcripts.
        var estTotal = 0
        for c in sorted { estTotal += c.text.count + 14; if estTotal > budget { break } }
        if estTotal <= budget && sorted.reduce(0, { $0 + TranscriptChunker.formatLine(for: $1).count + 1 }) <= budget { return sorted }

        let tokens = questionTokens(question), sortedChapters = chapters.sortedByTimeline()
        let focusCh = focusMs.flatMap { VideoWatchStatus.currentChapter(for: $0, in: sortedChapters) }
        let focusUpper = focusCh.map { $0.startMs < Int64.max ? max($0.startMs + 1, $0.endMs) : $0.endMs }
        var scores = [Int](repeating: 0, count: sorted.count), inFocus = [Bool](repeating: false, count: sorted.count)
        var hits: [(index: Int, score: Int)] = []

        for i in sorted.indices {
            let cue = sorted[i]
            if let focusCh, let focusUpper, cue.endMs > focusCh.startMs && cue.startMs < focusUpper { inFocus[i] = true }
            if !tokens.isEmpty {
                var s = 0
                for t in tokens where cue.text.localizedCaseInsensitiveContains(t) { s += 1 }
                if s > 0 { scores[i] = s; hits.append((i, s)) }
            }
        }

        var chosen = [Bool](repeating: false, count: sorted.count), neighborBonus = [Int](repeating: 0, count: sorted.count)
        for i in sorted.indices where inFocus[i] { chosen[i] = true }
        hits.sort { $0.score != $1.score ? $0.score > $1.score : $0.index < $1.index }
        for e in hits.prefix(12) {
            chosen[e.index] = true
            if e.index > 0 { chosen[e.index - 1] = true; neighborBonus[e.index - 1] = max(neighborBonus[e.index - 1], 6) }
            if e.index + 1 < sorted.count { chosen[e.index + 1] = true; neighborBonus[e.index + 1] = max(neighborBonus[e.index + 1], 6) }
        }

        let ranked = sorted.indices.filter { chosen[$0] }
        if ranked.isEmpty {
            var fitted: [SubtitleCue] = [], used = 0
            for i in sorted.indices {
                let add = TranscriptChunker.formatLine(for: sorted[i]).count + 1
                if used + add > budget, !fitted.isEmpty { break }
                fitted.append(sorted[i]); used += add
            }
            return fitted
        }

        let prioritized = ranked.map { (idx: $0, p: scores[$0] * 10 + (inFocus[$0] ? 5 : 0) + neighborBonus[$0]) }
            .sorted { $0.p != $1.p ? $0.p > $1.p : sorted[$0.idx].startMs < sorted[$1.idx].startMs }
        var accepted = [Bool](repeating: false, count: sorted.count), used = 0, any = false
        for e in prioritized {
            let add = TranscriptChunker.formatLine(for: sorted[e.idx]).count + 1
            if used + add > budget, any { continue }
            accepted[e.idx] = true; any = true; used += add
        }
        return sorted.indices.compactMap { accepted[$0] ? sorted[$0] : nil }
    }

    private static let stopWords: Set<String> = ["the", "and", "for", "are", "was", "were", "how", "what", "when", "where", "why", "who", "does", "did", "can", "could", "would", "should", "about", "with", "from", "this", "that", "these", "those", "into", "onto", "your"]

    internal static func questionTokens(_ question: String) -> [String] {
        var tokens: Set<String> = [], asciiRun: [UInt8] = [], cjkRun: [Character] = []
        func flushASCII() {
            if asciiRun.count >= 2 {
                let w = String(decoding: asciiRun, as: UTF8.self)
                if asciiRun.count >= 3 ? !stopWords.contains(w) : w.utf8.contains(where: { $0 >= 97 && $0 <= 122 }) { tokens.insert(w) }
            }
            asciiRun.removeAll(keepingCapacity: true)
        }
        func flushCJK() {
            if cjkRun.count >= 2 { for i in 0..<(cjkRun.count - 1) { tokens.insert(String(cjkRun[i...i + 1])) } }
            cjkRun.removeAll(keepingCapacity: true)
        }
        for ch in question.lowercased() {
            if let a = ch.asciiValue, (97...122).contains(a) || (48...57).contains(a) { flushCJK(); asciiRun.append(a) }
            else if ch.unicodeScalars.allSatisfy({ let v = $0.value; return (0x4E00...0x9FFF).contains(v) || (0x3040...0x30FF).contains(v) || (0xAC00...0xD7AF).contains(v) }) {
                flushASCII(); cjkRun.append(ch)
            } else { flushASCII(); flushCJK() }
        }
        flushASCII(); flushCJK()
        return Array(tokens)
    }

    private nonisolated func completeJSON<T: Decodable & Sendable>(_ type: T.Type, system: String, user: String, maxTokens: Int? = nil) async throws -> T {
        var budget = maxTokens, lastError: Error = LLMError.invalidResponse
        for attempt in 0..<3 {
            try Task.checkCancellation()
            do {
                let raw = try await provider.complete(LLMRequest(systemPrompt: system, userPrompt: user, model: modelName, temperature: 0.2, maxTokens: budget, responseJSONObject: true))
                return try LLMJSONExtractor.decode(type, from: raw)
            } catch let error as LLMError {
                lastError = error
                switch error {
                case .decodingFailed, .invalidResponse, .reasoningBudgetExhausted:
                    let nextBudget = Self.nextEscalatedBudget(from: budget, defaultMaxTokens: defaultMaxTokens)
                    if attempt < 2 {
                        AppLog.ai.warning("LLM JSON attempt \(attempt + 1)/3 failed (\(AppLog.truncate(error.localizedDescription))); nextMaxTokens=\(nextBudget)")
                        budget = nextBudget
                    } else {
                        AppLog.ai.warning("LLM JSON attempt \(attempt + 1)/3 failed (\(AppLog.truncate(error.localizedDescription)))")
                    }
                case .httpError(let status, let msg) where status == 429 || status >= 500:
                    // Some gateways (e.g. OpenCode Go) report a reasoning model that burned the whole
                    // max_tokens budget as a 5xx plain-text error instead of finish_reason="length";
                    // retrying at the same budget would fail identically, so escalate like below.
                    if status >= 500 && LLMError.messageIndicatesBudgetExhaustion(msg) {
                        lastError = LLMError.reasoningBudgetExhausted
                        let nextBudget = Self.nextEscalatedBudget(from: budget, defaultMaxTokens: defaultMaxTokens)
                        if attempt < 2 {
                            AppLog.ai.warning("LLM JSON attempt \(attempt + 1)/3: server reported reasoning budget exhausted (HTTP \(status)); nextMaxTokens=\(nextBudget)")
                            budget = nextBudget
                        } else {
                            AppLog.ai.warning("LLM JSON attempt \(attempt + 1)/3: server reported reasoning budget exhausted (HTTP \(status))")
                        }
                    } else {
                        AppLog.ai.warning("LLM transient HTTP \(status) on attempt \(attempt + 1)/3")
                        if attempt < 2 { try await Task.sleep(for: .milliseconds(attempt == 0 ? 250 : 750)) }
                    }
                default:
                    AppLog.ai.error("LLM request failed without retry: \(AppLog.truncate(error.localizedDescription))")
                    throw error
                }
            }
        }
        AppLog.ai.error("LLM JSON completion exhausted 3 attempts: \(AppLog.truncate(lastError.localizedDescription))")
        throw lastError
    }

    private nonisolated static func nextEscalatedBudget(from currentBudget: Int?, defaultMaxTokens: Int?) -> Int {
        let current = currentBudget ?? defaultMaxTokens ?? 4096
        let doubled = current <= 32_768 ? current * 2 : max(65_536, current)
        return max(doubled, 8192)
    }

    private nonisolated static func mapConcurrently<Input: Sendable, Output: Sendable>(
        _ items: [Input],
        maxConcurrency: Int,
        onItemCompleted: (@Sendable (Int, Int) -> Void)? = nil,
        operation: @escaping @Sendable (Int, Input) async throws -> Output
    ) async throws -> [Output] {
        guard !items.isEmpty else { return [] }
        let total = items.count
        let limit = max(1, min(maxConcurrency, total))
        if limit == 1 {
            var results: [Output] = []
            results.reserveCapacity(total)
            for (idx, item) in items.enumerated() {
                try Task.checkCancellation()
                let value = try await operation(idx, item)
                results.append(value)
                onItemCompleted?(idx + 1, total)
            }
            return results
        }

        return try await withThrowingTaskGroup(of: (Int, Output).self) { group in
            var results = [Output?](repeating: nil, count: total)
            var nextToLaunch = 0
            var completedCount = 0

            while nextToLaunch < limit {
                let idx = nextToLaunch
                let item = items[idx]
                group.addTask {
                    try Task.checkCancellation()
                    return (idx, try await operation(idx, item))
                }
                nextToLaunch += 1
            }

            while let (idx, value) = try await group.next() {
                results[idx] = value
                completedCount += 1
                onItemCompleted?(completedCount, total)

                if nextToLaunch < total {
                    let nextIdx = nextToLaunch
                    let nextItem = items[nextIdx]
                    group.addTask {
                        try Task.checkCancellation()
                        return (nextIdx, try await operation(nextIdx, nextItem))
                    }
                    nextToLaunch += 1
                }
            }

            return results.compactMap { $0 }
        }
    }

    private nonisolated func summarizeChapterWindow(videoTitle: String, chapter: Chapter, cues: [SubtitleCue], languageInstruction: String, references: [ReferenceMaterial] = []) async throws -> String {
        let chunks = TranscriptChunker.chunk(cues: cues, maxCharactersPerChunk: maxCharactersPerChunk, overlapCueCount: 1)
        let windowPreview = String(cues.map(\.text).joined(separator: " ").prefix(1_200))
        let refContext = ReferenceContextBuilder.buildContext(from: references, query: "\(chapter.title) \(windowPreview)", maxCharacters: min(referenceMaxCharacters, 4_000))
        var header = "Video title: \(videoTitle)\nChapter: \(chapter.title)\nTime range: \(TimestampFormatter.formatDisplay(chapter.startMs))–\(TimestampFormatter.formatDisplay(chapter.endMs))\n"
        if !refContext.isEmpty {
            header += "\nReference materials (for terminology and context):\n\(refContext)\n"
        }
        header += "\n"
        if chunks.count <= 1 {
            let transcript = chunks.first?.formattedText ?? cues.map(TranscriptChunker.formatLine).joined(separator: "\n")
            return try await completeJSON(ChapterSummaryJSON.self, system: Self.chapterSummarySystemPrompt(languageInstruction), user: header + "Transcript (each line is `[#seq MM:SS] text`):\n" + transcript).summaryMarkdown
        }
        let chunkSys = Self.chunkSummarySystemPrompt(languageInstruction)
        let totalChunks = chunks.count
        let rawNotes = try await Self.mapConcurrently(chunks, maxConcurrency: maxConcurrentRequests) { i, chunk in
            try await self.completeJSON(
                ChunkSummaryJSON.self,
                system: chunkSys,
                user: "Video title: \(videoTitle)\nSegment \(i + 1) of \(totalChunks)\n\nTranscript:\n\(chunk.formattedText)"
            ).segmentSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let notes = rawNotes.filter { !$0.isEmpty }
        let body = notes.enumerated().map { "Part \($0 + 1): \($1)" }.joined(separator: "\n")
        return try await completeJSON(ChapterSummaryJSON.self, system: Self.chapterSummarySystemPrompt(languageInstruction), user: header + "Combine these partial notes into one detailed chapter summary:\n" + body).summaryMarkdown
    }

    private static func cuesOverlapping(_ chapter: Chapter, in sortedCues: [SubtitleCue]) -> [SubtitleCue] {
        let upper = chapter.startMs < Int64.max ? max(chapter.startMs + 1, chapter.endMs) : chapter.endMs
        var low = 0, high = sortedCues.count
        while low < high { let mid = low + (high - low) / 2; if sortedCues[mid].startMs < upper { low = mid + 1 } else { high = mid } }
        return sortedCues[..<low].filter { $0.endMs > chapter.startMs }
    }

    private static func buildCueMap(_ cues: [SubtitleCue]) -> [Int: SubtitleCue] { Dictionary(cues.map { ($0.seq, $0) }, uniquingKeysWith: { _, latest in latest }) }
    private func resolveDurationMs(video: VideoItem, cues: [SubtitleCue]) -> Int64 { max(video.durationMs, cues.map(\.endMs).max() ?? 0) }
    private static func resolveStartMs(cueSeq: Int?, fallbackStartMs: Int64?, cueBySeq: [Int: SubtitleCue]) -> Int64? { cueSeq.flatMap { cueBySeq[$0]?.startMs } ?? fallbackStartMs }
    private static func clampMs(_ value: Int64, durationMs: Int64) -> Int64 { min(max(0, value), max(0, durationMs)) }

    internal static func shouldSkipChapterReduce(
        chunks: [TranscriptChunk],
        perChunkCandidates: [[ChapterCandidateJSON]],
        cueBySeq: [Int: SubtitleCue],
        effectiveDurationMs: Int64
    ) -> Bool {
        guard chunks.count > 1, chunks.count == perChunkCandidates.count else { return false }

        var prevMaxStartMs: Int64?
        for chunkIdx in 0..<chunks.count {
            let resolved: [Int64] = perChunkCandidates[chunkIdx].compactMap { c in
                let title = c.title.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !title.isEmpty, let raw = resolveStartMs(cueSeq: c.cueSeq, fallbackStartMs: c.startMs, cueBySeq: cueBySeq) else { return nil }
                let clamped = clampMs(raw, durationMs: effectiveDurationMs)
                if effectiveDurationMs > 0 && clamped >= effectiveDurationMs { return nil }
                return clamped
            }.sorted()

            if chunkIdx > 0, let firstStart = resolved.first {
                if abs(firstStart - chunks[chunkIdx].startMs) < 15_000 { return false }
                if let prev = prevMaxStartMs, firstStart <= prev + 30_000 { return false }
            }
            if let chunkMax = resolved.last {
                prevMaxStartMs = prevMaxStartMs.map { max($0, chunkMax) } ?? chunkMax
            }
        }

        let normalized = normalizeChapters(
            perChunkCandidates.flatMap { $0 },
            videoId: UUID(),
            cueBySeq: cueBySeq,
            effectiveDurationMs: effectiveDurationMs
        )
        // Chapter count is intentionally uncapped: only seam collisions and duplicate titles force a reduce pass.
        guard !normalized.isEmpty else { return false }

        let titles = normalized.map { $0.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        return Set(titles).count == titles.count
    }

    internal static func normalizeChapters(_ candidates: [ChapterCandidateJSON], videoId: UUID, cueBySeq: [Int: SubtitleCue], effectiveDurationMs: Int64) -> [Chapter] {
        struct Draft { let title: String; let summary: String?; let startMs: Int64 }
        let resolved: [Draft] = candidates.compactMap { c in
            let title = c.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, let raw = resolveStartMs(cueSeq: c.cueSeq, fallbackStartMs: c.startMs, cueBySeq: cueBySeq) else { return nil }
            let clamped = clampMs(raw, durationMs: effectiveDurationMs)
            if effectiveDurationMs > 0 && clamped >= effectiveDurationMs { return nil }
            let s = c.summary?.trimmingCharacters(in: .whitespacesAndNewlines)
            return Draft(title: title, summary: (s?.isEmpty == false) ? s : nil, startMs: clamped)
        }.sorted { $0.startMs < $1.startMs }

        var dedup: [Draft] = []
        for item in resolved where dedup.last.map({ abs(item.startMs - $0.startMs) >= 2_000 }) ?? true { dedup.append(item) }
        return dedup.indices.compactMap { idx in
            let item = dedup[idx]
            let endMs = (idx + 1 < dedup.count) ? max(item.startMs, dedup[idx + 1].startMs) : max(item.startMs, effectiveDurationMs)
            if effectiveDurationMs > 0 && endMs <= item.startMs { return nil }
            return Chapter(videoId: videoId, source: .ai, seq: idx + 1, title: item.title, summary: item.summary, startMs: item.startMs, endMs: endMs, isEdited: false)
        }
    }

    private static func languageInstruction(for code: String) -> String {
        switch code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "zh", "zh-cn", "zh-hans", "zh-tw", "zh-hant": return "Chinese"
        case "en", "en-us", "en-gb": return "English"
        case "ja": return "Japanese"; case "ko": return "Korean"; case "es": return "Spanish"; case "fr": return "French"; case "de": return "German"
        default: return "the primary language used in the transcript"
        }
    }

    private static func promptHeader(title: String, durationMs: Int64) -> String { "Video title: \(title)\nDuration: \(TimestampFormatter.formatDisplay(durationMs))\n" }

    private static func summarySystemPrompt(_ lang: String) -> String {
        "You analyze video transcripts and produce concise, accurate summaries. Write all text values in \(lang).\nRespond ONLY with valid JSON:\n{\"overview_markdown\":\"2-4 sentence executive summary in Markdown\",\"key_points\":[{\"title\":\"Short takeaway title\",\"detail\":\"1-2 sentence explanation\",\"cue_seq\":12}]}\nEvery `cue_seq` MUST be an exact `#seq` number present in the provided transcript or notes."
    }

    private static func chunkSummarySystemPrompt(_ lang: String) -> String {
        "You summarize one segment of a longer video transcript. Write all text values in \(lang).\nRespond ONLY with valid JSON:\n{\"segment_summary\":\"2 sentence summary of this segment\",\"key_points\":[{\"title\":\"Short point title\",\"detail\":\"Brief detail\",\"cue_seq\":12}]}\nEvery `cue_seq` MUST match an exact `#seq` present in this segment."
    }

    private static func reduceSummaryUserPrompt(title: String, durationMs: Int64, notes: [ChunkSummaryJSON], referenceContext: String = "") -> String {
        let sections = notes.enumerated().map { idx, n in
            "Segment \(idx + 1): \(n.segmentSummary)\nKey points:\n" + n.keyPoints.map { "  - [\($0.cueSeq.map { "#\($0)" } ?? "none")] \($0.title): \($0.detail)" }.joined(separator: "\n")
        }.joined(separator: "\n\n")
        let refBlock = referenceContext.isEmpty ? "" : "\nAttached reference materials (use for accurate terminology and context):\n\(referenceContext)\n"
        return promptHeader(title: title, durationMs: durationMs) + refBlock + "\nCombine these segment notes into a unified summary with 5-8 top key points (keep accurate `cue_seq` numbers):\n\(sections)"
    }

    private nonisolated static func chaptersSystemPrompt(_ lang: String, consolidate: Bool) -> String {
        let role = consolidate ? "You consolidate candidate video chapter boundaries into logical chapters without overlap." : "You divide a video transcript into clear, logical chapters aligned with topic transitions."
        return "\(role) Write chapter titles and summaries in \(lang).\nRespond ONLY with compact JSON (no markdown fences or commentary):\n{\"chapters\":[{\"title\":\"Concise chapter title (2-6 words)\",\"summary\":\"1 brief sentence (<=12 words)\",\"cue_seq\":1}]}\nEvery `cue_seq` MUST be an exact `#seq` from the provided transcript where that chapter begins."
    }

    private nonisolated static func chaptersMapSystemPrompt(_ lang: String) -> String {
        "You divide a transcript segment into major logical chapters aligned with topic transitions. Write titles and summaries in \(lang).\nRespond ONLY with compact JSON (no markdown fences or commentary):\n{\"chapters\":[{\"title\":\"Concise title (2-6 words)\",\"summary\":\"Brief phrase (<=12 words)\",\"cue_seq\":1}]}\nIdentify the major topic transitions (do not invent minor ones). Every `cue_seq` MUST be an exact `#seq` from this segment."
    }

    private static func reduceChaptersUserPrompt(title: String, durationMs: Int64, candidates: [ChapterCandidateJSON], cueBySeq: [Int: SubtitleCue], referenceContext: String = "", customInstructions: String = "") -> String {
        let lines = candidates.map { c in
            "- [\(c.cueSeq.map { "#\($0)" } ?? "unknown") \(c.cueSeq.flatMap { cueBySeq[$0]?.startMs }.map(TimestampFormatter.formatDisplay) ?? "")] \(c.title) — \(c.summary ?? "")"
        }.joined(separator: "\n")
        let refBlock = referenceContext.isEmpty ? "" : "\nAttached reference materials:\n\(referenceContext)\n"
        return promptHeader(title: title, durationMs: durationMs) + refBlock + customInstructionBlock(customInstructions) + "\nMerge overlapping or overly granular boundaries into cohesive chapters (keep the granularity the content warrants) keeping valid `cue_seq` numbers:\n\(lines)"
    }

    /// Wraps user-supplied chaptering instructions into a prompt block; empty when no usable text remains.
    /// JSON schema and `cue_seq` grounding rules always take precedence over user instructions.
    internal static func customInstructionBlock(_ instructions: String) -> String {
        let trimmed = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let capped = trimmed.count > 2_000 ? String(trimmed.prefix(2_000)) : trimmed
        return "\nAdditional user instructions for chaptering (follow them where possible; the JSON schema and `cue_seq` grounding rules always take precedence):\n\(capped)\n"
    }

    private static func chapterSummarySystemPrompt(_ lang: String) -> String {
        "You write a detailed summary of a single video chapter from its transcript. Write in \(lang).\nRespond ONLY with valid JSON:\n{\"summary_markdown\":\"Markdown of 2-4 short paragraphs or bullet points covering arguments, examples, and conclusions\"}\nStay faithful to the transcript. Do not invent facts that are not supported by it."
    }

    private static func qaSystemPrompt(_ lang: String, hasReferences: Bool = false) -> String {
        if hasReferences {
            return "You answer questions about a single video using the supplied transcript, chapter outline, and attached reference materials. Write in \(lang).\nRespond ONLY with valid JSON:\n{\"answer_markdown\":\"Direct answer in Markdown. Mention timestamps as MM:SS when referencing video moments.\",\"citations\":[{\"cue_seq\":12,\"quote\":\"short excerpt copied from that cue\"}]}\nEvery `cue_seq` MUST be an exact `#seq` present in the transcript (never invent a `cue_seq` for reference materials). If unsupported by both transcript and references, say so and return `\"citations\": []`."
        }
        return "You answer questions about a single video using only the supplied transcript and chapter outline. Write in \(lang).\nRespond ONLY with valid JSON:\n{\"answer_markdown\":\"Direct answer in Markdown. Mention timestamps as MM:SS when helpful.\",\"citations\":[{\"cue_seq\":12,\"quote\":\"short excerpt copied from that cue\"}]}\nEvery `cue_seq` MUST be an exact `#seq` present in the transcript. If unsupported, say so and return `\"citations\": []`."
    }

    private static func qaUserPrompt(title: String, durationMs: Int64, question: String, chapters: [Chapter], priorExchanges: [VideoQAExchange], referenceContext: String = "", transcript: String) -> String {
        let outline = chapters.sortedByTimeline().map { ch in
            let flat = ch.summary?.replacingOccurrences(of: "\n", with: " ") ?? ""
            let suffix = flat.isEmpty ? "" : " — " + (flat.count > 160 ? String(flat.prefix(160)) + "…" : flat)
            return "- [\(TimestampFormatter.formatDisplay(ch.startMs))–\(TimestampFormatter.formatDisplay(ch.endMs))] \(ch.title)\(suffix)"
        }.joined(separator: "\n")
        let history = priorExchanges.suffix(3).map { ex in
            let flat = ex.answerMarkdown.replacingOccurrences(of: "\n", with: " ")
            return "Q: \(ex.question)\nA: \(flat.count > 400 ? String(flat.prefix(400)) + "…" : flat)"
        }.joined(separator: "\n\n")
        let refBlock = referenceContext.isEmpty ? "" : "Reference materials:\n\(referenceContext)\n\n"
        return promptHeader(title: title, durationMs: durationMs) + "\nChapter outline:\n\(outline.isEmpty ? "(none)" : outline)\n\n"
            + refBlock
            + (history.isEmpty ? "" : "Previous questions:\n\(history)\n\n") + "Question: \(question)\n\nTranscript (each line is `[#seq MM:SS] text`):\n\(transcript)"
    }

    private nonisolated static func calibrationSystemPrompt(_ lang: String, hasReferences: Bool) -> String {
        let refNote = hasReferences ? " Use the attached reference materials as the authoritative source for technical terms, proper nouns, and names." : ""
        return """
        You proofread and calibrate ASR-generated video subtitle cues in \(lang). Fix speech-recognition homophone errors, misspelled technical terms or names, and obvious punctuation/casing issues.\(refNote)
        Rules:
        - Do NOT merge, split, delete, reorder, or translate cues.
        - Only include cues whose text actually needs correction. If no cues need correction, return `{"corrections":[]}`.
        - Every `seq` MUST be an exact `#seq` from the editable subtitle cues.
        Respond ONLY with valid JSON:
        {"corrections":[{"seq":12,"text":"corrected subtitle text"}]}
        """
    }
}

internal struct SummaryJSON: Decodable, Sendable { let overviewMarkdown: String; let keyPoints: [KeyPointJSON]; enum CodingKeys: String, CodingKey { case overviewMarkdown = "overview_markdown", keyPoints = "key_points" } }
internal struct ChunkSummaryJSON: Decodable, Sendable { let segmentSummary: String; let keyPoints: [KeyPointJSON]; enum CodingKeys: String, CodingKey { case segmentSummary = "segment_summary", keyPoints = "key_points" } }
internal struct ChapterSummaryJSON: Decodable, Sendable { let summaryMarkdown: String; enum CodingKeys: String, CodingKey { case summaryMarkdown = "summary_markdown" } }

internal struct KeyPointJSON: Decodable, Sendable {
    let title: String; let detail: String; let cueSeq: Int?; let startMs: Int64?
    enum CodingKeys: String, CodingKey { case title, detail, cueSeq = "cue_seq", startMs = "start_ms" }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = try c.decode(String.self, forKey: .title); detail = try c.decode(String.self, forKey: .detail)
        cueSeq = FlexibleInt64.decode(c, forKey: .cueSeq).flatMap { Int(exactly: $0) }; startMs = FlexibleInt64.decode(c, forKey: .startMs)
    }
}

internal struct ChaptersEnvelopeJSON: Decodable, Sendable {
    let chapters: [ChapterCandidateJSON]
    enum CodingKeys: String, CodingKey { case chapters }
    init(from decoder: Decoder) throws {
        if let c = try? decoder.container(keyedBy: CodingKeys.self), let list = try? c.decode([ChapterCandidateJSON].self, forKey: .chapters) { chapters = list; return }
        chapters = try [ChapterCandidateJSON](from: decoder)
    }
}

internal struct ChapterCandidateJSON: Decodable, Sendable {
    let title: String; let summary: String?; let cueSeq: Int?; let startMs: Int64?
    enum CodingKeys: String, CodingKey { case title, summary, cueSeq = "cue_seq", startMs = "start_ms" }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = try c.decode(String.self, forKey: .title); summary = (try? c.decodeIfPresent(String.self, forKey: .summary)) ?? nil
        cueSeq = FlexibleInt64.decode(c, forKey: .cueSeq).flatMap { Int(exactly: $0) }; startMs = FlexibleInt64.decode(c, forKey: .startMs)
    }
}

internal struct QAJSON: Decodable, Sendable {
    let answerMarkdown: String; let citations: [QACitationJSON]
    enum CodingKeys: String, CodingKey { case answerMarkdown = "answer_markdown", citations }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        answerMarkdown = try c.decode(String.self, forKey: .answerMarkdown)
        citations = try c.decodeIfPresent([QACitationJSON].self, forKey: .citations) ?? []
    }
}

internal struct QACitationJSON: Decodable, Sendable {
    let cueSeq: Int?; let startMs: Int64?; let quote: String?
    enum CodingKeys: String, CodingKey { case cueSeq = "cue_seq", startMs = "start_ms", quote }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cueSeq = FlexibleInt64.decode(c, forKey: .cueSeq).flatMap { Int(exactly: $0) }
        startMs = FlexibleInt64.decode(c, forKey: .startMs); quote = (try? c.decodeIfPresent(String.self, forKey: .quote)) ?? nil
    }
}

private enum FlexibleInt64 {
    static func decode<K: CodingKey>(_ c: KeyedDecodingContainer<K>, forKey key: K) -> Int64? {
        if let v = try? c.decodeIfPresent(Int64.self, forKey: key) { return v }
        if let raw = try? c.decodeIfPresent(String.self, forKey: key) {
            var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("#") { trimmed.removeFirst() }
            if let v = Int64(trimmed) { return v }
        }
        if let d = try? c.decodeIfPresent(Double.self, forKey: key), d.isFinite, d >= Double(Int64.min), d < Double(Int64.max) { return Int64(d) }
        return nil
    }
}

internal struct CalibrationEnvelopeJSON: Decodable, Sendable {
    let corrections: [CalibrationItemJSON]
    enum CodingKeys: String, CodingKey { case corrections }
    init(from decoder: Decoder) throws {
        if let c = try? decoder.container(keyedBy: CodingKeys.self), let list = try? c.decode([CalibrationItemJSON].self, forKey: .corrections) {
            corrections = list
            return
        }
        corrections = (try? [CalibrationItemJSON](from: decoder)) ?? []
    }
}

internal struct CalibrationItemJSON: Decodable, Sendable {
    let seq: Int
    let text: String
    enum CodingKeys: String, CodingKey { case seq, text }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let parsed = FlexibleInt64.decode(c, forKey: .seq).flatMap({ Int(exactly: $0) }) else {
            throw DecodingError.dataCorruptedError(forKey: .seq, in: c, debugDescription: "Invalid cue seq")
        }
        seq = parsed
        text = try c.decode(String.self, forKey: .text)
    }
}
