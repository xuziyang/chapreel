import ChapReelCore
import SwiftUI

struct CRWindowToolbar: ToolbarContent {
    @Bindable var appState: AppState
    private var isPlayerMode: Bool { appState.selectedVideo != nil }
    private var sidebarAction: String { appState.isLeftSidebarVisible ? "隐藏左侧边栏" : "显示左侧边栏" }
    private var inspectorAction: String { appState.isRightInspectorVisible ? "隐藏 AI 面板" : "显示 AI 面板" }

    var body: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button { withAnimation(CRMotion.layout) { appState.toggleLeftSidebar() } } label: {
                Label(sidebarAction, systemImage: "sidebar.left")
            }
            .help("\(sidebarAction) (⌘⌥S)")
            .accessibilityValue(appState.isLeftSidebarVisible ? "已显示" : "已隐藏")
        }
        if isPlayerMode {
            ToolbarItem(placement: .navigation) { Button { Task { await appState.returnToLibrary() } } label: { Label("返回媒体库", systemImage: "chevron.left") }.help("返回媒体库") }
            ToolbarItem(placement: .navigation) { Button { appState.presentOpenPanel() } label: { Label("导入", systemImage: "plus") }.help("导入视频或文件夹 (⌘O)") }
        } else {
            ToolbarItem(placement: .navigation) {
                Menu {
                    Button { appState.presentOpenPanel() } label: { Label("导入视频或文件夹…", systemImage: "film") }
                    Button { appState.presentLibraryFolderPanel() } label: { Label("添加本地文件夹…", systemImage: "folder.badge.plus") }
                } label: {
                    HStack(spacing: 4) { Image(systemName: "plus").font(.system(size: 12, weight: .medium)); Text("导入").font(CRFont.body) }.fixedSize()
                }.fixedSize().help("导入视频或添加本地文件夹 (⌘O)")
            }
        }
        if #available(macOS 26.0, *) { ToolbarSpacer(.flexible) }
        if isPlayerMode, let title = appState.selectedVideo?.title, !title.isEmpty {
            ToolbarItem(placement: .principal) { Text(title).font(CRFont.headline).foregroundStyle(CRTheme.textPrimary).lineLimit(1).truncationMode(.tail).frame(maxWidth: 340) }
            if #available(macOS 26.0, *) { ToolbarSpacer(.flexible) }
        } else {
            ToolbarItem(placement: .principal) { Spacer(minLength: 0) }
        }
        if !isPlayerMode {
            ToolbarItem(placement: .primaryAction) {
                CRToolbarSearchField(text: $appState.librarySearchQuery, placeholder: "搜索视频或文件夹…", focusNonce: appState.librarySearchFocusNonce)
                    .frame(width: min(240, max(145, appState.toolbarWindowWidth * 0.18))).padding(.trailing, 4)
            }
            if #available(macOS 26.0, *) { ToolbarSpacer(.fixed) }
        }
        ToolbarItem(placement: .primaryAction) { CRJobStatusButton(appState: appState) }
        ToolbarItem(placement: .primaryAction) { Button { appState.openSettings() } label: { Label("设置", systemImage: "gearshape") }.help("设置：外观、本地 ASR 与 AI 模型 (⌘,)") }
        if isPlayerMode {
            ToolbarItem(placement: .primaryAction) {
                Button { withAnimation(CRMotion.layout) { appState.toggleRightInspector() } } label: {
                    Label(inspectorAction, systemImage: "sidebar.right")
                        .foregroundStyle(appState.isRightInspectorVisible ? CRTheme.accentText : CRTheme.textSecondary)
                }
                .help("\(inspectorAction) (⌘\\)")
                .accessibilityValue(appState.isRightInspectorVisible ? "已显示" : "已隐藏")
            }
        }
    }
}

struct CRJobStatusButton: View {
    @Bindable var appState: AppState
    private var hud: JobHUDViewModel { appState.jobHUDViewModel }
    var body: some View {
        let activeCount = hud.activeJobs.count
        let failedCount = hud.jobs.count { $0.status == .failed }
        Button { hud.isPopoverPresented.toggle() } label: {
            HStack(spacing: 5) {
                if activeCount > 0 {
                    ProgressView().controlSize(.small).scaleEffect(0.72).frame(width: 12, height: 12).accessibilityHidden(true)
                } else {
                    Image(systemName: "list.bullet.clipboard").font(.system(size: 12, weight: .medium))
                }
                Text(activeCount > 0 ? "转录字幕任务 \(activeCount)" : "转录字幕任务")
                    .font(CRFont.bodySmallMedium)
                if failedCount > 0 {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                        Text("\(failedCount) 失败")
                    }.font(CRFont.bodySmall).foregroundStyle(CRTheme.red)
                }
            }.fixedSize(horizontal: true, vertical: false).lineLimit(1).padding(.horizontal, 4)
        }
        .help("查看后台转录字幕任务")
        .accessibilityLabel("后台转录字幕任务")
        .accessibilityValue("\(activeCount) 个进行中，\(failedCount) 个失败")
        .popover(isPresented: $appState.jobHUDViewModel.isPopoverPresented, arrowEdge: .bottom) { CRJobPanel(appState: appState, hudVM: hud) }
    }
}
