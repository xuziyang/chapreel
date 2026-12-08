import AppKit
import ChapReelASR
import ChapReelCore
import ChapReelJobs
import Foundation
import Observation
import UniformTypeIdentifiers

enum SubtitleExportFormat: String, CaseIterable, Identifiable {
    case srt, vtt, txt
    var id: String { rawValue }
    var label: String {
        switch self {
        case .srt: return "导出 SRT (.srt)"
        case .vtt: return "导出 VTT (.vtt)"
        case .txt: return "导出纯文本 (.txt)"
        }
    }
}

/// Manages ASR subtitle generation, cached loading, timeline sync, search filtering, editing, and export.
@MainActor
@Observable
final class SubtitleViewModel {
    var tracks: [SubtitleTrack] = []
    var activeTrack: SubtitleTrack?
    var cues: [SubtitleCue] = []
    var filteredCues: [SubtitleCue] = []
    var selectedPreset: ASRModelPreset
    var selectedLanguage: String = "auto"

    var activeCueId: Int64?
    var activeCue: SubtitleCue?
    var searchQuery: String = "" { didSet { if oldValue != searchQuery { filteredCues = timelineIndex.filter(query: searchQuery) } } }
    var searchFocusNonce: Int = 0
    var isAutoScrollEnabled: Bool = true
    var scrollToActiveNonce: Int = 0
    var isOverlaySubtitleEnabled: Bool = true
    var isTrackPickerPresented = false
    var isExportPickerPresented = false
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
    private var noticeDismissTask: Task<Void, Never>?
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
        let recommended = ASRModelPreset.recommended(forPhysicalMemoryBytes: ProcessInfo.processInfo.physicalMemory)
        self.selectedPreset = recommended
        self.runtimeStatus = ASRRuntimeStatus(
            whisperKitCLIPath: modelManager.locateWhisperKitCLI(), whisperCppPath: nil,
            ffmpegPath: FFmpegAudioExtractor.locateFFmpeg(), recommendedPreset: recommended,
            cacheDirectory: modelManager.cacheDirectory, cacheSizeBytes: 0
        )
        startObservingJobEvents()
        refreshRuntimeStatus()
    }

    func updatePlaybackPosition(ms positionMs: Int64) {
        lastPositionMs = positionMs
        let matched = timelineIndex.displayCue(atMs: positionMs)
        if matched?.id != activeCueId || matched?.text != activeCue?.text {
            activeCueId = matched?.id
            activeCue = matched
        }
    }

    func loadSubtitles(for video: VideoItem?) async {
        currentVideoId = video?.id
        lastError = nil
        dismissNotice()
        isTrackPickerPresented = false
        isExportPickerPresented = false
        cancelEditing()
        searchQuery = ""

        guard let video, let subtitleRepository else {
            tracks = []; activeTrack = nil; cues = []
            rebuildTimelineIndex()
            resetProgressState()
            return
        }

        lastPositionMs = video.lastPositionMs
        await reloadTracksAndCues(for: video.id, subtitleRepository: subtitleRepository)
        if let activeJob = (try? await jobQueue?.listJobs(videoId: video.id))?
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
        cancelEditing()
        do {
            try await subtitleRepository.setActiveTrack(videoId: track.videoId, trackId: track.id)
            AppLog.subtitles.info("Switched active subtitle track=\(track.id.uuidString) video=\(track.videoId.uuidString)")
            await reloadTracksAndCues(for: track.videoId, subtitleRepository: subtitleRepository)
        } catch {
            AppLog.subtitles.error("Failed to switch subtitle track \(track.id.uuidString): \(AppLog.truncate(error.localizedDescription))")
            showError("切换字幕轨道失败：\(error.localizedDescription)")
        }
    }

    func beginEditing(_ cue: SubtitleCue) {
        guard let cueId = cue.id else { return }
        editingCueId = cueId; editingText = cue.text; isAutoScrollEnabled = false
    }

    func cancelEditing() { editingCueId = nil; editingText = "" }

    func commitEditing() async {
        guard let cueId = editingCueId, let subtitleRepository else { cancelEditing(); return }
        let trimmed = editingText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, cues.contains(where: { $0.id == cueId }) else { cancelEditing(); return }
        let targetVideoId = currentVideoId
        do {
            try await subtitleRepository.updateCueText(cueId: cueId, text: trimmed)
            guard currentVideoId == targetVideoId, let liveIndex = cues.firstIndex(where: { $0.id == cueId }) else { cancelEditing(); return }
            cues[liveIndex].text = trimmed
            cues[liveIndex].isEdited = true
            cancelEditing()
            rebuildTimelineIndex(forceRefreshActiveCue: true)
        } catch {
            AppLog.subtitles.error("Failed to save subtitle cue edit id=\(cueId): \(AppLog.truncate(error.localizedDescription))")
            showError("保存字幕修改失败：\(error.localizedDescription)")
        }
    }

    func focusSearch() { searchFocusNonce += 1 }

    func jumpBackToActiveCue() {
        if !searchQuery.isEmpty { searchQuery = "" }
        isAutoScrollEnabled = true
        scrollToActiveNonce += 1
    }

    func generateSubtitles(for video: VideoItem, videoURL: URL, forceRegenerate: Bool = false) async {
        await runASRJob(existingJob: nil, video: video, videoURL: videoURL, forceRegenerate: forceRegenerate)
    }

    func retryJob(_ job: AIJob, video: VideoItem, videoURL: URL) async {
        await runASRJob(existingJob: job, video: video, videoURL: videoURL, forceRegenerate: true)
    }

    private func runASRJob(existingJob: AIJob?, video: VideoItem, videoURL: URL, forceRegenerate: Bool) async {
        guard let subtitleRepository, let jobQueue else { showError("数据库或任务队列未初始化。"); return }
        guard existingJob != nil || !isTranscribing else { return }
        lastError = nil; dismissNotice(); refreshRuntimeStatus()

        let (preset, language) = (selectedPreset, selectedLanguage)
        let pipeline = TranscriptionPipeline(
            audioExtractor: audioExtractor,
            asrEngine: WhisperKitCLIEngine(executablePath: runtimeStatus.whisperKitCLIPath, modelPreset: preset, modelCacheDirectory: modelManager.cacheDirectory),
            subtitleRepository: subtitleRepository
        )
        isTranscribing = true; activeJobId = existingJob?.id; activeStageLabel = existingJob == nil ? "排队中" : "重试排队中"; activeProgress = 0

        do {
            let work: JobWork = { reportProgress in
                _ = try await pipeline.run(
                    video: video, videoURL: videoURL, options: ASROptions(modelPreset: preset, languageHint: language),
                    modelLabel: "WhisperKit \(preset.rawValue)", forceRegenerate: forceRegenerate, reportProgress: reportProgress
                )
            }
            let job = if let existingJob {
                try await jobQueue.retry(jobId: existingJob.id, work: work)
            } else {
                try await jobQueue.enqueue(videoId: video.id, jobType: .asr, work: work)
            }
            AppLog.asr.info("Submitted ASR job=\(job.id.uuidString) video=\(video.id.uuidString) retry=\(existingJob != nil) preset=\(preset.rawValue)")
            activeJobId = job.id
            await awaitCompletion(of: job.id, for: video.id, subtitleRepository: subtitleRepository)
        } catch {
            AppLog.asr.error("Failed to submit ASR job for video \(video.id.uuidString): \(AppLog.truncate(error.localizedDescription))")
            resetProgressState()
            showError("\(existingJob == nil ? "创建字幕任务" : "重试")失败：\(error.localizedDescription)")
        }
    }

    func cancelActiveTranscription() async {
        guard let activeJobId else { return }
        await jobQueue?.cancel(jobId: activeJobId)
    }

    func exportSubtitles(format: SubtitleExportFormat, videoTitle: String) {
        guard !cues.isEmpty else { return }
        let panel = NSSavePanel()
        panel.title = format.label
        if let type = UTType(filenameExtension: format.rawValue) { panel.allowedContentTypes = [type] }
        panel.nameFieldStringValue = "\(videoTitle).\(format.rawValue)"
        guard panel.runModal() == .OK, let destinationURL = panel.url else { return }
        let content = switch format {
        case .srt: SRTCodec.export(cues)
        case .vtt: VTTExporter.export(cues)
        case .txt: TXTExporter.export(cues, includeTimestamps: true)
        }
        do {
            try content.write(to: destinationURL, atomically: true, encoding: .utf8)
            AppLog.subtitles.info("Exported subtitles format=\(format.rawValue) cues=\(cues.count) file=\(destinationURL.lastPathComponent)")
            showNotice("已导出字幕到 \(destinationURL.lastPathComponent)")
        } catch {
            AppLog.subtitles.error("Failed to export subtitles (\(format.rawValue)): \(AppLog.truncate(error.localizedDescription))")
            showError("导出字幕失败：\(error.localizedDescription)")
        }
    }

    func refreshRuntimeStatus() {
        let manager = modelManager
        Task.detached(priority: .utility) { [weak self] in
            let status = manager.detectRuntimes()
            await MainActor.run { self?.runtimeStatus = status }
        }
    }

    func clearModelCache() {
        do { try modelManager.clearModelCache(); refreshRuntimeStatus(); showNotice("已清理本地 Whisper 模型缓存。") }
        catch {
            AppLog.asr.error("Failed to clear Whisper model cache: \(AppLog.truncate(error.localizedDescription))")
            showError("清理缓存失败：\(error.localizedDescription)")
        }
    }

    private func reloadTracksAndCues(for videoId: UUID, subtitleRepository: any SubtitleRepository) async {
        do {
            tracks = try await subtitleRepository.fetchTracks(videoId: videoId)
            activeTrack = try await subtitleRepository.fetchActiveTrack(videoId: videoId)
            cues = if let activeTrack { try await subtitleRepository.fetchCues(trackId: activeTrack.id) } else { [] }
            rebuildTimelineIndex(forceRefreshActiveCue: true)
        } catch {
            AppLog.subtitles.error("Failed to reload subtitles for video \(videoId.uuidString): \(AppLog.truncate(error.localizedDescription))")
            showError("加载字幕失败：\(error.localizedDescription)")
        }
    }

    func reloadActiveTrackCues(for videoId: UUID) async {
        guard currentVideoId == videoId, let subtitleRepository else { return }
        await reloadTracksAndCues(for: videoId, subtitleRepository: subtitleRepository)
    }

    private func rebuildTimelineIndex(forceRefreshActiveCue: Bool = false) {
        timelineIndex = SubtitleTimelineIndex(cues: cues)
        filteredCues = timelineIndex.filter(query: searchQuery)
        if forceRefreshActiveCue {
            let matched = timelineIndex.displayCue(atMs: lastPositionMs)
            activeCueId = matched?.id; activeCue = matched
        } else {
            updatePlaybackPosition(ms: lastPositionMs)
        }
    }

    private func awaitCompletion(of jobId: UUID, for videoId: UUID, subtitleRepository: any SubtitleRepository) async {
        guard let jobQueue else { return }
        let finalStatus = await jobQueue.waitUntilFinished(jobId: jobId)
        refreshRuntimeStatus()
        if activeJobId == jobId || currentVideoId == videoId { resetProgressState() }
        guard currentVideoId == videoId else { return }
        switch finalStatus {
        case .completed:
            await reloadTracksAndCues(for: videoId, subtitleRepository: subtitleRepository)
            AppLog.asr.info("ASR job=\(jobId.uuidString) completed for video=\(videoId.uuidString) cues=\(cues.count)")
            if !cues.isEmpty { showNotice("AI 字幕就绪（共 \(cues.count) 条）") }
        case .cancelled:
            AppLog.asr.info("ASR job=\(jobId.uuidString) cancelled for video=\(videoId.uuidString)")
            showNotice("已取消字幕生成任务")
        case .failed:
            let errMsg = (try? await jobQueue.listJobs(videoId: videoId))?.first { $0.id == jobId }?.errorMessage ?? "AI 字幕生成失败"
            AppLog.asr.error("ASR job=\(jobId.uuidString) failed for video=\(videoId.uuidString): \(AppLog.truncate(errMsg))")
            showError(errMsg)
        case .queued, .running: break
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
                self.isTranscribing = event.status == .queued || event.status == .running
            }
        }
    }

    func dismissError() { lastError = nil }

    func showError(_ message: String) {
        dismissNotice()
        lastError = message
    }

    func dismissNotice() {
        noticeDismissTask?.cancel()
        noticeDismissTask = nil
        lastNotice = nil
    }

    private func showNotice(_ message: String, autoDismissAfter duration: Duration = .seconds(3.5)) {
        noticeDismissTask?.cancel()
        lastError = nil
        lastNotice = message
        noticeDismissTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.lastNotice = nil
            self?.noticeDismissTask = nil
        }
    }

    private func resetProgressState() { isTranscribing = false; activeJobId = nil; activeStageLabel = nil; activeProgress = 0 }
}
