import ChapReelCore
import ChapReelPlayer
import Foundation
import Observation

/// Coordinates `LibMPVEngine` playback state, track selection, subtitle styling,
/// and periodic persistence of playback progress.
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

    var isScrubbing: Bool = false
    var scrubPositionMs: Int64 = 0
    var subtitleFontSize: Double = 28.0
    var subtitleBottomOffset: Double = 24.0
    var statusMessage: String?
    var errorMessage: String?
    var isSubtitleStylePopoverPresented: Bool = false

    var onPositionChanged: (@MainActor (Int64) -> Void)?
    var onNativeSubtitleTrackSelected: (@MainActor (Int?) -> Void)?

    private var stateObserverTask: Task<Void, Never>?
    private var lastPersistedAt: Date = .distantPast
    private var lastMetadataDurationMs: Int64 = 0
    private var lastMetadataSize: VideoDimensions?

    init(
        engine: LibMPVEngine = LibMPVEngine(),
        importService: MediaImportService,
        videoRepository: (any VideoRepository)?,
        analysisRepository: (any AnalysisRepository)?
    ) {
        self.engine = engine
        self.importService = importService
        self.videoRepository = videoRepository
        self.analysisRepository = analysisRepository
        startObservingEngine()
    }

    var displayedPositionMs: Int64 {
        isScrubbing ? scrubPositionMs : playbackState.positionMs
    }

    func open(video: VideoItem) async {
        await persistCurrentProgressNow()
        errorMessage = nil
        statusMessage = nil

        guard let playableURL = importService.resolveURL(for: video) else {
            currentVideo = video
            errorMessage = "找不到视频文件：\(video.filePath)。可能已被移动或删除。"
            return
        }

        currentVideo = video
        lastMetadataDurationMs = video.durationMs
        if let w = video.width, let h = video.height {
            lastMetadataSize = VideoDimensions(width: w, height: h)
        } else {
            lastMetadataSize = nil
        }

        if let analysisRepository {
            chapters = (try? await analysisRepository.fetchChapters(videoId: video.id)) ?? []
        } else {
            chapters = []
        }

        let resumeMs = MediaFileTypes.resumePositionMs(
            lastPositionMs: video.lastPositionMs,
            durationMs: video.durationMs
        )

        do {
            try await engine.load(url: playableURL, startPositionMs: resumeMs)
            if abs(video.playbackRate - 1.0) > 0.01 {
                await engine.setRate(video.playbackRate)
            }
            await engine.applySubtitleStyle(
                fontSize: subtitleFontSize,
                bottomOffset: subtitleBottomOffset
            )
            lastPersistedAt = Date()
            try? await videoRepository?.updatePlaybackProgress(
                videoId: video.id,
                positionMs: resumeMs,
                rate: video.playbackRate,
                playedAt: lastPersistedAt
            )
        } catch {
            errorMessage = "无法播放该视频：\(error.localizedDescription)"
        }
    }

    func togglePlayPause() async {
        await engine.togglePlayPause()
        if !engine.currentState.isPlaying {
            await persistCurrentProgressNow()
        }
    }

    func seek(toMs positionMs: Int64) async {
        let maxDuration = playbackState.durationMs
        let target = maxDuration > 0 ? min(maxDuration, max(0, positionMs)) : max(0, positionMs)
        await engine.seek(toMs: target)
        onPositionChanged?(target)
        await persistCurrentProgressNow()
    }

    func seekRelative(deltaMs: Int64) async {
        await seek(toMs: playbackState.positionMs + deltaMs)
    }

    func setRate(_ rate: Double) async {
        await engine.setRate(rate)
        await persistCurrentProgressNow()
    }

    func stepRate(delta: Double) async {
        let next = (playbackState.playbackRate + delta).rounded(toPlaces: 2)
        await setRate(min(4.0, max(0.25, next)))
    }

    func setVolume(_ volume: Double) async {
        await engine.setVolume(volume)
    }

    func toggleMute() async {
        await engine.setMuted(!playbackState.isMuted)
    }

    func selectAudioTrack(id: Int) async {
        await engine.selectAudioTrack(id: id)
        audioTracks = engine.audioTracks
    }

    func selectSubtitleTrack(id: Int?) async {
        await engine.selectSubtitleTrack(id: id)
        subtitleTracks = engine.subtitleTracks
        onNativeSubtitleTrackSelected?(id)
    }

    func loadExternalSubtitle(url: URL) async {
        do {
            try await engine.addExternalSubtitle(url: url)
            subtitleTracks = engine.subtitleTracks
            statusMessage = "已加载字幕：\(url.lastPathComponent)"
        } catch {
            errorMessage = "加载字幕失败：\(error.localizedDescription)"
        }
    }

    func updateSubtitleStyle() async {
        await engine.applySubtitleStyle(
            fontSize: subtitleFontSize,
            bottomOffset: subtitleBottomOffset
        )
    }

    func stop() async {
        await persistCurrentProgressNow()
        await engine.stop()
        currentVideo = nil
        chapters = []
        audioTracks = []
        subtitleTracks = []
    }

    func persistCurrentProgressNow() async {
        guard let currentVideo, let videoRepository else { return }
        let position = playbackState.positionMs
        let rate = playbackState.playbackRate
        lastPersistedAt = Date()
        try? await videoRepository.updatePlaybackProgress(
            videoId: currentVideo.id,
            positionMs: position,
            rate: rate,
            playedAt: lastPersistedAt
        )
        self.currentVideo?.lastPositionMs = position
        self.currentVideo?.playbackRate = rate
        self.currentVideo?.lastPlayedAt = lastPersistedAt
    }

    private func startObservingEngine() {
        stateObserverTask = Task { [weak self] in
            guard let self else { return }
            for await state in engine.stateStream {
                let positionChanged = state.positionMs != self.playbackState.positionMs
                self.playbackState = state
                self.audioTracks = engine.audioTracks
                self.subtitleTracks = engine.subtitleTracks
                if positionChanged {
                    self.onPositionChanged?(state.positionMs)
                }
                await self.syncMetadataIfNeeded(state)
                await self.persistProgressPeriodicallyIfNeeded(state)
            }
        }
    }

    private func syncMetadataIfNeeded(_ state: PlaybackState) async {
        guard var video = currentVideo, let videoRepository else { return }
        var changed = false

        if state.durationMs > 0 && state.durationMs != lastMetadataDurationMs {
            video.durationMs = state.durationMs
            lastMetadataDurationMs = state.durationMs
            changed = true
        }
        if let size = state.videoSize, size.width > 0, size.height > 0, size != lastMetadataSize {
            video.width = size.width
            video.height = size.height
            lastMetadataSize = size
            changed = true
        }

        if changed {
            currentVideo = video
            try? await videoRepository.upsert(video)
        }
    }

    private func persistProgressPeriodicallyIfNeeded(_ state: PlaybackState) async {
        guard state.isPlaying, currentVideo != nil else { return }
        let now = Date()
        if now.timeIntervalSince(lastPersistedAt) >= 5.0 {
            await persistCurrentProgressNow()
        }
    }
}

private extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let divisor = pow(10.0, Double(places))
        return (self * divisor).rounded() / divisor
    }
}
