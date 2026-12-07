import AppKit
import ChapReelASR
import ChapReelCore
import ChapReelJobs
import Foundation
import Observation
import UniformTypeIdentifiers

enum SubtitleExportFormat: String, CaseIterable, Identifiable {
    case srt
    case vtt
    case txt

    var id: String { rawValue }

    var label: String {
        switch self {
        case .srt: return "导出 SRT (.srt)"
        case .vtt: return "导出 VTT (.vtt)"
        case .txt: return "导出纯文本 (.txt)"
        }
    }
}

/// Manages local ASR subtitle generation, cached subtitle loading, real-time
/// timeline synchronization, keyword filtering, inline cue editing, and export.
@MainActor
@Observable
final class SubtitleViewModel {
    var tracks: [SubtitleTrack] = []
    var activeTrack: SubtitleTrack?
    var cues: [SubtitleCue] = []
    var selectedPreset: ASRModelPreset
    var selectedLanguage: String = "auto"

    var activeCueId: Int64?
    var activeCue: SubtitleCue?
    var searchQuery: String = ""
    var searchFocusNonce: Int = 0
    var isAutoScrollEnabled: Bool = true
    var scrollToActiveNonce: Int = 0
    var isOverlaySubtitleEnabled: Bool = true
    var editingCueId: Int64?
    var editingText: String = ""

    var isTranscribing: Bool = false
    var activeJobId: UUID?
    var activeStageLabel: String?
    var activeProgress: Double = 0
    var lastError: String?
    var lastNotice: String?
    var runtimeStatus: ASRRuntimeStatus
    var isSettingsSheetPresented: Bool = false

    private let subtitleRepository: (any SubtitleRepository)?
    private let jobQueue: JobQueue?
    private let modelManager: ASRModelManager
    private let audioExtractor: FFmpegAudioExtractor
    private var currentVideoId: UUID?
    private var eventStreamTask: Task<Void, Never>?
    private var timelineIndex = SubtitleTimelineIndex(cues: [])
    private var lastPositionMs: Int64 = 0

    init(
        subtitleRepository: (any SubtitleRepository)?,
        jobQueue: JobQueue?,
        modelManager: ASRModelManager = ASRModelManager(),
        audioExtractor: FFmpegAudioExtractor = FFmpegAudioExtractor()
    ) {
        self.subtitleRepository = subtitleRepository
        self.jobQueue = jobQueue
        self.modelManager = modelManager
        self.audioExtractor = audioExtractor
        let status = modelManager.detectRuntimes()
        self.runtimeStatus = status
        self.selectedPreset = status.recommendedPreset
        startObservingJobEvents()
    }

    var filteredCues: [SubtitleCue] {
        timelineIndex.filter(query: searchQuery)
    }

    func updatePlaybackPosition(ms positionMs: Int64) {
        lastPositionMs = positionMs
        let matched = timelineIndex.activeCue(atMs: positionMs)
        if matched?.id != activeCueId || matched?.text != activeCue?.text {
            activeCueId = matched?.id
            activeCue = matched
        }
    }

    func loadSubtitles(for video: VideoItem?) async {
        currentVideoId = video?.id
        lastError = nil
        lastNotice = nil
        editingCueId = nil
        editingText = ""
        searchQuery = ""

        guard let video, let subtitleRepository else {
            tracks = []
            activeTrack = nil
            cues = []
            rebuildTimelineIndex()
            resetProgressState()
            return
        }

        lastPositionMs = video.lastPositionMs
        await reloadTracksAndCues(for: video.id, subtitleRepository: subtitleRepository)

        if let jobQueue,
           let activeJob = (try? await jobQueue.listJobs(videoId: video.id))?
               .first(where: { $0.jobType == .asr && ($0.status == .queued || $0.status == .running) }) {
            activeJobId = activeJob.id
            activeStageLabel = activeJob.stageLabel
            activeProgress = activeJob.progress
            isTranscribing = true
        } else {
            resetProgressState()
        }
    }

    func selectTrack(_ track: SubtitleTrack) async {
        guard let subtitleRepository else { return }
        editingCueId = nil
        editingText = ""
        do {
            try await subtitleRepository.setActiveTrack(videoId: track.videoId, trackId: track.id)
            await reloadTracksAndCues(for: track.videoId, subtitleRepository: subtitleRepository)
        } catch {
            lastError = "切换字幕轨道失败：\(error.localizedDescription)"
        }
    }

    func importExternalSRT(url: URL, for video: VideoItem) async {
        guard let subtitleRepository else { return }
        do {
            let rawContent = try String(contentsOf: url, encoding: .utf8)
            let trackId = UUID()
            let parsedCues = try SRTCodec.parse(rawContent, trackId: trackId)
            let track = SubtitleTrack(
                id: trackId,
                videoId: video.id,
                sourceType: .external,
                language: "ext",
                label: url.lastPathComponent,
                isActive: true
            )
            try await subtitleRepository.saveTrack(track, cues: parsedCues)
            await reloadTracksAndCues(for: video.id, subtitleRepository: subtitleRepository)
            lastNotice = "已导入并同步外部字幕：\(url.lastPathComponent)（\(cues.count) 条）"
        } catch {
            lastError = "导入外部 SRT 失败：\(error.localizedDescription)"
        }
    }

    func beginEditing(_ cue: SubtitleCue) {
        guard let cueId = cue.id else { return }
        editingCueId = cueId
        editingText = cue.text
        isAutoScrollEnabled = false
    }

    func cancelEditing() {
        editingCueId = nil
        editingText = ""
    }

    func commitEditing() async {
        guard let cueId = editingCueId, let subtitleRepository else {
            cancelEditing()
            return
        }
        let trimmed = editingText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            cancelEditing()
            return
        }

        guard let index = cues.firstIndex(where: { $0.id == cueId }) else {
            cancelEditing()
            return
        }
        let translated = cues[index].translatedText

        do {
            try await subtitleRepository.updateCueText(
                cueId: cueId,
                text: trimmed,
                translatedText: translated
            )
            cues[index].text = trimmed
            cues[index].isEdited = true
            editingCueId = nil
            editingText = ""
            rebuildTimelineIndex(forceRefreshActiveCue: true)
        } catch {
            lastError = "保存字幕修改失败：\(error.localizedDescription)"
        }
    }

    func focusSearch() {
        searchFocusNonce += 1
    }

    func jumpBackToActiveCue() {
        if !searchQuery.isEmpty {
            searchQuery = ""
        }
        isAutoScrollEnabled = true
        scrollToActiveNonce += 1
    }

    func generateSubtitles(
        for video: VideoItem,
        videoURL: URL,
        forceRegenerate: Bool = false
    ) async {
        guard let subtitleRepository, let jobQueue else {
            lastError = "数据库或任务队列未初始化。"
            return
        }
        guard !isTranscribing else { return }

        lastError = nil
        lastNotice = nil
        refreshRuntimeStatus()

        let preset = selectedPreset
        let language = selectedLanguage
        let modelLabel = "WhisperKit \(preset.rawValue)"
        let pipeline = makePipeline(preset: preset)

        isTranscribing = true
        activeStageLabel = "排队中"
        activeProgress = 0.0

        do {
            let job = try await jobQueue.enqueue(
                videoId: video.id,
                jobType: .asr
            ) { reportProgress in
                _ = try await pipeline.run(
                    video: video,
                    videoURL: videoURL,
                    options: ASROptions(modelPreset: preset, languageHint: language),
                    modelLabel: modelLabel,
                    forceRegenerate: forceRegenerate,
                    reportProgress: reportProgress
                )
            }
            activeJobId = job.id
            await awaitCompletion(of: job.id, for: video.id, subtitleRepository: subtitleRepository)
        } catch {
            isTranscribing = false
            lastError = "创建字幕任务失败：\(error.localizedDescription)"
        }
    }

    func retryJob(_ job: AIJob, video: VideoItem, videoURL: URL) async {
        guard let subtitleRepository, let jobQueue else { return }
        lastError = nil
        lastNotice = nil
        refreshRuntimeStatus()

        let preset = selectedPreset
        let language = selectedLanguage
        let modelLabel = "WhisperKit \(preset.rawValue)"
        let pipeline = makePipeline(preset: preset)

        isTranscribing = true
        activeJobId = job.id
        activeStageLabel = "重试排队中"
        activeProgress = 0.0

        do {
            _ = try await jobQueue.retry(jobId: job.id) { reportProgress in
                _ = try await pipeline.run(
                    video: video,
                    videoURL: videoURL,
                    options: ASROptions(modelPreset: preset, languageHint: language),
                    modelLabel: modelLabel,
                    forceRegenerate: true,
                    reportProgress: reportProgress
                )
            }
            await awaitCompletion(of: job.id, for: video.id, subtitleRepository: subtitleRepository)
        } catch {
            isTranscribing = false
            lastError = "重试失败：\(error.localizedDescription)"
        }
    }

    func cancelActiveTranscription() async {
        guard let jobQueue, let activeJobId else { return }
        await jobQueue.cancel(jobId: activeJobId)
    }

    func exportSubtitles(format: SubtitleExportFormat, videoTitle: String) {
        guard !cues.isEmpty else { return }

        let panel = NSSavePanel()
        panel.title = format.label
        panel.nameFieldStringValue = "\(videoTitle).\(format.rawValue)"
        if let ut = UTType(filenameExtension: format.rawValue) {
            panel.allowedContentTypes = [ut]
        }

        guard panel.runModal() == .OK, let destinationURL = panel.url else {
            return
        }

        let content: String
        switch format {
        case .srt:
            content = SRTCodec.export(cues)
        case .vtt:
            content = VTTExporter.export(cues)
        case .txt:
            content = TXTExporter.export(cues, includeTimestamps: true)
        }

        do {
            try content.write(to: destinationURL, atomically: true, encoding: .utf8)
            lastNotice = "已导出字幕到 \(destinationURL.lastPathComponent)"
        } catch {
            lastError = "导出字幕失败：\(error.localizedDescription)"
        }
    }

    func refreshRuntimeStatus() {
        runtimeStatus = modelManager.detectRuntimes()
    }

    func clearModelCache() {
        do {
            try modelManager.clearModelCache()
            refreshRuntimeStatus()
            lastNotice = "已清理本地 Whisper 模型缓存。"
        } catch {
            lastError = "清理缓存失败：\(error.localizedDescription)"
        }
    }

    private func reloadTracksAndCues(
        for videoId: UUID,
        subtitleRepository: any SubtitleRepository
    ) async {
        do {
            tracks = try await subtitleRepository.fetchTracks(videoId: videoId)
            activeTrack = try await subtitleRepository.fetchActiveTrack(videoId: videoId)
            if let activeTrack {
                cues = try await subtitleRepository.fetchCues(trackId: activeTrack.id)
            } else {
                cues = []
            }
            rebuildTimelineIndex(forceRefreshActiveCue: true)
        } catch {
            lastError = "加载字幕失败：\(error.localizedDescription)"
        }
    }

    private func rebuildTimelineIndex(forceRefreshActiveCue: Bool = false) {
        timelineIndex = SubtitleTimelineIndex(cues: cues)
        if forceRefreshActiveCue {
            let matched = timelineIndex.activeCue(atMs: lastPositionMs)
            activeCueId = matched?.id
            activeCue = matched
        } else {
            updatePlaybackPosition(ms: lastPositionMs)
        }
    }

    private func makePipeline(preset: ASRModelPreset) -> TranscriptionPipeline {
        let engine = WhisperKitCLIEngine(
            executablePath: runtimeStatus.whisperKitCLIPath,
            modelPreset: preset,
            modelCacheDirectory: modelManager.cacheDirectory
        )
        return TranscriptionPipeline(
            audioExtractor: audioExtractor,
            asrEngine: engine,
            subtitleRepository: subtitleRepository!
        )
    }

    private func awaitCompletion(
        of jobId: UUID,
        for videoId: UUID,
        subtitleRepository: any SubtitleRepository
    ) async {
        guard let jobQueue else { return }
        let finalStatus = await jobQueue.waitUntilFinished(jobId: jobId)
        refreshRuntimeStatus()

        guard currentVideoId == videoId else { return }
        isTranscribing = false
        activeJobId = nil

        switch finalStatus {
        case .completed:
            await reloadTracksAndCues(for: videoId, subtitleRepository: subtitleRepository)
            if !cues.isEmpty {
                lastNotice = "AI 字幕就绪（共 \(cues.count) 条）"
            }
        case .cancelled:
            lastNotice = "已取消字幕生成任务"
        case .failed:
            if let job = (try? await jobQueue.listJobs(videoId: videoId))?.first(where: { $0.id == jobId }) {
                lastError = job.errorMessage ?? "AI 字幕生成失败"
            } else {
                lastError = "AI 字幕生成失败"
            }
        case .queued, .running:
            break
        }
    }

    private func startObservingJobEvents() {
        guard let jobQueue else { return }
        eventStreamTask = Task { [weak self] in
            let stream = await jobQueue.makeEventStream()
            for await event in stream {
                guard let self, self.activeJobId == event.jobId else { continue }
                self.activeStageLabel = event.stageLabel
                self.activeProgress = event.progress
                switch event.status {
                case .queued, .running:
                    self.isTranscribing = true
                case .completed, .failed, .cancelled:
                    self.isTranscribing = false
                }
            }
        }
    }

    private func resetProgressState() {
        isTranscribing = false
        activeJobId = nil
        activeStageLabel = nil
        activeProgress = 0
    }
}
