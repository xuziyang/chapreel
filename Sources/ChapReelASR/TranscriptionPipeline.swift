import ChapReelCore
import Foundation

/// Output produced by running `TranscriptionPipeline`.
public struct TranscriptionResult: Sendable {
    public let track: SubtitleTrack
    public let cues: [SubtitleCue]
    public let fromCache: Bool

    public init(track: SubtitleTrack, cues: [SubtitleCue], fromCache: Bool) {
        self.track = track
        self.cues = cues
        self.fromCache = fromCache
    }
}

private actor MonotonicProgressReporter {
    private var maxProgress: Double = 0
    private var finished = false
    private let sink: @Sendable (String, Double) async -> Void

    init(sink: @escaping @Sendable (String, Double) async -> Void) {
        self.sink = sink
    }

    func report(_ stage: String, _ progress: Double, final: Bool = false) async {
        guard !finished else { return }
        let clamped = progress.isFinite ? min(1.0, max(0.0, progress)) : maxProgress
        let next = max(maxProgress, clamped)
        maxProgress = next
        if final { finished = true }
        await sink(stage, next)
    }
}

/// Orchestrates cache lookup, FFmpeg 16kHz audio extraction, local ASR transcription,
/// temporary audio cleanup, and SQLite persistence.
public final class TranscriptionPipeline: Sendable {
    private let audioExtractor: any AudioExtracting
    private let asrEngine: any ASREngine
    private let subtitleRepository: any SubtitleRepository
    private let tempDirectory: URL

    public init(
        audioExtractor: any AudioExtracting,
        asrEngine: any ASREngine,
        subtitleRepository: any SubtitleRepository,
        tempDirectory: URL? = nil
    ) {
        self.audioExtractor = audioExtractor
        self.asrEngine = asrEngine
        self.subtitleRepository = subtitleRepository
        self.tempDirectory = tempDirectory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("ChapReelAudioTemp", isDirectory: true)
    }

    public func run(
        video: VideoItem,
        videoURL: URL,
        options: ASROptions,
        modelLabel: String,
        forceRegenerate: Bool = false,
        reportProgress: @escaping @Sendable (String, Double) async -> Void
    ) async throws -> TranscriptionResult {
        let totalStart = ContinuousClock.now
        let normalizedLanguage = Self.normalizeLanguage(options.languageHint)
        let reporter = MonotonicProgressReporter(sink: reportProgress)
        AppLog.asr.info("Starting ASR pipeline video=\(video.id.uuidString) preset=\(options.modelPreset.rawValue) lang=\(normalizedLanguage ?? "auto") force=\(forceRegenerate)")

        // 1. Reuse cached AI subtitle track matching language and model preset.
        if !forceRegenerate {
            let existingTracks = try await subtitleRepository.fetchTracks(videoId: video.id)
            if let cachedTrack = existingTracks.first(where: { track in
                guard track.sourceType == .aiASR else { return false }
                if let modelName = track.modelName, modelName != options.modelPreset.rawValue { return false }
                if let normalizedLanguage { return track.language.lowercased() == normalizedLanguage.lowercased() }
                return true
            }) {
                let cachedCues = try await subtitleRepository.fetchCues(trackId: cachedTrack.id)
                if !cachedCues.isEmpty {
                    AppLog.asr.info("ASR cache hit video=\(video.id.uuidString) cues=\(cachedCues.count)")
                    await reporter.report("命中本地字幕缓存", 1.0, final: true)
                    return TranscriptionResult(track: cachedTrack, cues: cachedCues, fromCache: true)
                }
            }
        }

        try Task.checkCancellation()

        // 2. Extract 16kHz mono PCM WAV from video container.
        try? FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        let wavURL = tempDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: wavURL) }

        let extractStart = ContinuousClock.now
        await reporter.report("提取音频", 0.02)
        try await audioExtractor.extractAudioToWAV(videoURL: videoURL, durationMs: video.durationMs, outputURL: wavURL) { fraction in
            let scaled = 0.02 + min(1.0, max(0.0, fraction)) * 0.13
            Task { await reporter.report("提取音频", scaled) }
        }
        AppLog.asr.info("Extracted audio WAV for video=\(video.id.uuidString) in \(AppLog.elapsedMs(since: extractStart))ms")

        try Task.checkCancellation()

        // 3. Run local ASR inference.
        let asrStart = ContinuousClock.now
        await reporter.report("本地语音识别", 0.15)
        let drafts = try await asrEngine.transcribe(audioURL: wavURL, language: normalizedLanguage) { fraction, stage in
            let scaled = 0.15 + min(1.0, max(0.0, fraction)) * 0.77
            let label = stage.isEmpty ? "本地语音识别" : stage
            Task { await reporter.report(label, scaled) }
        }
        AppLog.asr.info("ASR inference completed video=\(video.id.uuidString) cues=\(drafts.count) elapsedMs=\(AppLog.elapsedMs(since: asrStart))")

        try Task.checkCancellation()

        // 4. Persist generated track and cues transactionally.
        await reporter.report("保存字幕", 0.94)
        let trackId = UUID()
        let track = SubtitleTrack(
            id: trackId,
            videoId: video.id,
            sourceType: .aiASR,
            language: normalizedLanguage ?? "auto",
            label: modelLabel,
            modelName: options.modelPreset.rawValue,
            isActive: true
        )
        let cues = drafts.enumerated().map { idx, draft in
            SubtitleCue(trackId: trackId, seq: idx + 1, startMs: draft.startMs, endMs: draft.endMs, text: draft.text)
        }
        try await subtitleRepository.saveTrack(track, cues: cues)
        let persistedCues = try await subtitleRepository.fetchCues(trackId: trackId)
        await reporter.report("已完成", 1.0, final: true)
        AppLog.asr.info("Saved ASR track=\(trackId.uuidString) video=\(video.id.uuidString) cues=\(persistedCues.count) totalMs=\(AppLog.elapsedMs(since: totalStart))")

        return TranscriptionResult(track: track, cues: persistedCues, fromCache: false)
    }

    private static func normalizeLanguage(_ languageHint: String?) -> String? {
        guard let trimmed = languageHint?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty, trimmed.lowercased() != "auto"
        else { return nil }
        return trimmed
    }
}
