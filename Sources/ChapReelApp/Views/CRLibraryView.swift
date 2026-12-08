import ChapReelCore
import SwiftUI

struct CRLibraryBrowser: View {
    @Bindable var appState: AppState
    private let gridColumns = [GridItem(.adaptive(minimum: 220, maximum: 280), spacing: CRTheme.cardSpacingH)]
    private var hasSearchQuery: Bool { !appState.librarySearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        Group {
            if appState.libraryFilter == .home && !hasSearchQuery { CRHomeView(appState: appState) } else { filteredLibraryView }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).background(CRTheme.windowBackground)
    }

    private var filteredLibraryView: some View {
        let videos = appState.displayedLibraryVideos
        return VStack(alignment: .leading, spacing: 0) {
            if !appState.allVideos.isEmpty { header(count: videos.count) }
            if videos.isEmpty { emptyState }
            else if appState.libraryViewMode == .grid {
                ScrollView {
                    LazyVGrid(columns: gridColumns, spacing: CRTheme.cardSpacingV) {
                        ForEach(videos) { CRVideoCard(appState: appState, video: $0, hoverKey: "grid-\($0.id)") }
                    }.padding(.horizontal, CRTheme.contentPadding).padding(.bottom, 28)
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(videos) { CRLibraryListRow(appState: appState, video: $0, hoverKey: "list-\($0.id)") }
                    }.padding(.horizontal, CRTheme.contentPadding).padding(.bottom, 28)
                }
            }
        }
    }

    private func header(count: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(appState.libraryFilter == .home && hasSearchQuery ? "搜索结果" : appState.libraryFilterTitle)
                .font(CRFont.pageTitle).foregroundStyle(CRTheme.textPrimary)
            Text("\(count) 个视频").font(CRFont.bodySmall).foregroundStyle(CRTheme.textSecondary)
            Spacer(minLength: 8)
            CRDropdownButton(title: appState.librarySort.label, accessibilityName: "媒体库排序", fill: CRTheme.controlFill) {
                ForEach(LibrarySort.allCases) { sort in Button { appState.librarySort = sort } label: { Label(sort.label, systemImage: sort.icon) } }
            }.accessibilityValue(appState.librarySort.label)
            HStack(spacing: 2) {
                ForEach(LibraryViewMode.allCases) { mode in
                    let selected = appState.libraryViewMode == mode
                    Button { withAnimation(CRMotion.hover) { appState.libraryViewMode = mode } } label: {
                        Label(mode.label, systemImage: mode.icon).labelStyle(.iconOnly).font(.system(size: 13, weight: .medium))
                            .foregroundStyle(selected ? CRTheme.accentText : CRTheme.textSecondary).frame(width: 30, height: 26)
                            .background(selected ? CRTheme.card : Color.clear, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).help(mode.label).accessibilityAddTraits(selected ? .isSelected : [])
                }
            }.padding(2).crSurface(fill: CRTheme.controlFill, radius: CRTheme.radiusControl, lineWidth: 0.5)
        }.padding(.horizontal, CRTheme.contentPadding).padding(.top, 20).padding(.bottom, 16)
    }

    private var emptyState: some View {
        let isEmpty = appState.allVideos.isEmpty
        let title: String = if isEmpty { "开始观看" } else if hasSearchQuery { "未找到匹配视频" } else {
            switch appState.libraryFilter {
            case .favorites: "暂无收藏视频"; case .recent: "暂无最近播放记录"; case .unwatched: "没有未观看的视频"
            default: "此分组暂无视频"
            }
        }
        let detail = isEmpty ? "拖入视频文件或文件夹，或按 ⌘O 导入"
            : (hasSearchQuery ? "尝试更换搜索关键词，或清空搜索框。" : "切换其他媒体库分类，或导入新的本地视频。")
        return CRLibraryEmptyState(
            isLibraryEmpty: isEmpty, icon: emptyIcon(isLibraryEmpty: isEmpty), emptyTitle: title, emptyDetail: detail,
            onImportVideo: { appState.presentOpenPanel() }, onImportFolder: { appState.presentLibraryFolderPanel() }
        )
    }

    private func emptyIcon(isLibraryEmpty: Bool) -> String {
        if isLibraryEmpty { return "film.stack" }
        if hasSearchQuery { return "magnifyingglass" }
        return switch appState.libraryFilter {
        case .favorites: "star"
        case .unwatched: "eye.slash"
        case .recent: "clock"
        case .folder: "folder"
        default: "film.stack"
        }
    }
}

struct CRLibraryEmptyState: View {
    let isLibraryEmpty: Bool; var icon = "film.stack"; let emptyTitle: String; let emptyDetail: String; let onImportVideo: () -> Void; let onImportFolder: () -> Void
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 32, weight: .light)).foregroundStyle(CRTheme.textTertiary).accessibilityHidden(true)
            Text(emptyTitle).font(CRFont.titleMedium).foregroundStyle(CRTheme.textPrimary)
            Text(emptyDetail).font(CRFont.body).foregroundStyle(CRTheme.textSecondary).multilineTextAlignment(.center)
            if isLibraryEmpty {
                Text("支持 MP4 · MKV · MOV · AVI · WebM · SRT · VTT · ASS").font(CRFont.mono).foregroundStyle(CRTheme.textTertiary).padding(.top, 2)
                HStack(spacing: 10) {
                    Button(action: onImportVideo) { HStack(spacing: 5) { Image(systemName: "plus").font(.system(size: 11, weight: .semibold)); Text("导入视频") } }
                        .buttonStyle(CRPrimaryButtonStyle(height: CRTheme.controlHeightLarge, horizontalPadding: 14))
                    Button(action: onImportFolder) { HStack(spacing: 5) { Image(systemName: "folder.badge.plus").font(.system(size: 11, weight: .medium)); Text("添加文件夹") } }
                        .buttonStyle(CRSecondaryButtonStyle(height: CRTheme.controlHeightLarge, horizontalPadding: 14))
                }.padding(.top, 6)
            }
        }.frame(maxWidth: 440).frame(maxWidth: .infinity, maxHeight: .infinity).padding(32)
    }
}
