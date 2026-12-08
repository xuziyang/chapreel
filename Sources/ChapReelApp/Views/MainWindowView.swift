import AppKit
import ChapReelCore
import SwiftUI
import UniformTypeIdentifiers

private extension AppAppearanceMode {
    var colorScheme: ColorScheme? { switch self { case .system: nil; case .light: .light; case .dark: .dark } }
}

struct MainWindowView: View {
    @Bindable var appState: AppState

    var body: some View {
        standardLayout
            .background(CRTheme.windowBackground)
            .preferredColorScheme(appState.appearanceMode.colorScheme)
            .navigationTitle(appState.selectedVideo?.title ?? "")
            .toolbar { if !appState.isFloatingMiniPlayer { CRWindowToolbar(appState: appState) } }
            .toolbar(appState.isFloatingMiniPlayer ? .hidden : .visible, for: .windowToolbar)
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeMainNotification)) {
                appState.updateFullscreenState(for: $0.object as? NSWindow)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) {
                appState.updateFullscreenState(for: $0.object as? NSWindow)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) {
                appState.updateFullscreenState(for: $0.object as? NSWindow)
            }
            .sheet(isPresented: $appState.subtitleViewModel.isSettingsSheetPresented) { CRSettingsSheet(appState: appState, subtitleVM: appState.subtitleViewModel, analysisVM: appState.analysisViewModel) }
            .sheet(isPresented: $appState.analysisViewModel.isCloudConsentSheetPresented) { CRCloudConsentSheet(analysisVM: appState.analysisViewModel) }
    }

    private var standardLayout: some View {
        VStack(spacing: 0) {
            if !appState.isFloatingMiniPlayer, let dbError = appState.databaseError {
                HStack(spacing: 8) {
                    Image(systemName: "externaldrive.badge.exclamationmark").foregroundStyle(CRTheme.amber)
                    Text("本地数据库警告：\(dbError)").font(CRFont.bodySmall).foregroundStyle(CRTheme.textPrimary).lineLimit(2); Spacer()
                    Button("忽略") { appState.databaseError = nil }.buttonStyle(CRSecondaryButtonStyle(height: 24))
                }.padding(.horizontal, 12).padding(.vertical, 8).background(CRTheme.amber.opacity(0.14))
            }
            HStack(spacing: 0) {
                if !appState.isFloatingMiniPlayer, appState.isLeftSidebarVisible {
                    CRSidebar(appState: appState).frame(width: appState.leftSidebarWidth).transition(.move(edge: .leading))
                    CRSidebarResizeHandle(appState: appState)
                }
                if appState.selectedVideo == nil { CRLibraryBrowser(appState: appState).frame(maxWidth: .infinity, maxHeight: .infinity) }
                else {
                    CRPlayerStage(appState: appState, playerVM: appState.playerViewModel).frame(maxWidth: .infinity, maxHeight: .infinity)
                    if !appState.isFloatingMiniPlayer, appState.isRightInspectorVisible { CRInspector(appState: appState).frame(width: 380).transition(.move(edge: .trailing)) }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background { GeometryReader { proxy in Color.clear.onAppear { appState.toolbarWindowWidth = proxy.size.width }.onChange(of: proxy.size.width) { _, w in appState.toolbarWindowWidth = w } } }
        .overlay {
            if appState.isDropTargeted {
                ZStack {
                    CRTheme.windowBackground.opacity(0.65)
                    RoundedRectangle(cornerRadius: CRTheme.radiusPanel, style: .continuous).strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [7, 5])).foregroundStyle(CRTheme.accent).padding(16)
                    VStack(spacing: 8) { Image(systemName: "arrow.down.doc").font(.system(size: 28, weight: .light)).foregroundStyle(CRTheme.accent); Text("松开以导入视频或文件夹").font(CRFont.headline).foregroundStyle(CRTheme.textPrimary) }
                }.allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $appState.isDropTargeted) { providers in
            let valid = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
            guard !valid.isEmpty else { return false }
            Task {
                var urls: [URL] = []
                for p in valid { if let url = await loadFileURL(from: p) { urls.append(url) } }
                if !urls.isEmpty { await appState.importFilesAndFolders(urls: urls) }
            }
            return true
        }
    }

    private func loadFileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { cont in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) { cont.resume(returning: url) }
                else { cont.resume(returning: item as? URL) }
            }
        }
    }
}
