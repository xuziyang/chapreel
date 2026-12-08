import ChapReelCore
import SwiftUI

struct CRHomeView: View {
    @Bindable var appState: AppState
    private let gridColumns = [GridItem(.adaptive(minimum: 220, maximum: 280), spacing: CRTheme.cardSpacingH)]

    var body: some View {
        let sections = appState.homeSections
        if appState.allVideos.isEmpty {
            CRLibraryEmptyState(isLibraryEmpty: true, emptyTitle: "开始观看", emptyDetail: "拖入视频文件或文件夹，或点击下方按钮导入本地视频",
                onImportVideo: { appState.presentOpenPanel() }, onImportFolder: { appState.presentLibraryFolderPanel() })
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: CRTheme.sectionSpacing) {
                    if !sections.continueWatching.isEmpty {
                        VStack(alignment: .leading, spacing: 14) {
                            sectionHeader(title: "继续观看", seeAllAction: nil)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(alignment: .top, spacing: CRTheme.cardSpacingH) {
                                    ForEach(sections.continueWatching) { CRVideoCard(appState: appState, video: $0, hoverKey: "home-continue-\($0.id)", showContinueWatchingDetails: true).frame(width: 296) }
                                }
                            }
                        }
                    }
                    if !sections.recentlyImported.isEmpty {
                        gridSection(title: "最近导入", videos: sections.recentlyImported, keyPrefix: "home-imported") { appState.librarySort = .added; appState.libraryFilter = .all }
                    }
                    if !sections.recentlyPlayed.isEmpty {
                        gridSection(title: "最近播放", videos: sections.recentlyPlayed, keyPrefix: "home-recent") { appState.librarySort = .recent; appState.libraryFilter = .recent }
                    }
                }.padding(.horizontal, CRTheme.contentPadding).padding(.top, 20).padding(.bottom, 28)
            }
        }
    }

    private func gridSection(title: String, videos: [VideoItem], keyPrefix: String, seeAllAction: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionHeader(title: title, seeAllAction: seeAllAction)
            LazyVGrid(columns: gridColumns, spacing: CRTheme.cardSpacingV) { ForEach(videos) { CRVideoCard(appState: appState, video: $0, hoverKey: "\(keyPrefix)-\($0.id)") } }
        }
    }

    private func sectionHeader(title: String, seeAllAction: (() -> Void)?) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(CRFont.sectionTitle).foregroundStyle(CRTheme.textPrimary); Spacer(minLength: 8)
            if let seeAllAction {
                Button(action: seeAllAction) {
                    HStack(spacing: 3) { Text("查看全部"); Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)) }.font(CRFont.bodySmall).foregroundStyle(CRTheme.textSecondary)
                }.buttonStyle(.plain)
            }
        }
    }
}
