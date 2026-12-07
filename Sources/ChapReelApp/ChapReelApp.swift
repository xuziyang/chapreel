import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var appState: AppState?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard let appState else { return }
        let semaphore = DispatchSemaphore(value: 0)
        Task { @MainActor in
            await appState.handleAppWillTerminate()
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 1.5)
    }
}

@main
struct ChapReelApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let appState = AppState.makeDefault()

    var body: some Scene {
        WindowGroup("ChapReel") {
            MainWindowView(appState: appState)
                .frame(
                    minWidth: appState.isFloatingMiniPlayer ? 360 : 960,
                    minHeight: appState.isFloatingMiniPlayer ? 230 : 600
                )
                .task {
                    appDelegate.appState = appState
                    await appState.bootstrap()
                }
        }
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("设置...") {
                    appState.openSettings()
                }
                .keyboardShortcut(",", modifiers: [.command])
            }

            CommandGroup(replacing: .newItem) {
                Button("打开视频或文件夹...") {
                    appState.presentOpenPanel()
                }
                .keyboardShortcut("o", modifiers: [.command])

                Button("加载外部字幕...") {
                    appState.presentSubtitleOpenPanel()
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(appState.selectedVideo == nil)
            }

            CommandGroup(after: .sidebar) {
                Button(appState.isLeftSidebarVisible ? "隐藏左侧边栏" : "显示左侧边栏") {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        appState.toggleLeftSidebar()
                    }
                }
                .keyboardShortcut("s", modifiers: [.command, .option])

                Button(appState.isRightInspectorVisible ? "隐藏 AI 面板" : "显示 AI 面板") {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        appState.toggleRightInspector()
                    }
                }
                .keyboardShortcut("\\", modifiers: [.command])

                Divider()

                Button(appState.isFloatingMiniPlayer ? "退出画中画 (恢复标准窗口)" : "切换画中画 (置顶迷你窗口)") {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        appState.toggleFloatingMiniPlayer()
                    }
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])

                Menu("外观主题") {
                    ForEach(AppAppearanceMode.allCases) { mode in
                        Button {
                            appState.setAppearanceMode(mode)
                        } label: {
                            HStack {
                                Text(mode.label)
                                if appState.appearanceMode == mode {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            }

            CommandMenu("播放") {
                Button(appState.playerViewModel.playbackState.isPlaying ? "暂停" : "播放") {
                    Task { await appState.playerViewModel.togglePlayPause() }
                }
                .disabled(appState.selectedVideo == nil)

                Divider()

                Button("上一个视频") {
                    Task { await appState.playPrevious() }
                }
                Button("下一个视频") {
                    Task { await appState.playNext() }
                }

                Divider()

                Button("上一章节 (⇧←)") {
                    Task { await appState.jumpToPreviousChapter() }
                }
                .disabled(appState.analysisViewModel.chapters.isEmpty)

                Button("下一章节 (⇧→)") {
                    Task { await appState.jumpToNextChapter() }
                }
                .disabled(appState.analysisViewModel.chapters.isEmpty)

                Divider()

                Button("重置倍速 (1.0x)") {
                    Task { await appState.playerViewModel.setRate(1.0) }
                }
                Button("进入/退出全屏") {
                    appState.toggleFullscreen()
                }

                Divider()

                Button("搜索当前视频字幕") {
                    appState.focusSubtitleSearch()
                }
                .keyboardShortcut("f", modifiers: [.command])
                .disabled(appState.selectedVideo == nil)
            }
        }
    }
}
