import AppKit
import ChapReelASR
import ChapReelCore
import ChapReelJobs
import ChapReelPersistence
import ChapReelPlayer
import Foundation
import Observation
import UniformTypeIdentifiers

/// Right-hand AI inspector tabs.
enum InspectorTab: String, CaseIterable, Identifiable {
    case subtitles
    case summary
    case chapters

    var id: String { rawValue }

    var title: String {
        switch self {
        case .subtitles:
            return "字幕"
        case .summary:
            return "总结"
        case .chapters:
            return "章节"
        }
    }
}

/// Supported window appearance preferences.
enum AppAppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }
}

/// Top-level observable application state for the ChapReel window.
@MainActor
@Observable
final class AppState {
    private static let appearanceDefaultsKey = "chapreel.ui.appearanceMode"

    var isLeftSidebarVisible: Bool = true
    var isRightInspectorVisible: Bool = true
    var selectedInspectorTab: InspectorTab = .subtitles
    var appearanceMode: AppAppearanceMode
    var isFloatingMiniPlayer: Bool = false
    var playlist: [VideoItem] = []
    var recentVideos: [VideoItem] = []
    var selectedVideo: VideoItem?
    var databaseError: String?

    var playerViewModel: PlayerViewModel
    var subtitleViewModel: SubtitleViewModel
    var analysisViewModel: AnalysisViewModel
    var jobHUDViewModel: JobHUDViewModel
    var selectedSettingsTab: AppSettingsTab = .asr

    private let videoRepository: (any VideoRepository)?
    private let importService: MediaImportService?
    private let jobQueue: JobQueue?
    private let userDefaults: UserDefaults
    private let shortcutMonitor = KeyboardShortcutMonitor()

    private var savedLeftSidebarVisible: Bool = true
    private var savedRightInspectorVisible: Bool = true
    private var savedWindowFrame: NSRect?

    init(database: AppDatabase? = nil, userDefaults: UserDefaults = .standard) {
        let vRepo = database.map { GRDBVideoRepository(database: $0) }
        let sRepo = database.map { GRDBSubtitleRepository(database: $0) }
        let aRepo = database.map { GRDBAnalysisRepository(database: $0) }
        let jRepo = database.map { GRDBJobRepository(database: $0) }
        let queue = jRepo.map { JobQueue(jobRepository: $0) }

        let fallbackImport = MediaImportService(
            videoRepository: vRepo ?? EmptyVideoRepository()
        )
        self.videoRepository = vRepo
        self.importService = fallbackImport
        self.jobQueue = queue
        self.userDefaults = userDefaults
        if let rawAppearance = userDefaults.string(forKey: Self.appearanceDefaultsKey),
           let loadedAppearance = AppAppearanceMode(rawValue: rawAppearance) {
            self.appearanceMode = loadedAppearance
        } else {
            self.appearanceMode = .system
        }
        self.playerViewModel = PlayerViewModel(
            engine: LibMPVEngine(renderMode: .embedded),
            importService: fallbackImport,
            videoRepository: vRepo,
            analysisRepository: aRepo
        )
        self.subtitleViewModel = SubtitleViewModel(
            subtitleRepository: sRepo,
            jobQueue: queue
        )
        self.analysisViewModel = AnalysisViewModel(
            analysisRepository: aRepo,
            jobQueue: queue
        )
        self.jobHUDViewModel = JobHUDViewModel(
            jobQueue: queue,
            jobRepository: jRepo
        )
        wireTimelineAndChapters()
        startKeyboardShortcuts()
    }

    static func makeDefault() -> AppState {
        do {
            let appSupport = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first!
            let dbPath = appSupport
                .appendingPathComponent("ChapReel", isDirectory: true)
                .appendingPathComponent("chapreel.sqlite")
                .path
            let database = try AppDatabase.onDisk(at: dbPath)
            return AppState(database: database)
        } catch {
            let state = AppState(database: nil)
            state.databaseError = error.localizedDescription
            return state
        }
    }

    func bootstrap() async {
        try? await jobQueue?.recoverInterruptedJobs()
        await jobHUDViewModel.loadInitialJobs()
        await loadRecentVideos()
    }

    func loadRecentVideos() async {
        guard let videoRepository else { return }
        do {
            recentVideos = try await videoRepository.listRecent(limit: 50)
        } catch {
            databaseError = error.localizedDescription
        }
    }

    func toggleLeftSidebar() {
        isLeftSidebarVisible.toggle()
    }

    func toggleRightInspector() {
        isRightInspectorVisible.toggle()
    }

    func toggleFullscreen() {
        NSApp.keyWindow?.toggleFullScreen(nil)
    }

    func setAppearanceMode(_ mode: AppAppearanceMode) {
        appearanceMode = mode
        userDefaults.set(mode.rawValue, forKey: Self.appearanceDefaultsKey)
    }

    func toggleFloatingMiniPlayer() {
        let window = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible })

        if !isFloatingMiniPlayer {
            savedLeftSidebarVisible = isLeftSidebarVisible
            savedRightInspectorVisible = isRightInspectorVisible
            savedWindowFrame = window?.frame

            isFloatingMiniPlayer = true
            isLeftSidebarVisible = false
            isRightInspectorVisible = false

            if let window {
                if window.styleMask.contains(.fullScreen) {
                    window.toggleFullScreen(nil)
                }
                window.level = .floating
                window.collectionBehavior.insert(.canJoinAllSpaces)

                if let visibleFrame = (window.screen ?? NSScreen.main)?.visibleFrame {
                    let targetWidth: CGFloat = min(480, visibleFrame.width - 48)
                    let targetHeight: CGFloat = min(305, visibleFrame.height - 48)
                    let originX = visibleFrame.maxX - targetWidth - 24
                    let originY = visibleFrame.minY + 24
                    let targetFrame = NSRect(x: originX, y: originY, width: targetWidth, height: targetHeight)
                    window.setFrame(targetFrame, display: true, animate: true)
                }
            }
        } else {
            isFloatingMiniPlayer = false
            isLeftSidebarVisible = savedLeftSidebarVisible
            isRightInspectorVisible = savedRightInspectorVisible

            if let window {
                window.level = .normal
                window.collectionBehavior.remove(.canJoinAllSpaces)
                if let savedWindowFrame {
                    window.setFrame(savedWindowFrame, display: true, animate: true)
                }
            }
        }
    }

    func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.title = "选择视频文件或文件夹"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie, .avi, .video, .folder]

        if panel.runModal() == .OK {
            let urls = panel.urls
            Task {
                await importFilesAndFolders(urls: urls)
            }
        }
    }

    func presentSubtitleOpenPanel() {
        let panel = NSOpenPanel()
        panel.title = "加载外部字幕文件"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        var types: [UTType] = []
        for ext in MediaFileTypes.subtitleExtensions {
            if let ut = UTType(filenameExtension: ext) {
                types.append(ut)
            }
        }
        panel.allowedContentTypes = types.isEmpty ? [.plainText] : types

        if panel.runModal() == .OK, let url = panel.url {
            Task {
                await handleExternalSubtitleSelection(url: url)
            }
        }
    }

    func toggleOverlaySubtitles() {
        subtitleViewModel.isOverlaySubtitleEnabled.toggle()
        if subtitleViewModel.isOverlaySubtitleEnabled {
            Task {
                await playerViewModel.selectSubtitleTrack(id: nil)
            }
        }
    }

    func focusSubtitleSearch() {
        if !isRightInspectorVisible {
            isRightInspectorVisible = true
        }
        selectedInspectorTab = .subtitles
        subtitleViewModel.focusSearch()
    }

    func importFilesAndFolders(urls: [URL]) async {
        guard !urls.isEmpty else { return }

        let subtitleURLs = urls.filter { MediaFileTypes.isSubtitleFile($0) }
        let mediaOrDirURLs = urls.filter { !MediaFileTypes.isSubtitleFile($0) }

        if mediaOrDirURLs.isEmpty, let firstSub = subtitleURLs.first {
            await handleExternalSubtitleSelection(url: firstSub)
            return
        }

        guard let importService else { return }
        do {
            let imported = try await importService.importURLs(mediaOrDirURLs)
            guard !imported.isEmpty else {
                playerViewModel.errorMessage = "所选内容中未找到支持的视频文件（MP4/MKV/MOV/AVI/WebM）。"
                return
            }

            if imported.count > 1 {
                playlist = imported
            } else if let single = imported.first, !playlist.contains(where: { $0.id == single.id }) {
                playlist.append(single)
            }

            await loadRecentVideos()
            if let first = imported.first {
                await selectVideo(first)
            }
            if let firstSub = subtitleURLs.first {
                await handleExternalSubtitleSelection(url: firstSub)
            }
        } catch {
            playerViewModel.errorMessage = "导入视频失败：\(error.localizedDescription)"
        }
    }

    func selectVideo(_ video: VideoItem) async {
        selectedVideo = video
        await playerViewModel.open(video: video)
        await subtitleViewModel.loadSubtitles(for: video)
        await analysisViewModel.loadAnalysis(for: video)
        await loadRecentVideos()
    }

    func startTranscriptionForSelectedVideo(forceRegenerate: Bool = false) async {
        guard let selectedVideo else { return }
        guard let playableURL = importService?.resolveURL(for: selectedVideo) else {
            subtitleViewModel.lastError = "找不到视频文件：\(selectedVideo.filePath)"
            return
        }
        await subtitleViewModel.generateSubtitles(
            for: selectedVideo,
            videoURL: playableURL,
            forceRegenerate: forceRegenerate
        )
    }

    func retryJob(_ job: AIJob) async {
        guard let video = try? await videoRepository?.fetch(id: job.videoId) else {
            return
        }
        switch job.jobType {
        case .asr:
            guard let playableURL = importService?.resolveURL(for: video) else {
                return
            }
            await subtitleViewModel.retryJob(job, video: video, videoURL: playableURL)
        case .summarize, .chapters:
            let cues = subtitleViewModel.cues
            let lang = subtitleViewModel.activeTrack?.language ?? subtitleViewModel.selectedLanguage
            await analysisViewModel.retryJob(job, video: video, cues: cues, language: lang)
        default:
            break
        }
    }

    func jumpToPreviousChapter() async {
        let posMs = playerViewModel.displayedPositionMs
        guard let chapter = analysisViewModel.previousChapter(fromMs: posMs) else { return }
        await playerViewModel.seek(toMs: chapter.startMs)
    }

    func jumpToNextChapter() async {
        let posMs = playerViewModel.displayedPositionMs
        guard let chapter = analysisViewModel.nextChapter(fromMs: posMs) else { return }
        await playerViewModel.seek(toMs: chapter.startMs)
    }

    func openLLMSettings() {
        openSettings(tab: .llm)
    }

    func openSettings(tab: AppSettingsTab? = nil) {
        if let tab {
            selectedSettingsTab = tab
        }
        subtitleViewModel.refreshRuntimeStatus()
        Task { await analysisViewModel.refreshAPIKeyState() }
        subtitleViewModel.isSettingsSheetPresented = true
    }

    func playNext() async {
        let source = playlist.isEmpty ? recentVideos : playlist
        guard !source.isEmpty else { return }
        guard let currentId = selectedVideo?.id,
              let index = source.firstIndex(where: { $0.id == currentId }) else {
            await selectVideo(source[0])
            return
        }
        let nextIndex = (index + 1) % source.count
        await selectVideo(source[nextIndex])
    }

    func playPrevious() async {
        let source = playlist.isEmpty ? recentVideos : playlist
        guard !source.isEmpty else { return }
        guard let currentId = selectedVideo?.id,
              let index = source.firstIndex(where: { $0.id == currentId }) else {
            await selectVideo(source[0])
            return
        }
        let prevIndex = (index - 1 + source.count) % source.count
        await selectVideo(source[prevIndex])
    }

    func removeRecentVideo(_ video: VideoItem) async {
        if selectedVideo?.id == video.id {
            selectedVideo = nil
            await playerViewModel.stop()
            await subtitleViewModel.loadSubtitles(for: nil)
            await analysisViewModel.loadAnalysis(for: nil)
        }
        playlist.removeAll { $0.id == video.id }
        try? await videoRepository?.delete(id: video.id)
        await loadRecentVideos()
    }

    func revealInFinder(_ video: VideoItem) {
        if let url = importService?.resolveURL(for: video) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            let url = URL(fileURLWithPath: video.filePath)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    func handleAppWillTerminate() async {
        shortcutMonitor.stop()
        await playerViewModel.persistCurrentProgressNow()
    }

    private func wireTimelineAndChapters() {
        playerViewModel.onPositionChanged = { [weak self] positionMs in
            self?.subtitleViewModel.updatePlaybackPosition(ms: positionMs)
            self?.analysisViewModel.updatePlaybackPosition(ms: positionMs)
        }
        playerViewModel.onNativeSubtitleTrackSelected = { [weak self] trackId in
            if trackId != nil {
                self?.subtitleViewModel.isOverlaySubtitleEnabled = false
            }
        }
        analysisViewModel.onChaptersChanged = { [weak self] updatedChapters in
            self?.playerViewModel.chapters = updatedChapters
        }
    }

    private func handleExternalSubtitleSelection(url: URL) async {
        if url.pathExtension.lowercased() == "srt", let selectedVideo {
            await subtitleViewModel.importExternalSRT(url: url, for: selectedVideo)
            subtitleViewModel.isOverlaySubtitleEnabled = true
            await playerViewModel.selectSubtitleTrack(id: nil)
        } else {
            subtitleViewModel.isOverlaySubtitleEnabled = false
            await playerViewModel.loadExternalSubtitle(url: url)
        }
    }

    private func startKeyboardShortcuts() {
        shortcutMonitor.start(
            onTogglePlayPause: { [weak self] in
                guard let self else { return }
                Task { await self.playerViewModel.togglePlayPause() }
            },
            onSeekRelative: { [weak self] deltaMs in
                guard let self else { return }
                Task { await self.playerViewModel.seekRelative(deltaMs: deltaMs) }
            },
            onPreviousChapter: { [weak self] in
                guard let self else { return }
                Task { await self.jumpToPreviousChapter() }
            },
            onNextChapter: { [weak self] in
                guard let self else { return }
                Task { await self.jumpToNextChapter() }
            },
            onStepRate: { [weak self] delta in
                guard let self else { return }
                Task { await self.playerViewModel.stepRate(delta: delta) }
            },
            onResetRate: { [weak self] in
                guard let self else { return }
                Task { await self.playerViewModel.setRate(1.0) }
            },
            onToggleMute: { [weak self] in
                guard let self else { return }
                Task { await self.playerViewModel.toggleMute() }
            },
            onToggleFullscreen: { [weak self] in
                self?.toggleFullscreen()
            }
        )
    }
}

/// Fallback no-op repository used only if on-disk database initialization fails.
private struct EmptyVideoRepository: VideoRepository {
    func upsert(_ video: VideoItem) async throws {}
    func fetch(id: UUID) async throws -> VideoItem? { nil }
    func fetch(contentHash: String) async throws -> VideoItem? { nil }
    func listRecent(limit: Int) async throws -> [VideoItem] { [] }
    func updatePlaybackProgress(videoId: UUID, positionMs: Int64, rate: Double, playedAt: Date) async throws {}
    func delete(id: UUID) async throws {}
}
