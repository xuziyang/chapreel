import AppKit
import ChapReelCore
import SwiftUI

/// Left navigation sidebar: native vibrancy rail with Library, Local Folders, and playback queue.
struct CRSidebar: View {
    @Bindable var appState: AppState
    private var isPlayerMode: Bool { appState.selectedVideo != nil }
    private struct NavSpec { let filter: LibraryFilter; let icon: String; let title: String; let count: Int? }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if isPlayerMode { queueSection }
            ScrollView(.vertical, showsIndicators: false) { librarySection.padding(.bottom, 12) }
            if !isPlayerMode { footerStatus }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background {
            if isPlayerMode { CRTheme.playerSidebar }
            else { ZStack { CRVisualEffectView(material: .sidebar, blendingMode: .behindWindow); CRTheme.librarySidebar } }
        }
        .overlay(alignment: .trailing) { Rectangle().fill(CRTheme.hairline).frame(width: 0.5) }
    }

    private var queueSection: some View {
        let queue = appState.playbackQueue
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("当前播放列表 · \(queue.count)").font(CRFont.sidebarHeader).foregroundStyle(CRTheme.textTertiary)
                Spacer(minLength: 4)
                Image(systemName: "list.bullet").font(.system(size: 11, weight: .medium)).foregroundStyle(CRTheme.textTertiary).accessibilityHidden(true)
            }.padding(.horizontal, 8)
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(queue) { video in
                        CRQueueRow(
                            video: video, isSelected: appState.selectedVideo?.id == video.id,
                            isPlaying: appState.playerViewModel.playbackState.isPlaying,
                            hoverFlag: appState.hoverFlag(for: "queue-\(video.id)"),
                            onSelect: { Task { await appState.selectVideo(video) } },
                            onToggleFavorite: { Task { await appState.toggleFavorite(video) } }
                        ).contextMenu {
                            Button("在 Finder 中显示") { appState.revealInFinder(video) }
                            Button(video.isFavorite ? "取消收藏" : "收藏") { Task { await appState.toggleFavorite(video) } }
                            Divider()
                            CRRemoveVideoButton(appState: appState, video: video)
                        }
                    }
                }
            }.frame(maxHeight: 300)
        }.padding(.horizontal, 10).padding(.top, 12).padding(.bottom, 10)
    }

    private var librarySection: some View {
        let stats = appState.libraryStats
        let mainNav: [NavSpec] = [
            NavSpec(filter: .home, icon: "house", title: "首页", count: nil),
            NavSpec(filter: .all, icon: "play.square.stack", title: "全部视频", count: isPlayerMode ? nil : stats.total),
            NavSpec(filter: .recent, icon: "clock", title: "最近播放", count: isPlayerMode ? nil : (stats.recent > 0 ? stats.recent : nil)),
            NavSpec(filter: .favorites, icon: "star", title: "收藏夹", count: isPlayerMode ? nil : (stats.favorites > 0 ? stats.favorites : nil)),
            NavSpec(filter: .unwatched, icon: "eye.slash", title: "未观看", count: isPlayerMode ? nil : (stats.unwatched > 0 ? stats.unwatched : nil))
        ]

        return VStack(alignment: .leading, spacing: 2) {
            if isPlayerMode { Divider().overlay(CRTheme.hairline).padding(.bottom, 8) }
            sectionHeader("媒体库").padding(.horizontal, 8).padding(.bottom, 3)
            ForEach(mainNav, id: \.filter) { navRow(filter: $0.filter, icon: $0.icon, title: $0.title, count: $0.count) }

            HStack(spacing: 4) {
                sectionHeader("本地文件夹"); Spacer(minLength: 4)
                Button { appState.presentLibraryFolderPanel() } label: {
                    Label("添加本地文件夹", systemImage: "folder.badge.plus").labelStyle(.iconOnly)
                }.buttonStyle(CRIconButtonStyle(size: 26)).help("添加本地文件夹")
            }.padding(.horizontal, 8).padding(.top, 14).padding(.bottom, 3)

            if appState.libraryFolders.isEmpty {
                Button { appState.presentLibraryFolderPanel() } label: {
                    HStack(spacing: 8) { Image(systemName: "folder.badge.plus").font(.system(size: 12.5)).frame(width: 18); Text("添加本地文件夹…").font(CRFont.bodySmall); Spacer(minLength: 0) }
                        .foregroundStyle(CRTheme.textTertiary).padding(.horizontal, 8).frame(height: 28).contentShape(Rectangle())
                }.buttonStyle(.plain)
            } else {
                ForEach(appState.libraryFolders) { folder in
                    navRow(filter: .folder(folder.id), icon: "folder", title: folder.displayName, count: isPlayerMode ? nil : (appState.folderCounts[folder.id] ?? 0))
                        .contextMenu {
                            Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder.path)]) }
                            Divider()
                            Button("从媒体库移除", role: .destructive) { Task { await appState.removeLibraryFolder(folder) } }
                        }
                }
            }
        }.padding(.horizontal, 10).padding(.top, isPlayerMode ? 8 : 10)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title).font(CRFont.sidebarHeader).foregroundStyle(CRTheme.textTertiary).lineLimit(1)
    }

    private func navRow(filter: LibraryFilter, icon: String, title: String, count: Int?) -> some View {
        CRNavRow(icon: icon, title: title, count: count, isActive: !isPlayerMode && appState.libraryFilter == filter, hoverFlag: appState.hoverFlag(for: "nav-\(filter.hashValue)")) {
            appState.libraryFilter = filter; appState.selectedLibraryVideoId = nil
            if isPlayerMode { Task { await appState.returnToLibrary() } }
        }
    }

    private var footerStatus: some View {
        HStack(spacing: 6) {
            if appState.isLibraryRefreshing { ProgressView().controlSize(.mini).scaleEffect(0.75).accessibilityHidden(true) }
            else { Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(CRTheme.textSecondary).accessibilityHidden(true) }
            Text(appState.isLibraryRefreshing ? "本地媒体库 · 正在同步" : "本地媒体库 · 自动同步")
                .font(.system(size: 11)).foregroundStyle(CRTheme.textTertiary)
            Spacer(minLength: 0)
        }.padding(.horizontal, 14).padding(.vertical, 9).overlay(alignment: .top) { Rectangle().fill(CRTheme.hairline).frame(height: 0.5) }
    }
}

struct CRNavRow: View {
    let icon: String; let title: String; var count: Int? = nil; let isActive: Bool; @Bindable var hoverFlag: CRHoverFlag; let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).font(.system(size: 13, weight: isActive ? .medium : .regular)).foregroundStyle(isActive ? CRTheme.accentText : CRTheme.textSecondary).frame(width: 18)
                Text(title).font(isActive ? CRFont.bodyMedium : CRFont.body).foregroundStyle(isActive ? CRTheme.textPrimary : CRTheme.textSecondary).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 4)
                if let count { Text("\(count)").font(.system(size: 11).monospacedDigit()).foregroundStyle(CRTheme.textTertiary) }
            }
            .padding(.horizontal, 8).frame(height: 28)
            .background(isActive ? CRTheme.sidebarSelection : (hoverFlag.isHovered ? CRTheme.surfaceHover : Color.clear), in: RoundedRectangle(cornerRadius: CRTheme.radiusControl, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: CRTheme.radiusControl, style: .continuous))
        }.buttonStyle(.plain).accessibilityAddTraits(isActive ? .isSelected : [])
            .onHover { hoverFlag.isHovered = $0 }.animation(CRMotion.hover, value: hoverFlag.isHovered)
    }
}

struct CRQueueRow: View {
    let video: VideoItem; let isSelected: Bool; let isPlaying: Bool; @Bindable var hoverFlag: CRHoverFlag; let onSelect: () -> Void; let onToggleFavorite: () -> Void
    var body: some View {
        let progress = VideoWatchStatus.progressFraction(for: video)
        let tint: Color = progress >= 0.98 ? CRTheme.green.opacity(0.85) : (isSelected ? CRTheme.accent : (progress > 0.005 ? CRTheme.accent.opacity(0.65) : CRTheme.textTertiary.opacity(0.5)))
        HStack(alignment: .top, spacing: 8) {
            Button(action: onSelect) {
                HStack(alignment: .top, spacing: 8) {
                    ZStack(alignment: .center) {
                        CRThumbnail(path: video.thumbnailPath)
                        if isSelected {
                            Image(systemName: isPlaying ? "play.fill" : "pause.fill")
                                .font(.system(size: 11, weight: .semibold)).foregroundStyle(.white)
                                .frame(width: 23, height: 23).background(.black.opacity(0.72), in: Circle())
                        }
                    }.frame(width: 62, height: 36).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(video.title).font(.system(size: 12, weight: isSelected ? .medium : .regular))
                            .foregroundStyle(isSelected ? CRTheme.accentText : CRTheme.textPrimary).lineLimit(2).multilineTextAlignment(.leading)
                        CRProgressBar(value: progress, tint: tint, height: 3)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityLabel(video.title).accessibilityValue(isSelected ? (isPlaying ? "正在播放" : "当前视频，未播放") : "")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            Button(action: onToggleFavorite) {
                Label(video.isFavorite ? "取消收藏" : "收藏", systemImage: video.isFavorite ? "star.fill" : "star").labelStyle(.iconOnly)
            }.buttonStyle(CRIconButtonStyle(size: 26, tint: video.isFavorite ? CRTheme.gold : CRTheme.textSecondary))
                .accessibilityLabel("\(video.isFavorite ? "取消收藏" : "收藏")：\(video.title)")
                .help(video.isFavorite ? "取消收藏" : "收藏")
        }
        .padding(6)
        .crSurface(fill: isSelected ? CRTheme.card.opacity(0.92) : (hoverFlag.isHovered ? CRTheme.surfaceHover : Color.clear), radius: CRTheme.radiusCard, stroke: isSelected ? CRTheme.accent.opacity(0.45) : Color.clear)
        .onHover { hoverFlag.isHovered = $0 }
    }
}

struct CRThumbnail: View {
    let path: String?; var isSelected = false; var cornerRadius: CGFloat = 5
    var body: some View {
        let entry = CRThumbnailCache.entry(for: path)
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(CRTheme.thumbnailPlaceholder)
            if let image = entry?.image { Image(nsImage: image).resizable().aspectRatio(contentMode: .fill) }
            else { Image(systemName: isSelected ? "play.fill" : "film").font(.system(size: 14)).foregroundStyle(isSelected ? CRTheme.accent : CRTheme.textTertiary) }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).strokeBorder(CRTheme.thumbnailBorder, lineWidth: 0.5) }
    }
}

@MainActor @Observable final class CRThumbnailEntry { var image: NSImage? }

@MainActor enum CRThumbnailCache {
    private static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>(); c.countLimit = 250; c.totalCostLimit = 128 * 1024 * 1024; return c
    }()
    private static var entries: [String: CRThumbnailEntry] = [:], missingPaths: Set<String> = [], loadingPaths: Set<String> = []

    static func entry(for path: String?) -> CRThumbnailEntry? {
        guard let path, !path.isEmpty, !missingPaths.contains(path) else { return nil }
        if let cached = cache.object(forKey: path as NSString) {
            let entry = entries[path] ?? CRThumbnailEntry()
            if entry.image !== cached { entry.image = cached }
            entries[path] = entry; return entry
        }
        let entry = entries[path] ?? CRThumbnailEntry()
        if entries.count > 400 { entries.removeAll(keepingCapacity: true) }
        entries[path] = entry
        if !loadingPaths.contains(path) {
            loadingPaths.insert(path)
            Task.detached(priority: .utility) {
                let decoded = NSImage(contentsOfFile: path)
                let cost = decoded.map { Int($0.size.width * $0.size.height * 4) } ?? 0
                await MainActor.run {
                    loadingPaths.remove(path)
                    if let decoded { cache.setObject(decoded, forKey: path as NSString, cost: max(1, cost)); entries[path]?.image = decoded }
                    else { missingPaths.insert(path) }
                }
            }
        }
        return entry
    }
}

struct CRSidebarResizeHandle: View {
    @Bindable var appState: AppState
    var body: some View {
        Rectangle().fill(Color.clear).frame(width: 6).frame(maxHeight: .infinity).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1)
                .onChanged { NSCursor.resizeLeftRight.set(); appState.resizeSidebar(toTranslation: $0.translation.width) }
                .onEnded { _ in NSCursor.arrow.set(); appState.endSidebarResize() })
            .onContinuousHover { if case .active = $0 { NSCursor.resizeLeftRight.set() } else { NSCursor.arrow.set() } }
            .help("拖拽调整侧栏宽度").accessibilityLabel("调整侧栏宽度")
    }
}
