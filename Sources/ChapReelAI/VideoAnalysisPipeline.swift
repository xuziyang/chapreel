import ChapReelCore
import Foundation

/// Orchestrates transcript chunking, Map-Reduce prompting, timestamp grounding, and DB persistence.
public actor VideoAnalysisPipeline {
    private let provider: any LLMProvider
    private let analysisRepository: any AnalysisRepository
    private let modelName: String
    private let maxCharactersPerChunk: Int

    public init(
        provider: any LLMProvider,
        analysisRepository: any AnalysisRepository,
        modelName: String,
        maxCharactersPerChunk: Int = 12_000
    ) {
        self.provider = provider
        self.analysisRepository = analysisRepository
        self.modelName = modelName
        self.maxCharactersPerChunk = maxCharactersPerChunk
    }

    /// Generates and persists a `VideoSummary` with timestamp-grounded key takeaways.
    public func generateSummary(
        video: VideoItem,
        cues: [SubtitleCue],
        language: String,
        onProgress: @escaping @Sendable (Double, String) -> Void = { _, _ in }
    ) async throws -> VideoSummary {
        guard !cues.isEmpty else {
            throw LLMError.emptyTranscript
        }

        let sortedCues = cues.sorted {
            if $0.startMs != $1.startMs { return $0.startMs < $1.startMs }
            return $0.seq < $1.seq
        }
        let cueBySeq = Dictionary(uniqueKeysWithValues: sortedCues.map { ($0.seq, $0) })
        let effectiveDurationMs = resolveDurationMs(video: video, cues: sortedCues)
        let targetLanguage = Self.languageInstruction(for: language)

        let chunks = TranscriptChunker.chunk(
            cues: sortedCues,
            maxCharactersPerChunk: maxCharactersPerChunk,
            overlapCueCount: 2
        )

        onProgress(0.08, "Preparing transcript for summary...")

        let summaryPayload: SummaryJSON
        if chunks.count == 1 {
            try Task.checkCancellation()
            onProgress(0.35, "Generating video summary...")
            let request = LLMRequest(
                systemPrompt: Self.summarySystemPrompt(languageInstruction: targetLanguage),
                userPrompt: Self.singleSummaryUserPrompt(
                    title: video.title,
                    durationMs: effectiveDurationMs,
                    transcript: chunks[0].formattedText
                ),
                model: modelName,
                temperature: 0.2,
                responseJSONObject: true
            )
            let raw = try await provider.complete(request)
            summaryPayload = try LLMJSONExtractor.decode(SummaryJSON.self, from: raw)
        } else {
            var chunkNotes: [ChunkSummaryJSON] = []
            for (idx, chunk) in chunks.enumerated() {
                try Task.checkCancellation()
                let fraction = 0.12 + (Double(idx) / Double(chunks.count)) * 0.58
                onProgress(fraction, "Summarizing part \(idx + 1)/\(chunks.count)...")

                let request = LLMRequest(
                    systemPrompt: Self.chunkSummarySystemPrompt(languageInstruction: targetLanguage),
                    userPrompt: Self.chunkSummaryUserPrompt(
                        title: video.title,
                        chunkIndex: idx + 1,
                        chunkCount: chunks.count,
                        transcript: chunk.formattedText
                    ),
                    model: modelName,
                    temperature: 0.2,
                    responseJSONObject: true
                )
                let raw = try await provider.complete(request)
                let note = try LLMJSONExtractor.decode(ChunkSummaryJSON.self, from: raw)
                chunkNotes.append(note)
            }

            try Task.checkCancellation()
            onProgress(0.76, "Synthesizing final summary...")
            let request = LLMRequest(
                systemPrompt: Self.summarySystemPrompt(languageInstruction: targetLanguage),
                userPrompt: Self.reduceSummaryUserPrompt(
                    title: video.title,
                    durationMs: effectiveDurationMs,
                    notes: chunkNotes
                ),
                model: modelName,
                temperature: 0.2,
                responseJSONObject: true
            )
            let raw = try await provider.complete(request)
            summaryPayload = try LLMJSONExtractor.decode(SummaryJSON.self, from: raw)
        }

        let resolvedKeyPoints: [SummaryKeyPoint] = summaryPayload.keyPoints.compactMap { item in
            let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = item.detail.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return nil }

            let rawMs = Self.resolveStartMs(
                cueSeq: item.cueSeq,
                fallbackStartMs: item.startMs,
                cueBySeq: cueBySeq
            ) ?? 0
            let clampedMs = Self.clampMs(rawMs, durationMs: effectiveDurationMs)
            return SummaryKeyPoint(title: title, detail: detail, startMs: clampedMs)
        }
        .sorted { $0.startMs < $1.startMs }

        let overview = summaryPayload.overviewMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = VideoSummary(
            videoId: video.id,
            trackId: sortedCues.first?.trackId,
            language: language,
            providerId: provider.id,
            modelName: modelName,
            overviewMarkdown: overview.isEmpty ? "No overview generated." : overview,
            keyPoints: resolvedKeyPoints,
            promptVersion: "v1"
        )

        onProgress(0.92, "Saving summary...")
        try await analysisRepository.saveSummary(summary)
        onProgress(1.0, "Summary ready")
        return summary
    }

    /// Generates and replaces `.ai` chapters while preserving existing `.manual` chapters.
    public func generateChapters(
        video: VideoItem,
        cues: [SubtitleCue],
        language: String,
        onProgress: @escaping @Sendable (Double, String) -> Void = { _, _ in }
    ) async throws -> [Chapter] {
        guard !cues.isEmpty else {
            throw LLMError.emptyTranscript
        }

        let sortedCues = cues.sorted {
            if $0.startMs != $1.startMs { return $0.startMs < $1.startMs }
            return $0.seq < $1.seq
        }
        let cueBySeq = Dictionary(uniqueKeysWithValues: sortedCues.map { ($0.seq, $0) })
        let effectiveDurationMs = resolveDurationMs(video: video, cues: sortedCues)
        let targetLanguage = Self.languageInstruction(for: language)

        let chunks = TranscriptChunker.chunk(
            cues: sortedCues,
            maxCharactersPerChunk: maxCharactersPerChunk,
            overlapCueCount: 2
        )

        onProgress(0.08, "Preparing transcript for chaptering...")

        let rawChapters: [ChapterCandidateJSON]
        if chunks.count == 1 {
            try Task.checkCancellation()
            onProgress(0.35, "Generating chapters...")
            let request = LLMRequest(
                systemPrompt: Self.chaptersSystemPrompt(languageInstruction: targetLanguage),
                userPrompt: Self.singleChaptersUserPrompt(
                    title: video.title,
                    durationMs: effectiveDurationMs,
                    transcript: chunks[0].formattedText
                ),
                model: modelName,
                temperature: 0.2,
                responseJSONObject: true
            )
            let raw = try await provider.complete(request)
            rawChapters = try LLMJSONExtractor.decode(ChaptersEnvelopeJSON.self, from: raw).chapters
        } else {
            var candidates: [ChapterCandidateJSON] = []
            for (idx, chunk) in chunks.enumerated() {
                try Task.checkCancellation()
                let fraction = 0.12 + (Double(idx) / Double(chunks.count)) * 0.56
                onProgress(fraction, "Detecting chapters in part \(idx + 1)/\(chunks.count)...")

                let request = LLMRequest(
                    systemPrompt: Self.chaptersSystemPrompt(languageInstruction: targetLanguage),
                    userPrompt: Self.chunkChaptersUserPrompt(
                        title: video.title,
                        chunkIndex: idx + 1,
                        chunkCount: chunks.count,
                        transcript: chunk.formattedText
                    ),
                    model: modelName,
                    temperature: 0.2,
                    responseJSONObject: true
                )
                let raw = try await provider.complete(request)
                let decoded = try LLMJSONExtractor.decode(ChaptersEnvelopeJSON.self, from: raw)
                candidates.append(contentsOf: decoded.chapters)
            }

            try Task.checkCancellation()
            onProgress(0.75, "Consolidating chapter timeline...")
            let reduceRequest = LLMRequest(
                systemPrompt: Self.reduceChaptersSystemPrompt(languageInstruction: targetLanguage),
                userPrompt: Self.reduceChaptersUserPrompt(
                    title: video.title,
                    durationMs: effectiveDurationMs,
                    candidates: candidates,
                    cueBySeq: cueBySeq
                ),
                model: modelName,
                temperature: 0.2,
                responseJSONObject: true
            )
            let rawReduced = try await provider.complete(reduceRequest)
            rawChapters = try LLMJSONExtractor.decode(ChaptersEnvelopeJSON.self, from: rawReduced).chapters
        }

        let normalized = Self.normalizeChapters(
            rawChapters,
            videoId: video.id,
            cueBySeq: cueBySeq,
            effectiveDurationMs: effectiveDurationMs
        )

        onProgress(0.92, "Saving chapters...")
        try await analysisRepository.replaceChapters(
            videoId: video.id,
            source: .ai,
            chapters: normalized
        )
        let persisted = try await analysisRepository.fetchChapters(videoId: video.id)
        onProgress(1.0, "Chapters ready")
        return persisted
    }

    // MARK: - Normalization & Grounding

    private func resolveDurationMs(video: VideoItem, cues: [SubtitleCue]) -> Int64 {
        let maxCueEnd = cues.map(\.endMs).max() ?? 0
        return max(video.durationMs, maxCueEnd)
    }

    private static func resolveStartMs(
        cueSeq: Int?,
        fallbackStartMs: Int64?,
        cueBySeq: [Int: SubtitleCue]
    ) -> Int64? {
        if let cueSeq, let matched = cueBySeq[cueSeq] {
            return matched.startMs
        }
        return fallbackStartMs
    }

    private static func clampMs(_ value: Int64, durationMs: Int64) -> Int64 {
        let upper = max(0, durationMs)
        return min(max(0, value), upper)
    }

    internal static func normalizeChapters(
        _ candidates: [ChapterCandidateJSON],
        videoId: UUID,
        cueBySeq: [Int: SubtitleCue],
        effectiveDurationMs: Int64
    ) -> [Chapter] {
        struct Draft {
            let title: String
            let summary: String?
            let startMs: Int64
        }

        let resolved: [Draft] = candidates.compactMap { candidate in
            let title = candidate.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return nil }
            guard let rawStart = resolveStartMs(
                cueSeq: candidate.cueSeq,
                fallbackStartMs: candidate.startMs,
                cueBySeq: cueBySeq
            ) else {
                return nil
            }
            let clamped = clampMs(rawStart, durationMs: effectiveDurationMs)
            let cleanedSummary = candidate.summary?.trimmingCharacters(in: .whitespacesAndNewlines)
            return Draft(
                title: title,
                summary: (cleanedSummary?.isEmpty == false) ? cleanedSummary : nil,
                startMs: clamped
            )
        }
        .sorted { $0.startMs < $1.startMs }

        // Deduplicate near-identical chapter starts (< 2 seconds apart), preserving the earliest entry.
        var deduplicated: [Draft] = []
        for item in resolved {
            if let last = deduplicated.last, abs(item.startMs - last.startMs) < 2_000 {
                continue
            }
            deduplicated.append(item)
        }

        guard !deduplicated.isEmpty else {
            return []
        }

        var result: [Chapter] = []
        result.reserveCapacity(deduplicated.count)

        for index in deduplicated.indices {
            let item = deduplicated[index]
            let endMs: Int64
            if index + 1 < deduplicated.count {
                endMs = max(item.startMs, deduplicated[index + 1].startMs)
            } else {
                endMs = max(item.startMs, effectiveDurationMs)
            }

            result.append(
                Chapter(
                    videoId: videoId,
                    source: .ai,
                    seq: index + 1,
                    title: item.title,
                    summary: item.summary,
                    startMs: item.startMs,
                    endMs: endMs,
                    isEdited: false
                )
            )
        }

        return result
    }

    // MARK: - Prompts

    private static func languageInstruction(for code: String) -> String {
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "zh", "zh-cn", "zh-hans", "zh-tw", "zh-hant":
            return "Chinese"
        case "en", "en-us", "en-gb":
            return "English"
        case "ja":
            return "Japanese"
        case "ko":
            return "Korean"
        case "es":
            return "Spanish"
        case "fr":
            return "French"
        case "de":
            return "German"
        case "", "auto":
            return "the primary language used in the transcript"
        default:
            return code
        }
    }

    private static func summarySystemPrompt(languageInstruction: String) -> String {
        """
        You analyze video transcripts and produce concise, accurate summaries.
        Write all text values in \(languageInstruction).
        Respond ONLY with valid JSON matching this schema:
        {
          "overview_markdown": "2-4 sentence executive summary in Markdown",
          "key_points": [
            {
              "title": "Short takeaway title",
              "detail": "1-2 sentence explanation",
              "cue_seq": 12
            }
          ]
        }
        Every `cue_seq` MUST be an exact `#seq` number present in the provided transcript or notes.
        """
    }

    private static func singleSummaryUserPrompt(title: String, durationMs: Int64, transcript: String) -> String {
        """
        Video title: \(title)
        Duration: \(TimestampFormatter.formatDisplay(durationMs))

        Transcript (each line is `[#seq MM:SS] text`):
        \(transcript)
        """
    }

    private static func chunkSummarySystemPrompt(languageInstruction: String) -> String {
        """
        You summarize one segment of a longer video transcript.
        Write all text values in \(languageInstruction).
        Respond ONLY with valid JSON matching this schema:
        {
          "segment_summary": "2 sentence summary of this segment",
          "key_points": [
            {
              "title": "Short point title",
              "detail": "Brief detail",
              "cue_seq": 12
            }
          ]
        }
        Every `cue_seq` MUST match an exact `#seq` present in this segment.
        """
    }

    private static func chunkSummaryUserPrompt(
        title: String,
        chunkIndex: Int,
        chunkCount: Int,
        transcript: String
    ) -> String {
        """
        Video title: \(title)
        Segment \(chunkIndex) of \(chunkCount)

        Transcript:
        \(transcript)
        """
    }

    private static func reduceSummaryUserPrompt(
        title: String,
        durationMs: Int64,
        notes: [ChunkSummaryJSON]
    ) -> String {
        let sections = notes.enumerated().map { index, note in
            let points = note.keyPoints.map { point in
                let seqText = point.cueSeq.map { "#\($0)" } ?? "none"
                return "  - [\(seqText)] \(point.title): \(point.detail)"
            }.joined(separator: "\n")
            return """
            Segment \(index + 1): \(note.segmentSummary)
            Key points:
            \(points)
            """
        }.joined(separator: "\n\n")

        return """
        Video title: \(title)
        Duration: \(TimestampFormatter.formatDisplay(durationMs))

        Combine these segment notes into a unified summary with 5-8 top key points (keep accurate `cue_seq` numbers):
        \(sections)
        """
    }

    private static func chaptersSystemPrompt(languageInstruction: String) -> String {
        """
        You divide a video transcript into clear, logical chapters aligned with topic transitions.
        Write chapter titles and summaries in \(languageInstruction).
        Respond ONLY with valid JSON matching this schema:
        {
          "chapters": [
            {
              "title": "Concise chapter title (2-8 words)",
              "summary": "1 sentence describing what this chapter covers",
              "cue_seq": 1
            }
          ]
        }
        Every `cue_seq` MUST be an exact `#seq` from the provided transcript where that chapter begins.
        """
    }

    private static func singleChaptersUserPrompt(title: String, durationMs: Int64, transcript: String) -> String {
        """
        Video title: \(title)
        Duration: \(TimestampFormatter.formatDisplay(durationMs))

        Create 3-12 sequential chapters covering the video from start to finish.
        Transcript:
        \(transcript)
        """
    }

    private static func chunkChaptersUserPrompt(
        title: String,
        chunkIndex: Int,
        chunkCount: Int,
        transcript: String
    ) -> String {
        """
        Video title: \(title)
        Segment \(chunkIndex) of \(chunkCount)

        Identify major topic transitions in this segment:
        \(transcript)
        """
    }

    private static func reduceChaptersSystemPrompt(languageInstruction: String) -> String {
        """
        You consolidate candidate video chapter boundaries into a clean, non-overlapping chapter list.
        Write chapter titles and summaries in \(languageInstruction).
        Respond ONLY with valid JSON matching this schema:
        {
          "chapters": [
            {
              "title": "Concise chapter title",
              "summary": "1 sentence summary",
              "cue_seq": 1
            }
          ]
        }
        """
    }

    private static func reduceChaptersUserPrompt(
        title: String,
        durationMs: Int64,
        candidates: [ChapterCandidateJSON],
        cueBySeq: [Int: SubtitleCue]
    ) -> String {
        let lines = candidates.map { candidate in
            let seqText = candidate.cueSeq.map { "#\($0)" } ?? "unknown"
            let timeText = candidate.cueSeq
                .flatMap { cueBySeq[$0]?.startMs }
                .map { TimestampFormatter.formatDisplay($0) } ?? ""
            let summaryText = candidate.summary ?? ""
            return "- [\(seqText) \(timeText)] \(candidate.title) — \(summaryText)"
        }.joined(separator: "\n")

        return """
        Video title: \(title)
        Duration: \(TimestampFormatter.formatDisplay(durationMs))

        Merge overlapping or overly granular boundaries into 4-14 cohesive chapters keeping valid `cue_seq` numbers:
        \(lines)
        """
    }
}

// MARK: - Internal JSON Schemas

internal struct SummaryJSON: Decodable {
    let overviewMarkdown: String
    let keyPoints: [KeyPointJSON]

    enum CodingKeys: String, CodingKey {
        case overviewMarkdown = "overview_markdown"
        case keyPoints = "key_points"
    }
}

internal struct ChunkSummaryJSON: Decodable {
    let segmentSummary: String
    let keyPoints: [KeyPointJSON]

    enum CodingKeys: String, CodingKey {
        case segmentSummary = "segment_summary"
        case keyPoints = "key_points"
    }
}

internal struct KeyPointJSON: Decodable {
    let title: String
    let detail: String
    let cueSeq: Int?
    let startMs: Int64?

    enum CodingKeys: String, CodingKey {
        case title
        case detail
        case cueSeq = "cue_seq"
        case startMs = "start_ms"
    }
}

internal struct ChaptersEnvelopeJSON: Decodable {
    let chapters: [ChapterCandidateJSON]
}

internal struct ChapterCandidateJSON: Decodable {
    let title: String
    let summary: String?
    let cueSeq: Int?
    let startMs: Int64?

    enum CodingKeys: String, CodingKey {
        case title
        case summary
        case cueSeq = "cue_seq"
        case startMs = "start_ms"
    }
}
