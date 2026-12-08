import AppKit
import ChapReelASR
import ChapReelCore
import ChapReelJobs
import ChapReelPersistence
import ChapReelPlayer
import Foundation
import Observation
import UniformTypeIdentifiers

enum InspectorTab: String, CaseIterable, Identifiable {
    case subtitles, summary, chapters, qa
    var id: String { rawValue }
    var title: String {
        switch self {
        case .subtitles: return "字幕"
        case .summary: return "总结"
        case .chapters: return "章节"
        case .qa: return "问答"
        }
    }
}

enum AppAppearanceMode: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var label: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }
}

enum LibraryFilter: Hashable {
    case home, all, recent, favorites, unwatched
    case folder(UUID)
}

enum LibraryViewMode: String, CaseIterable, Identifiable {
    case grid, list
    var id: String { rawValue }
    var icon: String { self == .grid ? "square.grid.2x2" : "list.bullet" }
    var label: String { self == .grid ? "网格视图" : "列表视图" }
}

enum LibrarySort: String, CaseIterable, Identifiable {
    case recent, title, duration, added
    var id: String { rawValue }
    var label: String {
        switch self {
        case .recent: return "按最近播放"
        case .title: return "按标题"
        case .duration: return "按时长"
        case .added: return "按导入时间"
        }
    }
    var icon: String {
        switch self {
        case .recent: return "clock"
        case .title: return "textformat"
        case .duration: return "timer"
        case .added: return "tray.and.arrow.down"
        }
    }
}

struct LibraryBadge: Equatable {
    var hasSubtitles: Bool
    var chapterCount: Int
    var chapters: [Chapter]
    var hasSummary: Bool
    var latestFailedJob: AIJob?

    init(snapshot: LibraryVideoBadgeSnapshot) {
        self.hasSubtitles = snapshot.hasSubtitles
        self.chapterCount = snapshot.chapters.count
        self.chapters = snapshot.chapters
        self.hasSummary = snapshot.hasSummary
        self.latestFailedJob = snapshot.latestFailedJob
    }
}

struct LibraryStats: Equatable {
    var total = 0, recent = 0, favorites = 0, unwatched = 0
}

@MainActor
@Observable
final class CRHoverFlag { var isHovered = false }

/// Top-level observable application state for the ChapReel window.
@MainActor
@Observable
final class AppState {
    private static let appearanceDefaultsKey = "chapreel.ui.appearanceMode"
    private static let sidebarWidthDefaultsKey = "chapreel.ui.leftSidebarWidth.v2"
    private static let verboseLoggingDefaultsKey = "chapreel.logging.verboseDebug"
    private static let slowerShortcutDefaultsKey = "chapreel.shortcuts.playback.slower"
    private static let fasterShortcutDefaultsKey = "chapreel.shortcuts.playback.faster"
    private static let resetShortcutDefaultsKey = "chapreel.shortcuts.playback.reset"
    static let sidebarWidthRange: ClosedRange<CGFloat> = 190...280

    var isLeftSidebarVisible = true
    var isRightInspectorVisible = true
    private(set) var isFullscreen = false
    var leftSidebarWidth: CGFloat = 212
    var selectedInspectorTab: InspectorTab = .subtitles
    var appearanceMode: AppAppearanceMode
    var isFloatingMiniPlayer = false
    var playlist: [VideoItem] = []
    var allVideos: [VideoItem] = []
    var libraryFolders: [LibraryFolder] = []
    var libraryFilter: LibraryFilter = .home { didSet { rebuildDisplayedVideos() } }
    var librarySort: LibrarySort = .recent { didSet { rebuildDisplayedVideos() } }
    var libraryViewMode: LibraryViewMode = .grid
    var librarySearchQuery: String = "" { didSet { rebuildDisplayedVideos() } }
    var librarySearchFocusNonce = 0
    var libraryBadges: [UUID: LibraryBadge] = [:]
    var selectedLibraryVideoId: UUID?
    var isDropTargeted = false
    var toolbarWindowWidth: CGFloat = 1280
    var isLibraryRefreshing = false
    var selectedVideo: VideoItem?
    var databaseError: String?

    private(set) var homeSections = HomeSections()
    private(set) var displayedLibraryVideos: [VideoItem] = []
    private(set) var libraryStats = LibraryStats()
    private(set) var folderCounts: [UUID: Int] = [:]
    private(set) var folderNamesByVideoId: [UUID: String] = [:]
    private(set) var activeJobByVideoId: [UUID: AIJob] = [:]
    private(set) var failedJobByVideoId: [UUID: AIJob] = [:]

    var playerViewModel: PlayerViewModel
    var subtitleViewModel: SubtitleViewModel
    var analysisViewModel: AnalysisViewModel
    var jobHUDViewModel: JobHUDViewModel
    var selectedSettingsTab: AppSettingsTab = .general
    var isVerboseLoggingEnabled: Bool
    var playbackShortcuts: PlaybackShortcutBindings {
        didSet {
            guard oldValue != playbackShortcuts else { return }
            Self.persistPlaybackShortcuts(playbackShortcuts, to: userDefaults)
        }
    }

    private let videoRepository: (any VideoRepository)?
    private let subtitleRepository: (any SubtitleRepository)?
    private let analysisRepository: (any AnalysisRepository)?
    private let badgeRepository: GRDBLibraryBadgeRepository?
    private let mediaLibraryService: MediaLibraryService?
    private let importService: MediaImportService?
    private let jobQueue: JobQueue?
    private let userDefaults: UserDefaults
    private let shortcutMonitor = KeyboardShortcutMonitor()
    private let directoryWatcher = DirectoryWatcher()

    private var hoverFlags: [String: CRHoverFlag] = [:]
    private var watchedPaths: [String] = []
    private var selectionGeneration = 0
    private var savedLeftSidebarVisible = true
    private var savedRightInspectorVisible = true
    private var savedWindowFrame: NSRect?
    private var sidebarWidthAtResizeStart: CGFloat = 212
    private var isResizingSidebar = false

    init(database: AppDatabase? = nil, userDefaults: UserDefaults = .standard) {
        let vRepo = database.map { GRDBVideoRepository(database: $0) }
        let sRepo = database.map { GRDBSubtitleRepository(database: $0) }
        let aRepo = database.map { GRDBAnalysisRepository(database: $0) }
        let rRepo = database.map { GRDBReferenceMaterialRepository(database: $0) }
        let jRepo = database.map { GRDBJobRepository(database: $0) }
        let fRepo = database.map { GRDBLibraryFolderRepository(database: $0) }
        let queue = jRepo.map { JobQueue(jobRepository: $0) }
        let importer = MediaImportService(videoRepository: vRepo ?? EmptyVideoRepository())
        let thumbsDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("ChapReel/Thumbnails", isDirectory: true)

        self.videoRepository = vRepo; self.subtitleRepository = sRepo; self.analysisRepository = aRepo
        self.badgeRepository = database.map { GRDBLibraryBadgeRepository(database: $0) }
        self.mediaLibraryService = (vRepo != nil && fRepo != nil)
            ? MediaLibraryService(folderRepository: fRepo!, videoRepository: vRepo!, importService: importer, thumbnailGenerator: VideoThumbnailGenerator(outputDirectory: thumbsDir))
            : nil
        self.importService = importer
        self.jobQueue = queue
        self.userDefaults = userDefaults
        self.appearanceMode = userDefaults.string(forKey: Self.appearanceDefaultsKey).flatMap(AppAppearanceMode.init(rawValue:)) ?? .system
        self.isVerboseLoggingEnabled = userDefaults.bool(forKey: Self.verboseLoggingDefaultsKey)
        self.playbackShortcuts = Self.loadPlaybackShortcuts(from: userDefaults)
        self.playerViewModel = PlayerViewModel(engine: LibMPVEngine(renderMode: .embedded), importService: importer, videoRepository: vRepo, analysisRepository: aRepo)
        self.subtitleViewModel = SubtitleViewModel(subtitleRepository: sRepo, jobQueue: queue)
        self.analysisViewModel = AnalysisViewModel(analysisRepository: aRepo, referenceRepository: rRepo, subtitleRepository: sRepo)
        self.jobHUDViewModel = JobHUDViewModel(jobQueue: queue, jobRepository: jRepo)

        if userDefaults.object(forKey: Self.sidebarWidthDefaultsKey) != nil {
            leftSidebarWidth = Self.clampSidebarWidth(CGFloat(userDefaults.double(forKey: Self.sidebarWidthDefaultsKey)))
            sidebarWidthAtResizeStart = leftSidebarWidth
        }
        wireCallbacks()
        startKeyboardShortcuts()
    }

    static func makeDefault() -> AppState {
        let envLevel = ProcessInfo.processInfo.environment["CHAPREEL_LOG_LEVEL"].flatMap(AppLogLevel.init(name:))
        let initialLevel: AppLogLevel = envLevel ?? (UserDefaults.standard.bool(forKey: verboseLoggingDefaultsKey) ? .debug : .info)
        AppLog.configureFileLogging(minimumLevel: initialLevel)
        AppLog.app.info("Configured file logging minimumLevel=\(initialLevel.label)")

        do {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            return AppState(database: try AppDatabase.onDisk(at: appSupport.appendingPathComponent("ChapReel/chapreel.sqlite").path))
        } catch {
            AppLog.database.error("Failed to open default database: \(AppLog.truncate(error.localizedDescription))")
            let state = AppState(database: nil); state.databaseError = error.localizedDescription; return state
        }
    }

    var logFileURL: URL { AppLog.defaultLogFileURL }

    func setVerboseLoggingEnabled(_ enabled: Bool) {
        isVerboseLoggingEnabled = enabled
        userDefaults.set(enabled, forKey: Self.verboseLoggingDefaultsKey)
        let level: AppLogLevel = enabled ? .debug : .info
        AppLog.setFileMinimumLevel(level)
        AppLog.app.info("Updated file logging minimumLevel=\(level.label)")
    }

    func revealLogsInFinder() {
        let logURL = AppLog.defaultLogFileURL
        try? FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        AppLog.flush()
        let target = FileManager.default.fileExists(atPath: logURL.path) ? logURL : logURL.deletingLastPathComponent()
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    func bootstrap() async {
        AppLog.app.info("Bootstrapping application state")
        applyAppKitAppearance()
        do {
            try await jobQueue?.recoverInterruptedJobs()
        } catch {
            AppLog.jobs.error("Failed to recover interrupted jobs during bootstrap: \(AppLog.truncate(error.localizedDescription))")
        }
        await jobHUDViewModel.loadInitialJobs()
        await refreshLibrary()
        AppLog.app.info("Bootstrap complete: videos=\(allVideos.count) folders=\(libraryFolders.count)")
    }

    func hoverFlag(for key: String) -> CRHoverFlag {
        if let existing = hoverFlags[key] { return existing }
        if hoverFlags.count > 512 { hoverFlags.removeAll(keepingCapacity: true) }
        let flag = CRHoverFlag(); hoverFlags[key] = flag; return flag
    }

    var libraryFilterTitle: String {
        switch libraryFilter {
        case .home: return "首页"
        case .all: return "全部视频"
        case .recent: return "最近播放"
        case .favorites: return "收藏夹"
        case .unwatched: return "未观看"
        case .folder(let id): return libraryFolders.first { $0.id == id }?.displayName ?? "文件夹"
        }
    }

    var playbackQueue: [VideoItem] { playlist.count > 1 ? playlist : Array(displayedLibraryVideos.prefix(8)) }

    func focusLibrarySearch() {
        if selectedVideo != nil { Task { await returnToLibrary() } }
        librarySearchFocusNonce += 1
    }

    private func rebuildAllDerivedState() {
        var stats = LibraryStats(total: allVideos.count)
        var fCounts: [UUID: Int] = [:]
        var fNames: [UUID: String] = [:]
        let folderPrefixes = libraryFolders.map { ($0.id, $0.displayName, $0.path, $0.path.hasSuffix("/") ? $0.path : $0.path + "/") }

        for video in allVideos {
            if video.isFavorite { stats.favorites += 1 }
            if video.lastPlayedAt != nil || video.lastPositionMs > 0 { stats.recent += 1 }
            if VideoWatchStatus.isUnwatched(video) { stats.unwatched += 1 }
            for fp in folderPrefixes where video.filePath == fp.2 || video.filePath.hasPrefix(fp.3) {
                fCounts[fp.0, default: 0] += 1
                if fNames[video.id] == nil { fNames[video.id] = fp.1 }
            }
        }
        libraryStats = stats; folderCounts = fCounts; folderNamesByVideoId = fNames
        homeSections = HomeSections.build(from: allVideos)
        rebuildJobLookups(); rebuildDisplayedVideos()
    }

    private func rebuildJobLookups() {
        var active: [UUID: AIJob] = [:]; var latestByVideo: [UUID: AIJob] = [:]
        for job in jobHUDViewModel.jobs where job.jobType == .asr {
            if job.status == .running || (job.status == .queued && active[job.videoId] == nil) { active[job.videoId] = job }
            if let existing = latestByVideo[job.videoId], job.createdAt <= existing.createdAt { continue }
            latestByVideo[job.videoId] = job
        }
        var failed: [UUID: AIJob] = [:]
        for video in allVideos where active[video.id] == nil {
            if let live = latestByVideo[video.id], live.status == .failed { failed[video.id] = live }
            else if let persisted = libraryBadges[video.id]?.latestFailedJob, persisted.jobType == .asr { failed[video.id] = persisted }
        }
        activeJobByVideoId = active; failedJobByVideoId = failed
    }

    private func rebuildDisplayedVideos() {
        var items: [VideoItem]
        switch libraryFilter {
        case .home, .all: items = allVideos
        case .favorites: items = allVideos.filter(\.isFavorite)
        case .recent: items = allVideos.filter { $0.lastPlayedAt != nil || $0.lastPositionMs > 0 }
        case .unwatched: items = allVideos.filter(VideoWatchStatus.isUnwatched)
        case .folder(let folderId):
            if let folder = libraryFolders.first(where: { $0.id == folderId }) {
                let prefix = folder.path.hasSuffix("/") ? folder.path : folder.path + "/"
                items = allVideos.filter { $0.filePath == folder.path || $0.filePath.hasPrefix(prefix) }
            } else { items = [] }
        }
        let query = librarySearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty {
            items = items.filter {
                $0.title.localizedCaseInsensitiveContains(query)
                    || $0.filePath.localizedCaseInsensitiveContains(query)
                    || (folderNamesByVideoId[$0.id]?.localizedCaseInsensitiveContains(query) == true)
            }
        }
        switch librarySort {
        case .recent: items.sort { ($0.lastPlayedAt ?? $0.updatedAt) > ($1.lastPlayedAt ?? $1.updatedAt) }
        case .title: items.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .duration: items.sort { $0.durationMs > $1.durationMs }
        case .added: items.sort { $0.createdAt > $1.createdAt }
        }
        displayedLibraryVideos = items
    }

    func refreshLibraryBadges() async {
        guard let badgeRepository else { return }
        do {
            let snapshots = try await badgeRepository.fetchAll()
            libraryBadges = snapshots.mapValues(LibraryBadge.init(snapshot:)); rebuildAllDerivedState()
        } catch {
            AppLog.library.warning("Failed to refresh library badges: \(AppLog.truncate(error.localizedDescription))")
        }
    }

    func refreshLibraryBadge(for videoId: UUID) async {
        guard allVideos.contains(where: { $0.id == videoId }), let badgeRepository else { return }
        do {
            let snapshot = try await badgeRepository.fetch(videoId: videoId)
            guard allVideos.contains(where: { $0.id == videoId }) else { return }
            libraryBadges[videoId] = LibraryBadge(snapshot: snapshot); rebuildAllDerivedState()
        } catch {
            AppLog.library.warning("Failed to refresh badge for video \(videoId.uuidString): \(AppLog.truncate(error.localizedDescription))")
        }
    }

    func refreshLibrary(restoringFolderId: UUID? = nil) async {
        guard let mediaLibraryService, !isLibraryRefreshing else { return }
        isLibraryRefreshing = true; defer { isLibraryRefreshing = false }
        do {
            let snapshot = try await mediaLibraryService.refresh(restoringFolderId: restoringFolderId)
            allVideos = snapshot.videos; libraryFolders = snapshot.folders
            restartDirectoryWatcher()
        } catch {
            AppLog.library.error("Library refresh failed: \(AppLog.truncate(error.localizedDescription))")
            databaseError = error.localizedDescription
        }
        await refreshLibraryBadges()
    }

    func presentLibraryFolderPanel() {
        presentPanel(title: "选择媒体库文件夹", files: false, directories: true, multiple: true) { urls in
            for url in urls { await self.addLibraryFolder(url) }
        }
    }

    func presentReferenceFilePanel(for video: VideoItem) {
        var types: [UTType] = [.pdf, .plainText]
        if let md = UTType(filenameExtension: "md") { types.append(md) }
        if let markdown = UTType(filenameExtension: "markdown") { types.append(markdown) }
        presentPanel(title: "选择参考资料（PDF / Markdown / 文本）", files: true, directories: false, multiple: true, types: types) { urls in
            await self.analysisViewModel.importReferenceFiles(urls: urls, for: video)
        }
    }

    func presentOpenPanel() {
        presentPanel(title: "选择视频文件或文件夹", files: true, directories: true, multiple: true, types: [.movie, .mpeg4Movie, .quickTimeMovie, .avi, .video, .folder]) {
            await self.importFilesAndFolders(urls: $0)
        }
    }

    private func presentPanel(title: String, files: Bool, directories: Bool, multiple: Bool, types: [UTType]? = nil, handler: @escaping @MainActor ([URL]) async -> Void) {
        let panel = NSOpenPanel(); panel.title = title; panel.canChooseFiles = files; panel.canChooseDirectories = directories; panel.allowsMultipleSelection = multiple
        if let types { panel.allowedContentTypes = types }
        if panel.runModal() == .OK { let urls = panel.urls; Task { await handler(urls) } }
    }

    func addLibraryFolder(_ url: URL) async {
        do {
            let folder = try await mediaLibraryService?.addFolder(url: url)
            await refreshLibrary(restoringFolderId: folder?.id)
        } catch {
            AppLog.library.error("Failed to add library folder \(url.lastPathComponent): \(AppLog.truncate(error.localizedDescription))")
            databaseError = error.localizedDescription
        }
    }

    func removeLibraryFolder(_ folder: LibraryFolder) async {
        if libraryFilter == .folder(folder.id) { libraryFilter = .all }
        do { try await mediaLibraryService?.removeFolder(id: folder.id); await refreshLibrary() }
        catch {
            AppLog.library.error("Failed to remove library folder \(folder.displayName): \(AppLog.truncate(error.localizedDescription))")
            databaseError = error.localizedDescription
        }
    }

    func toggleFavorite(_ video: VideoItem) async {
        guard let videoRepository else { return }
        let newValue = !video.isFavorite
        do {
            try await videoRepository.setFavorite(videoId: video.id, isFavorite: newValue)
            if let idx = allVideos.firstIndex(where: { $0.id == video.id }) { allVideos[idx].isFavorite = newValue }
            if let idx = playlist.firstIndex(where: { $0.id == video.id }) { playlist[idx].isFavorite = newValue }
            if selectedVideo?.id == video.id { selectedVideo?.isFavorite = newValue }
            rebuildAllDerivedState()
        } catch {
            AppLog.library.error("Failed to toggle favorite for video \(video.id.uuidString): \(AppLog.truncate(error.localizedDescription))")
            databaseError = error.localizedDescription
        }
    }

    private func restartDirectoryWatcher() {
        let paths = libraryFolders.map(\.path).filter { FileManager.default.fileExists(atPath: $0) }
        guard paths != watchedPaths else { return }
        watchedPaths = paths
        guard !paths.isEmpty else { directoryWatcher.stop(); return }
        directoryWatcher.start(paths: paths) { [weak self] in Task { @MainActor in await self?.refreshLibrary() } }
    }

    private func syncVideoIntoLibrary(_ updated: VideoItem) {
        if selectedVideo?.id == updated.id { selectedVideo = updated }
        if let idx = allVideos.firstIndex(where: { $0.id == updated.id }) { allVideos[idx] = updated }
        if let idx = playlist.firstIndex(where: { $0.id == updated.id }) { playlist[idx] = updated }
        rebuildAllDerivedState()
    }

    func toggleLeftSidebar() { isLeftSidebarVisible.toggle() }
    func toggleRightInspector() { isRightInspectorVisible.toggle() }
    func toggleFullscreen() {
        guard !isFloatingMiniPlayer else { return }
        mainAppWindow()?.toggleFullScreen(nil)
    }

    func updateFullscreenState(for window: NSWindow?) {
        guard let window, window === mainAppWindow() else { return }
        isFullscreen = window.styleMask.contains(.fullScreen)
    }

    func resizeSidebar(toTranslation translation: CGFloat) {
        if !isResizingSidebar { isResizingSidebar = true; sidebarWidthAtResizeStart = leftSidebarWidth }
        leftSidebarWidth = Self.clampSidebarWidth(sidebarWidthAtResizeStart + translation)
    }

    func endSidebarResize() { isResizingSidebar = false; userDefaults.set(Double(leftSidebarWidth), forKey: Self.sidebarWidthDefaultsKey) }
    private static func clampSidebarWidth(_ width: CGFloat) -> CGFloat { min(sidebarWidthRange.upperBound, max(sidebarWidthRange.lowerBound, width)) }

    func returnToLibrary() async {
        selectionGeneration += 1; await playerViewModel.pause(); selectedVideo = nil; await refreshLibraryBadges()
    }

    func setAppearanceMode(_ mode: AppAppearanceMode) {
        appearanceMode = mode; userDefaults.set(mode.rawValue, forKey: Self.appearanceDefaultsKey); applyAppKitAppearance()
    }

    func setPlaybackShortcut(_ key: String, for action: PlaybackShortcutAction) {
        playbackShortcuts.setKey(key, for: action)
    }

    func resetPlaybackShortcuts() { playbackShortcuts = .defaults }

    private static func loadPlaybackShortcuts(from defaults: UserDefaults) -> PlaybackShortcutBindings {
        PlaybackShortcutBindings.load(
            slower: defaults.string(forKey: slowerShortcutDefaultsKey),
            faster: defaults.string(forKey: fasterShortcutDefaultsKey),
            reset: defaults.string(forKey: resetShortcutDefaultsKey)
        )
    }

    private static func persistPlaybackShortcuts(_ bindings: PlaybackShortcutBindings, to defaults: UserDefaults) {
        defaults.set(bindings.slowerKey, forKey: slowerShortcutDefaultsKey)
        defaults.set(bindings.fasterKey, forKey: fasterShortcutDefaultsKey)
        defaults.set(bindings.resetKey, forKey: resetShortcutDefaultsKey)
    }

    func applyAppKitAppearance() {
        NSApp.appearance = switch appearanceMode { case .system: nil; case .light: NSAppearance(named: .aqua); case .dark: NSAppearance(named: .darkAqua) }
    }

    private func mainAppWindow() -> NSWindow? {
        if let main = NSApp.mainWindow, main.isVisible, !main.isSheet { return main }
        if let key = NSApp.keyWindow, key.isVisible, !key.isSheet { return key }
        return NSApp.windows.first { $0.isVisible && !$0.isSheet }
    }

    func toggleFloatingMiniPlayer() {
        guard isFloatingMiniPlayer || selectedVideo != nil else { return }
        let window = mainAppWindow()
        if !isFloatingMiniPlayer {
            savedLeftSidebarVisible = isLeftSidebarVisible; savedRightInspectorVisible = isRightInspectorVisible
            if let window, !window.styleMask.contains(.fullScreen) { savedWindowFrame = window.frame }
            isFloatingMiniPlayer = true; isLeftSidebarVisible = false; isRightInspectorVisible = false
            if let window {
                let applyMiniFrame = {
                    window.level = .floating; window.collectionBehavior.insert(.canJoinAllSpaces)
                    if let vf = (window.screen ?? NSScreen.main)?.visibleFrame {
                        let (w, h) = (min(480, vf.width - 48), min(305, vf.height - 48))
                        window.setFrame(NSRect(x: vf.maxX - w - 24, y: vf.minY + 24, width: w, height: h), display: true, animate: true)
                    }
                }
                if window.styleMask.contains(.fullScreen) {
                    window.toggleFullScreen(nil)
                    Task { @MainActor in try? await Task.sleep(for: .milliseconds(350)); if self.isFloatingMiniPlayer { applyMiniFrame() } }
                } else { applyMiniFrame() }
            }
        } else {
            isFloatingMiniPlayer = false; isLeftSidebarVisible = savedLeftSidebarVisible; isRightInspectorVisible = savedRightInspectorVisible
            if let window {
                window.level = .normal; window.collectionBehavior.remove(.canJoinAllSpaces)
                if let savedWindowFrame { window.setFrame(savedWindowFrame, display: true, animate: true) }
            }
        }
    }

    func toggleOverlaySubtitles() {
        subtitleViewModel.isOverlaySubtitleEnabled.toggle()
        if subtitleViewModel.isOverlaySubtitleEnabled { Task { await playerViewModel.selectSubtitleTrack(id: nil) } }
    }

    /// Single playback subtitle switch: shows the overlay cue bar when available,
    /// otherwise falls back to the first embedded subtitle track; turns both off when visible.
    func toggleSubtitleDisplay() async {
        let overlayVisible = subtitleViewModel.isOverlaySubtitleEnabled && !subtitleViewModel.cues.isEmpty
        let nativeSelected = playerViewModel.playbackState.currentSubtitleTrackId != nil
            || playerViewModel.subtitleTracks.contains(where: \.isSelected)
        if overlayVisible || nativeSelected {
            subtitleViewModel.isOverlaySubtitleEnabled = false
            if nativeSelected { await playerViewModel.selectSubtitleTrack(id: nil) }
        } else if !subtitleViewModel.cues.isEmpty {
            subtitleViewModel.isOverlaySubtitleEnabled = true
            await playerViewModel.selectSubtitleTrack(id: nil)
        } else if let track = playerViewModel.subtitleTracks.first {
            await playerViewModel.selectSubtitleTrack(id: track.id)
        }
    }

    func focusSubtitleSearch() { isRightInspectorVisible = true; selectedInspectorTab = .subtitles; subtitleViewModel.focusSearch() }

    func importFilesAndFolders(urls: [URL]) async {
        guard !urls.isEmpty, let importService else { return }
        do {
            let imported = try await importService.importURLs(urls)
            guard !imported.isEmpty else {
                AppLog.library.warning("Import produced no supported videos from \(urls.count) selected item(s)")
                playerViewModel.errorMessage = "所选内容中未找到支持的视频文件（MP4/MKV/MOV/AVI/WebM）。"
                return
            }
            AppLog.library.info("Imported \(imported.count) video(s) from \(urls.count) selected URL(s)")
            if imported.count > 1 { playlist = imported } else if let first = imported.first, !playlist.contains(where: { $0.id == first.id }) { playlist.append(first) }
            await refreshLibrary()
            if let first = imported.first { await selectVideo(first) }
        } catch {
            AppLog.library.error("Failed to import videos: \(AppLog.truncate(error.localizedDescription))")
            playerViewModel.errorMessage = "导入视频失败：\(error.localizedDescription)"
        }
    }

    func selectVideo(_ video: VideoItem) async {
        AppLog.app.info("Selecting video id=\(video.id.uuidString) title=\(AppLog.truncate(video.title, limit: 80))")
        selectionGeneration += 1; let gen = selectionGeneration; selectedVideo = video
        await playerViewModel.open(video: video); guard gen == selectionGeneration else { return }
        await subtitleViewModel.loadSubtitles(for: video); guard gen == selectionGeneration else { return }
        await analysisViewModel.loadAnalysis(for: video)
    }

    func openVideo(_ video: VideoItem, inspectorTab: InspectorTab) async {
        isRightInspectorVisible = true; selectedInspectorTab = inspectorTab; await selectVideo(video)
    }

    func startTranscription(for video: VideoItem, forceRegenerate: Bool = false) async {
        guard let url = importService?.resolveURL(for: video) else {
            AppLog.asr.warning("Cannot start transcription; video file missing for id=\(video.id.uuidString)")
            subtitleViewModel.showError("找不到视频文件：\(video.filePath)")
            return
        }
        await subtitleViewModel.generateSubtitles(for: video, videoURL: url, forceRegenerate: forceRegenerate); await refreshLibraryBadge(for: video.id)
    }

    func startChaptersGeneration(for video: VideoItem) async {
        if selectedVideo?.id != video.id {
            await openVideo(video, inspectorTab: .chapters)
            guard selectedVideo?.id == video.id else { return }
        } else {
            isRightInspectorVisible = true
            selectedInspectorTab = .chapters
        }
        guard let (cues, lang) = await loadSubtitlesPayload(for: video) else { return }
        await analysisViewModel.requestChapterGeneration(for: video, cues: cues, language: lang)
        await refreshLibraryBadge(for: video.id)
    }

    func startSummaryGeneration(for video: VideoItem) async {
        if selectedVideo?.id != video.id {
            await openVideo(video, inspectorTab: .summary)
            guard selectedVideo?.id == video.id else { return }
        } else {
            isRightInspectorVisible = true
            selectedInspectorTab = .summary
        }
        guard let (cues, lang) = await loadSubtitlesPayload(for: video) else { return }
        await analysisViewModel.requestSummaryGeneration(for: video, cues: cues, language: lang)
        await refreshLibraryBadge(for: video.id)
    }

    private func loadSubtitlesPayload(for video: VideoItem) async -> ([SubtitleCue], String)? {
        guard let subtitleRepository, let track = try? await subtitleRepository.fetchActiveTrack(videoId: video.id) else { return nil }
        let cues = (try? await subtitleRepository.fetchCues(trackId: track.id)) ?? []
        return cues.isEmpty ? nil : (cues, track.language)
    }

    func startTranscriptionForSelectedVideo(forceRegenerate: Bool = false) async {
        if let selectedVideo { await startTranscription(for: selectedVideo, forceRegenerate: forceRegenerate) }
    }

    func retryJob(_ job: AIJob) async {
        guard job.jobType == .asr,
              let video = try? await videoRepository?.fetch(id: job.videoId),
              !video.isRemoved,
              let url = importService?.resolveURL(for: video) else {
            AppLog.jobs.warning("Cannot retry job \(job.id.uuidString): video unavailable or missing")
            return
        }
        await subtitleViewModel.retryJob(job, video: video, videoURL: url)
        await refreshLibraryBadge(for: video.id)
    }

    func jumpToPreviousChapter() async {
        if let ch = analysisViewModel.previousChapter(fromMs: playerViewModel.displayedPositionMs) { await playerViewModel.seek(toMs: ch.startMs) }
    }

    func jumpToNextChapter() async {
        if let ch = analysisViewModel.nextChapter(fromMs: playerViewModel.displayedPositionMs) { await playerViewModel.seek(toMs: ch.startMs) }
    }

    func openLLMSettings() { openSettings(tab: .llm) }

    func openSettings(tab: AppSettingsTab? = nil) {
        if let tab { selectedSettingsTab = tab }
        if !analysisViewModel.isTestingConnection { analysisViewModel.dismissConnectionTestMessage() }
        subtitleViewModel.refreshRuntimeStatus()
        Task { await analysisViewModel.refreshAPIKeyState() }
        subtitleViewModel.isSettingsSheetPresented = true
    }

    func playNext() async { await stepPlayback(offset: 1) }
    func playPrevious() async { await stepPlayback(offset: -1) }

    private func stepPlayback(offset: Int) async {
        let source = playbackQueue; guard !source.isEmpty else { return }
        guard let currentId = selectedVideo?.id, let idx = source.firstIndex(where: { $0.id == currentId }) else { await selectVideo(source[0]); return }
        await selectVideo(source[(idx + offset + source.count) % source.count])
    }

    func removeVideoFromLibrary(_ video: VideoItem) async {
        AppLog.library.info("Removing video from library id=\(video.id.uuidString) title=\(AppLog.truncate(video.title, limit: 80))")
        analysisViewModel.cancelAll(for: video.id)
        if selectedVideo?.id == video.id {
            selectionGeneration += 1; selectedVideo = nil
            await playerViewModel.stop(); await subtitleViewModel.loadSubtitles(for: nil); await analysisViewModel.loadAnalysis(for: nil)
        }
        if selectedLibraryVideoId == video.id { selectedLibraryVideoId = nil }
        playlist.removeAll { $0.id == video.id }; allVideos.removeAll { $0.id == video.id }; libraryBadges.removeValue(forKey: video.id)
        rebuildAllDerivedState()
        do {
            try await videoRepository?.setRemoved(videoId: video.id, isRemoved: true)
        } catch {
            AppLog.library.warning("Failed to mark video removed \(video.id.uuidString): \(AppLog.truncate(error.localizedDescription))")
        }
        if let jobs = try? await jobQueue?.listJobs(videoId: video.id) {
            for job in jobs where job.status == .queued || job.status == .running {
                await jobQueue?.cancel(jobId: job.id)
            }
        }
    }

    func revealInFinder(_ video: VideoItem) {
        NSWorkspace.shared.activateFileViewerSelecting([importService?.resolveURL(for: video) ?? URL(fileURLWithPath: video.filePath)])
    }

    func handleAppWillTerminateSync() {
        shortcutMonitor.stop()
        directoryWatcher.stop()
        playerViewModel.persistProgressSynchronously()
        AppLog.flush()
    }

    private func wireCallbacks() {
        playerViewModel.onPositionChanged = { [weak self] pos in self?.subtitleViewModel.updatePlaybackPosition(ms: pos); self?.analysisViewModel.updatePlaybackPosition(ms: pos) }
        playerViewModel.onNativeSubtitleTrackSelected = { [weak self] id in if id != nil { self?.subtitleViewModel.isOverlaySubtitleEnabled = false } }
        playerViewModel.onVideoMetadataUpdated = { [weak self] updated in self?.syncVideoIntoLibrary(updated) }
        analysisViewModel.onChaptersChanged = { [weak self] ch in self?.playerViewModel.chapters = ch }
        analysisViewModel.onAnalysisPersisted = { [weak self] vid in Task { await self?.refreshLibraryBadge(for: vid) } }
        analysisViewModel.onSubtitlesCalibrated = { [weak self] vid in Task { await self?.subtitleViewModel.reloadActiveTrackCues(for: vid) } }
        jobHUDViewModel.onJobsChanged = { [weak self] in self?.rebuildJobLookups() }
        jobHUDViewModel.onJobTerminal = { [weak self] vid in Task { await self?.refreshLibraryBadge(for: vid) } }
    }

    private func startKeyboardShortcuts() {
        shortcutMonitor.start(
            isPlayerActive: { [weak self] in self?.selectedVideo != nil },
            onTogglePlayPause: { [weak self] in guard let self else { return }; Task { await self.playerViewModel.togglePlayPause() } },
            onSeekRelative: { [weak self] ms in guard let self else { return }; Task { await self.playerViewModel.seekRelative(deltaMs: ms) } },
            onPreviousChapter: { [weak self] in guard let self else { return }; Task { await self.jumpToPreviousChapter() } },
            onNextChapter: { [weak self] in guard let self else { return }; Task { await self.jumpToNextChapter() } },
            onStepRate: { [weak self] d in guard let self else { return }; Task { await self.playerViewModel.stepRate(delta: d) } },
            onResetRate: { [weak self] in guard let self else { return }; Task { await self.playerViewModel.setRate(1.0) } },
            onToggleMute: { [weak self] in guard let self else { return }; Task { await self.playerViewModel.toggleMute() } },
            onToggleFullscreen: { [weak self] in self?.toggleFullscreen() },
            shortcutBindings: { [weak self] in self?.playbackShortcuts ?? .defaults },
            onLibraryNavigate: { [weak self] dir in self?.navigateLibrary(dir) },
            onLibraryConfirm: { [weak self] in self?.confirmLibrarySelection() },
            onLibraryEscape: { [weak self] in self?.handleLibraryEscape() ?? false }
        )
    }

    private var keyboardNavigableVideos: [VideoItem] {
        let query = librarySearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard libraryFilter == .home && query.isEmpty else { return displayedLibraryVideos }
        var seen: Set<UUID> = []
        return (homeSections.continueWatching + homeSections.recentlyImported + homeSections.recentlyPlayed).filter { seen.insert($0.id).inserted }
    }

    func navigateLibrary(_ direction: LibraryNavigationDirection) {
        let videos = keyboardNavigableVideos; guard !videos.isEmpty else { return }
        guard let id = selectedLibraryVideoId, let idx = videos.firstIndex(where: { $0.id == id }) else { selectedLibraryVideoId = videos[0].id; return }
        selectedLibraryVideoId = videos[min(videos.count - 1, max(0, idx + (direction == .left || direction == .up ? -1 : 1)))].id
    }

    func confirmLibrarySelection() {
        if let id = selectedLibraryVideoId, let video = keyboardNavigableVideos.first(where: { $0.id == id }) { Task { await selectVideo(video) } }
    }

    func handleLibraryEscape() -> Bool {
        if jobHUDViewModel.isPopoverPresented { jobHUDViewModel.isPopoverPresented = false; return true }
        if !librarySearchQuery.isEmpty { librarySearchQuery = ""; return true }
        if selectedLibraryVideoId != nil { selectedLibraryVideoId = nil; return true }
        return false
    }
}

private struct EmptyVideoRepository: VideoRepository {
    func upsert(_ video: VideoItem) async throws {}
    func fetch(id: UUID) async throws -> VideoItem? { nil }
    func fetch(contentHash: String) async throws -> VideoItem? { nil }
    func listRecent(limit: Int) async throws -> [VideoItem] { [] }
    func listAll() async throws -> [VideoItem] { [] }
    func updatePlaybackProgress(videoId: UUID, positionMs: Int64, rate: Double, playedAt: Date) async throws {}
    func setFavorite(videoId: UUID, isFavorite: Bool) async throws {}
    func setRemoved(videoId: UUID, isRemoved: Bool) async throws {}
    func updateThumbnail(videoId: UUID, thumbnailPath: String?) async throws {}
    func delete(id: UUID) async throws {}
}
