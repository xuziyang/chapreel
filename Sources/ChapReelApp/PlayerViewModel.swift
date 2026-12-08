import ChapReelCore
import ChapReelPersistence
import ChapReelPlayer
import Foundation
import Observation

/// Coordinates `LibMPVEngine` playback state, track selection, subtitle styling, and progress persistence.
@MainActor
@Observable
final class PlayerViewModel {
    let engine: LibMPVEngine
    private let importService: MediaImportService
    private let videoRepository: (any VideoRepository)?
    private let analysisRepository: (any AnalysisRepository)?

    var playbackState = PlaybackState()
    var audioTracks: [MediaTrackInfo] = []
    var subtitleTracks: [MediaTrackInfo] = []
    var chapters: [Chapter] = []
    var currentVideo: VideoItem?

    var isScrubbing = false
    var scrubPositionMs: Int64 = 0
    var subtitleFontSize = 28.0
    var subtitleBottomOffset = 24.0
    var statusMessage: String?
    var errorMessage: String?
    var isSubtitleStylePopoverPresented = false

    var onPositionChanged: (@MainActor (Int64) -> Void)?
    var onNativeSubtitleTrackSelected: (@MainActor (Int?) -> Void)?
    var onVideoMetadataUpdated: (@MainActor (VideoItem) -> Void)?

    private var stateObserverTask: Task<Void, Never>?
    private var statusDismissTask: Task<Void, Never>?
    private var lastPersistedAt = Date.distantPast
    private var lastMetadataDurationMs: Int64 = 0
    private var lastMetadataSize: VideoDimensions?

    init(
        engine: LibMPVEngine = LibMPVEngine(), importService: MediaImportService,
        videoRepository: (any VideoRepository)?, analysisRepository: (any AnalysisRepository)?
    ) {
        self.engine = engine; self.importService = importService
        self.videoRepository = videoRepository; self.analysisRepository = analysisRepository
        stateObserverTask = Task { [weak self] in
            guard let self else { return }
            for await state in engine.stateStream {
                let moved = state.positionMs != self.playbackState.positionMs
                self.playbackState = state
                self.audioTracks = engine.audioTracks
                self.subtitleTracks = engine.subtitleTracks
                if moved { self.onPositionChanged?(state.positionMs) }
                await self.syncMetadataIfNeeded(state)
                if state.isPlaying, self.currentVideo != nil, Date().timeIntervalSince(self.lastPersistedAt) >= 5.0 {
                    await self.persistCurrentProgressNow()
                }
            }
        }
    }

    var displayedPositionMs: Int64 { isScrubbing ? scrubPositionMs : playbackState.positionMs }

    func open(video: VideoItem) async {
        await persistCurrentProgressNow()
        errorMessage = nil; dismissStatusMessage()
        guard let playableURL = importService.resolveURL(for: video) else {
            currentVideo = video; errorMessage = "找不到视频文件：\(video.filePath)。可能已被移动或删除。"; return
        }
        currentVideo = video
        lastMetadataDurationMs = video.durationMs
        lastMetadataSize = (video.width != nil && video.height != nil) ? VideoDimensions(width: video.width!, height: video.height!) : nil
        chapters = (try? await analysisRepository?.fetchChapters(videoId: video.id)) ?? []

        let resumeMs = MediaFileTypes.resumePositionMs(lastPositionMs: video.lastPositionMs, durationMs: video.durationMs)
        do {
            try await engine.load(url: playableURL, startPositionMs: resumeMs)
            if abs(video.playbackRate - 1.0) > 0.01 { await engine.setRate(video.playbackRate) }
            await updateSubtitleStyle()
            lastPersistedAt = Date()
            try? await videoRepository?.updatePlaybackProgress(videoId: video.id, positionMs: resumeMs, rate: video.playbackRate, playedAt: lastPersistedAt)
            currentVideo?.lastPositionMs = resumeMs; currentVideo?.lastPlayedAt = lastPersistedAt
            if let updated = currentVideo { onVideoMetadataUpdated?(updated) }
        } catch {
            errorMessage = "无法播放该视频：\(error.localizedDescription)"
        }
    }

    func togglePlayPause() async {
        await engine.togglePlayPause()
        if !engine.currentState.isPlaying { await persistCurrentProgressNow() }
    }

    func pause() async { if playbackState.isPlaying { await engine.pause() }; await persistCurrentProgressNow() }

    func seek(toMs positionMs: Int64) async {
        let maxDur = playbackState.durationMs
        let target = maxDur > 0 ? min(maxDur, max(0, positionMs)) : max(0, positionMs)
        await engine.seek(toMs: target)
        onPositionChanged?(target)
        await persistCurrentProgressNow()
    }

    func seekRelative(deltaMs: Int64) async { await seek(toMs: playbackState.positionMs + deltaMs) }
    func setRate(_ rate: Double) async { await engine.setRate(rate); await persistCurrentProgressNow() }
    func stepRate(delta: Double) async { await setRate(min(4.0, max(0.25, ((playbackState.playbackRate + delta) * 100).rounded() / 100))) }
    func setVolume(_ volume: Double) async { await engine.setVolume(volume) }
    func toggleMute() async { await engine.setMuted(!playbackState.isMuted) }
    func selectAudioTrack(id: Int) async { await engine.selectAudioTrack(id: id); audioTracks = engine.audioTracks }
    func selectSubtitleTrack(id: Int?) async { await engine.selectSubtitleTrack(id: id); subtitleTracks = engine.subtitleTracks; onNativeSubtitleTrackSelected?(id) }

    func loadExternalSubtitle(url: URL) async {
        do { try await engine.addExternalSubtitle(url: url); subtitleTracks = engine.subtitleTracks; showStatusMessage("已加载字幕：\(url.lastPathComponent)") }
        catch { errorMessage = "加载字幕失败：\(error.localizedDescription)" }
    }

    func dismissErrorMessage() { errorMessage = nil }

    func dismissStatusMessage() {
        statusDismissTask?.cancel()
        statusDismissTask = nil
        statusMessage = nil
    }

    private func showStatusMessage(_ message: String, autoDismissAfter duration: Duration = .seconds(3.5)) {
        statusDismissTask?.cancel()
        statusMessage = message
        statusDismissTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.statusMessage = nil
            self?.statusDismissTask = nil
        }
    }

    func updateSubtitleStyle() async { await engine.applySubtitleStyle(fontSize: subtitleFontSize, bottomOffset: subtitleBottomOffset) }

    func stop() async {
        await persistCurrentProgressNow(); await engine.stop()
        errorMessage = nil
        dismissStatusMessage()
        currentVideo = nil; chapters = []; audioTracks = []; subtitleTracks = []
    }

    func persistCurrentProgressNow() async {
        guard let currentVideo, let videoRepository else { return }
        let (pos, rate, now) = (playbackState.positionMs, playbackState.playbackRate, Date())
        lastPersistedAt = now
        try? await videoRepository.updatePlaybackProgress(videoId: currentVideo.id, positionMs: pos, rate: rate, playedAt: now)
        self.currentVideo?.lastPositionMs = pos; self.currentVideo?.playbackRate = rate; self.currentVideo?.lastPlayedAt = now
        if let updated = self.currentVideo { onVideoMetadataUpdated?(updated) }
    }

    func persistProgressSynchronously() {
        guard let currentVideo, let grdbRepo = videoRepository as? GRDBVideoRepository else { return }
        try? grdbRepo.updatePlaybackProgressSync(videoId: currentVideo.id, positionMs: playbackState.positionMs, rate: playbackState.playbackRate, playedAt: Date())
    }

    private func syncMetadataIfNeeded(_ state: PlaybackState) async {
        guard var video = currentVideo, let videoRepository else { return }
        var changed = false
        if state.durationMs > 0 && state.durationMs != lastMetadataDurationMs {
            video.durationMs = state.durationMs; lastMetadataDurationMs = state.durationMs; changed = true
        }
        if let size = state.videoSize, size.width > 0, size.height > 0, size != lastMetadataSize {
            video.width = size.width; video.height = size.height; lastMetadataSize = size; changed = true
        }
        if changed { currentVideo = video; onVideoMetadataUpdated?(video); try? await videoRepository.upsert(video) }
    }
}
