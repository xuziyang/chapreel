import AppKit
import ChapReelCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var appState: AppState?
    func applicationDidFinishLaunching(_ notification: Notification) {
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let logPath = AppLog.defaultLogFileURL.path
        AppLog.app.info("ChapReel launched on macOS \(osVersion); logFile=\(logPath)")
        NSApp.setActivationPolicy(.regular)
        if let iconURL = Bundle.module.url(forResource: "AppIcon", withExtension: "icns"),
           let icon = NSImage(contentsOf: iconURL) {
            NSApp.applicationIconImage = icon
        }
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationWillTerminate(_ notification: Notification) {
        AppLog.app.info("ChapReel terminating")
        appState?.handleAppWillTerminateSync()
        AppLog.flush()
    }
}

@main
struct ChapReelApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let appState = AppState.makeDefault()

    var body: some Scene {
        WindowGroup {
            MainWindowView(appState: appState)
                .frame(minWidth: appState.isFloatingMiniPlayer ? 360 : 920, minHeight: appState.isFloatingMiniPlayer ? 230 : 600)
                .task { appDelegate.appState = appState; await appState.bootstrap() }
        }
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands {
            CommandGroup(replacing: .appSettings) { Button("设置...") { appState.openSettings() }.keyboardShortcut(",", modifiers: [.command]) }
            CommandGroup(replacing: .newItem) {
                Button("导入视频或文件夹...") { appState.presentOpenPanel() }.keyboardShortcut("o", modifiers: [.command])
                Button("添加本地文件夹...") { appState.presentLibraryFolderPanel() }.keyboardShortcut("o", modifiers: [.command, .option])
            }
            CommandGroup(after: .sidebar) {
                Button(appState.isLeftSidebarVisible ? "隐藏左侧边栏" : "显示左侧边栏") { withAnimation(CRMotion.layout) { appState.toggleLeftSidebar() } }
                    .keyboardShortcut("s", modifiers: [.command, .option])
                Button(appState.isRightInspectorVisible ? "隐藏 AI 面板" : "显示 AI 面板") { withAnimation(CRMotion.layout) { appState.toggleRightInspector() } }
                    .keyboardShortcut("\\", modifiers: [.command])
                Divider()
                Button("首页") { navigateLibrary(to: .home) }.keyboardShortcut("1", modifiers: [.command])
                Button("全部视频") { navigateLibrary(to: .all) }.keyboardShortcut("2", modifiers: [.command])
                Button("最近播放") { navigateLibrary(to: .recent) }.keyboardShortcut("3", modifiers: [.command])
                Button("收藏夹") { navigateLibrary(to: .favorites) }.keyboardShortcut("4", modifiers: [.command])
                Button("未观看") { navigateLibrary(to: .unwatched) }.keyboardShortcut("5", modifiers: [.command])
                Divider()
                Button(appState.isFloatingMiniPlayer ? "恢复主窗口" : "打开迷你悬浮窗") {
                    withAnimation(CRMotion.layout) { appState.toggleFloatingMiniPlayer() }
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(appState.selectedVideo == nil && !appState.isFloatingMiniPlayer)

                Menu("外观主题") {
                    ForEach(AppAppearanceMode.allCases) { mode in
                        Button { appState.setAppearanceMode(mode) } label: {
                            HStack { Text(mode.label); if appState.appearanceMode == mode { Image(systemName: "checkmark") } }
                        }
                    }
                }
            }
            CommandMenu("播放") {
                Button(appState.playerViewModel.playbackState.isPlaying ? "暂停" : "播放") { Task { await appState.playerViewModel.togglePlayPause() } }
                    .disabled(appState.selectedVideo == nil)
                Divider()
                Button("上一个视频") { Task { await appState.playPrevious() } }
                Button("下一个视频") { Task { await appState.playNext() } }
                Divider()
                Button("上一章节 (⇧←)") { Task { await appState.jumpToPreviousChapter() } }.disabled(appState.analysisViewModel.chapters.isEmpty)
                Button("下一章节 (⇧→)") { Task { await appState.jumpToNextChapter() } }.disabled(appState.analysisViewModel.chapters.isEmpty)
                Divider()
                Button("重置倍速 (1.0x)") { Task { await appState.playerViewModel.setRate(1.0) } }
                Button(appState.isFullscreen ? "退出全屏 (F)" : "进入全屏 (F)") { appState.toggleFullscreen() }
                    .disabled(appState.isFloatingMiniPlayer)
                Divider()
                Button("搜索（媒体库 / 当前视频字幕）") {
                    if appState.selectedVideo == nil { appState.focusLibrarySearch() } else { appState.focusSubtitleSearch() }
                }
                .keyboardShortcut("f", modifiers: [.command])
            }
        }
    }

    private func navigateLibrary(to filter: LibraryFilter) {
        appState.libraryFilter = filter; appState.selectedLibraryVideoId = nil
        if appState.selectedVideo != nil { Task { await appState.returnToLibrary() } }
    }
}
