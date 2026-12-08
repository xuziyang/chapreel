import ChapReelCore
import SwiftUI

/// Borderless 16:9 video card shared by Library grid and Home shelves.
struct CRVideoCard: View {
    @Bindable var appState: AppState
    let video: VideoItem
    let hoverKey: String
    var showContinueWatchingDetails = false

    private var badge: LibraryBadge? { appState.libraryBadges[video.id] }
    private var progressFraction: Double { VideoWatchStatus.progressFraction(for: video) }

    var body: some View {
        let hoverFlag = appState.hoverFlag(for: hoverKey)
        VStack(alignment: .leading, spacing: showContinueWatchingDetails ? 9 : 8) {
            CRVideoCoverView(appState: appState, video: video, hoverFlag: hoverFlag, isSelected: appState.selectedLibraryVideoId == video.id, progressFraction: progressFraction, largePlayButton: showContinueWatchingDetails)
            VStack(alignment: .leading, spacing: showContinueWatchingDetails ? 4 : 3) {
                Text(video.title).font(CRFont.cardTitle).foregroundStyle(CRTheme.textPrimary).lineLimit(2).truncationMode(.tail)
                    .multilineTextAlignment(.leading).help(video.crFileName)
                if showContinueWatchingDetails {
                    if let chapters = badge?.chapters, !chapters.isEmpty, let ch = VideoWatchStatus.currentChapter(for: video.lastPositionMs, in: chapters) {
                        HStack(spacing: 4) { Image(systemName: CRMediaIcon.chapters).accessibilityHidden(true).font(.system(size: 10, weight: .medium)); Text(ch.title).lineLimit(1).truncationMode(.tail) }
                            .font(CRFont.meta).foregroundStyle(CRTheme.textSecondary)
                    }
                    HStack(spacing: 8) {
                        let rem = VideoWatchStatus.formatRemainingDuration(VideoWatchStatus.remainingDurationMs(for: video))
                        Text(rem.isEmpty ? "已看 \(TimestampFormatter.formatDisplay(video.lastPositionMs))" : "\(rem) · \(Int((progressFraction * 100).rounded()))%")
                            .font(CRFont.meta).foregroundStyle(CRTheme.textSecondary).lineLimit(1)
                        Spacer(minLength: 4)
                        Button { Task { await appState.selectVideo(video) } } label: {
                            HStack(spacing: 4) { Image(systemName: "play.fill").font(.system(size: 9, weight: .semibold)); Text("继续播放").font(.system(size: 11.5, weight: .medium)) }
                                .foregroundStyle(CRTheme.textPrimary).padding(.horizontal, 8).frame(height: 22).crSurface(fill: CRTheme.controlFill, radius: CRTheme.radiusControl, lineWidth: 0.5)
                        }.buttonStyle(.plain)
                    }
                } else {
                    Text(CRVideoMetaFormatter.secondaryText(for: video, folderName: appState.folderNamesByVideoId[video.id]))
                        .font(CRFont.meta).foregroundStyle(CRTheme.textSecondary).lineLimit(1).truncationMode(.tail)
                }
                CRVideoAIStatusLine(badge: badge, activeJob: appState.activeJobByVideoId[video.id], failedJob: appState.failedJobByVideoId[video.id]).padding(.top, 1)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .modifier(CRLibraryItemInteraction(appState: appState, video: video, hoverFlag: hoverFlag))
        .accessibilityElement(children: .contain).accessibilityLabel(video.title)
    }
}

/// Clean borderless list row used when library view mode is `.list`.
struct CRLibraryListRow: View {
    @Bindable var appState: AppState; let video: VideoItem; let hoverKey: String
    var body: some View {
        let hoverFlag = appState.hoverFlag(for: hoverKey)
        let isSelected = appState.selectedLibraryVideoId == video.id
        let progress = VideoWatchStatus.progressFraction(for: video)
        HStack(spacing: 12) {
            ZStack(alignment: .bottom) {
                CRThumbnail(path: video.thumbnailPath, isSelected: isSelected, cornerRadius: 6)
                if progress > 0.005 { CRProgressBar(value: progress, tint: CRTheme.accent, height: 3) }
            }.frame(width: 112, height: 63).clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                Text(video.title).font(CRFont.cardTitle).foregroundStyle(CRTheme.textPrimary).lineLimit(1).truncationMode(.tail)
                    .help(video.crFileName)
                HStack(spacing: 8) {
                    Text(CRVideoMetaFormatter.secondaryText(for: video, folderName: appState.folderNamesByVideoId[video.id], listStyle: true))
                        .font(CRFont.meta).foregroundStyle(CRTheme.textSecondary).lineLimit(1)
                    CRVideoAIStatusLine(badge: appState.libraryBadges[video.id], activeJob: appState.activeJobByVideoId[video.id], failedJob: appState.failedJobByVideoId[video.id])
                }
            }
            Spacer(minLength: 10)
            HStack(spacing: 4) {
                Button { Task { await appState.selectVideo(video) } } label: {
                    Label("播放", systemImage: "play.fill").labelStyle(.iconOnly)
                }.buttonStyle(CRIconButtonStyle()).accessibilityLabel("播放：\(video.title)").help("播放")
                Button { Task { await appState.toggleFavorite(video) } } label: {
                    Label(video.isFavorite ? "取消收藏" : "收藏", systemImage: video.isFavorite ? "star.fill" : "star").labelStyle(.iconOnly)
                }.buttonStyle(CRIconButtonStyle(tint: video.isFavorite ? CRTheme.gold : CRTheme.textSecondary))
                    .accessibilityLabel("\(video.isFavorite ? "取消收藏" : "收藏")：\(video.title)")
                    .help(video.isFavorite ? "取消收藏" : "收藏")
                CRMenuTrigger(title: "更多操作：\(video.title)") { CRVideoContextMenu(appState: appState, video: video) } label: {
                    Image(systemName: "ellipsis").font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(CRTheme.textSecondary).frame(width: 28, height: 28)
                }.help("更多操作")
            }
            if video.durationMs > 0 {
                Text(TimestampFormatter.formatDisplay(video.durationMs)).font(CRFont.mono).foregroundStyle(CRTheme.textSecondary).frame(minWidth: 54, alignment: .trailing)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(isSelected ? CRTheme.sidebarSelection : (hoverFlag.isHovered ? CRTheme.surfaceHover : Color.clear), in: RoundedRectangle(cornerRadius: CRTheme.radiusCard, style: .continuous))
        .modifier(CRLibraryItemInteraction(appState: appState, video: video, hoverFlag: hoverFlag))
    }
}

private struct CRLibraryItemInteraction: ViewModifier {
    @Bindable var appState: AppState; let video: VideoItem; @Bindable var hoverFlag: CRHoverFlag
    func body(content: Content) -> some View {
        content.contentShape(Rectangle()).onHover { hoverFlag.isHovered = $0 }
            .onTapGesture(count: 2) { Task { await appState.selectVideo(video) } }
            .onTapGesture(count: 1) { appState.selectedLibraryVideoId = video.id }
            .contextMenu { CRVideoContextMenu(appState: appState, video: video) }
    }
}

private extension VideoItem {
    var crFileName: String {
        let name = URL(fileURLWithPath: filePath).lastPathComponent
        return name.isEmpty ? title : name
    }
}

private struct CRVideoCoverView: View {
    @Bindable var appState: AppState; let video: VideoItem; @Bindable var hoverFlag: CRHoverFlag
    let isSelected: Bool; let progressFraction: Double; let largePlayButton: Bool

    var body: some View {
        let insetPad: CGFloat = largePlayButton ? 8 : 7
        Color.clear.aspectRatio(16.0 / 9.0, contentMode: .fit)
            .overlay { CRThumbnail(path: video.thumbnailPath, isSelected: isSelected, cornerRadius: 0) }
            .overlay {
                if hoverFlag.isHovered { Color.black.opacity(0.22).allowsHitTesting(false) }
                if !largePlayButton { playButton }
            }
            .overlay(alignment: .topTrailing) {
                coverActions.padding(insetPad)
            }
            .overlay(alignment: .bottomTrailing) {
                if video.durationMs > 0 {
                    Text(TimestampFormatter.formatDisplay(video.durationMs)).font(.system(size: 10.5, weight: .medium, design: .monospaced)).foregroundStyle(.white)
                        .padding(.horizontal, 5).padding(.vertical, 2).background(Color.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .padding(.trailing, insetPad).padding(.bottom, progressFraction > 0.005 ? insetPad + 2 : insetPad)
                }
            }
            .overlay(alignment: .bottom) { if progressFraction > 0.005 { CRProgressBar(value: progressFraction, tint: CRTheme.accent, height: 3) } }
            .clipShape(RoundedRectangle(cornerRadius: CRTheme.radiusCard, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: CRTheme.radiusCard, style: .continuous).strokeBorder(isSelected ? CRTheme.accent : CRTheme.thumbnailBorder, lineWidth: isSelected ? 2 : 0.5) }
            .animation(CRMotion.hover, value: hoverFlag.isHovered)
    }

    private var playButton: some View {
        Button { Task { await appState.selectVideo(video) } } label: {
            Label("播放", systemImage: "play.fill").labelStyle(.iconOnly)
                .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                .offset(x: 1).frame(width: 34, height: 34)
                .background(.black.opacity(hoverFlag.isHovered ? 0.74 : 0.58), in: Circle())
                .overlay { Circle().strokeBorder(.white.opacity(0.24), lineWidth: 0.5) }
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel("播放：\(video.title)").help("播放")
    }

    private var coverActions: some View {
        HStack(spacing: 6) {
            Button { Task { await appState.toggleFavorite(video) } } label: {
                Label(video.isFavorite ? "取消收藏" : "收藏", systemImage: video.isFavorite ? "star.fill" : "star").labelStyle(.iconOnly)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(video.isFavorite ? Color(red: 1, green: 0.84, blue: 0.04) : .white)
                    .frame(width: 28, height: 28).background(.black.opacity(0.66), in: Circle())
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("\(video.isFavorite ? "取消收藏" : "收藏")：\(video.title)")
                .help(video.isFavorite ? "取消收藏" : "收藏")
            CRMenuTrigger(title: "更多操作：\(video.title)") { CRVideoContextMenu(appState: appState, video: video) } label: {
                Image(systemName: "ellipsis").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: 28, height: 28).background(.black.opacity(0.66), in: Circle())
            }.help("更多操作")
        }
    }

}

private enum CRVideoMetaFormatter {
    static func secondaryText(for video: VideoItem, folderName: String?, listStyle: Bool = false) -> String {
        var parts: [String] = []
        if VideoWatchStatus.isCompleted(video) { parts.append("已看完") }
        else if video.lastPositionMs > 0 { parts.append("已看 \(TimestampFormatter.formatDisplay(video.lastPositionMs))") }
        else if !listStyle, let folderName { return folderName }
        else { parts.append("未观看") }
        if let folderName { parts.append(folderName) }
        return parts.joined(separator: " · ")
    }
}

struct CRVideoAIStatusLine: View {
    let badge: LibraryBadge?; let activeJob: AIJob?; let failedJob: AIJob?
    var body: some View {
        if let activeJob {
            HStack(spacing: 5) {
                ProgressView().controlSize(.mini).scaleEffect(0.6)
                Text("\(CRJobLabels.title(for: activeJob.jobType)) · \(Int((activeJob.progress * 100).rounded()))%").font(CRFont.meta).foregroundStyle(CRTheme.accentText).lineLimit(1)
            }
        } else if failedJob != nil {
            HStack(spacing: 4) { Image(systemName: "exclamationmark.triangle").font(.system(size: 10.5, weight: .medium)); Text("AI 任务失败").font(CRFont.meta).lineLimit(1) }.foregroundStyle(CRTheme.red)
        } else if let badge, badge.hasSubtitles || badge.chapterCount > 0 || badge.hasSummary {
            let items: [(String, String)] = (badge.hasSubtitles ? [(CRMediaIcon.subtitles, "字幕")] : [])
                + (badge.chapterCount > 0 ? [(CRMediaIcon.chapters, "\(badge.chapterCount) 章节")] : [])
                + (badge.hasSummary ? [(CRMediaIcon.summary, "总结")] : [])
            HStack(spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { idx, item in
                    if idx > 0 { Text("·").font(CRFont.meta).foregroundStyle(CRTheme.textTertiary) }
                    HStack(spacing: 3) { Image(systemName: item.0).font(.system(size: 10)); Text(item.1).font(CRFont.meta) }.foregroundStyle(CRTheme.textSecondary)
                }
            }.lineLimit(1)
        }
    }
}

struct CRVideoContextMenu: View {
    @Bindable var appState: AppState; let video: VideoItem
    private var badge: LibraryBadge? { appState.libraryBadges[video.id] }
    var body: some View {
        Button { Task { await appState.selectVideo(video) } } label: { Label(VideoWatchStatus.isInProgress(video) ? "继续播放" : "播放", systemImage: "play.fill") }
        Button { Task { await appState.toggleFavorite(video) } } label: { Label(video.isFavorite ? "取消收藏" : "收藏", systemImage: video.isFavorite ? "star.slash" : "star") }
        Divider()
        if badge?.hasSubtitles == true { Button { Task { await appState.openVideo(video, inspectorTab: .subtitles) } } label: { Label("查看字幕", systemImage: CRMediaIcon.subtitles) } }
        else { Button { Task { await appState.startTranscription(for: video) } } label: { Label("生成 AI 字幕", systemImage: CRMediaIcon.subtitles) } }
        if let count = badge?.chapterCount, count > 0 { Button { Task { await appState.openVideo(video, inspectorTab: .chapters) } } label: { Label("查看章节 (\(count))", systemImage: CRMediaIcon.chapters) } }
        else if badge?.hasSubtitles == true { Button { Task { await appState.startChaptersGeneration(for: video) } } label: { Label("生成智能章节", systemImage: CRMediaIcon.chapters) } }
        if badge?.hasSummary == true { Button { Task { await appState.openVideo(video, inspectorTab: .summary) } } label: { Label("查看内容总结", systemImage: CRMediaIcon.summary) } }
        else if badge?.hasSubtitles == true { Button { Task { await appState.startSummaryGeneration(for: video) } } label: { Label("生成内容总结", systemImage: CRMediaIcon.summary) } }
        if let failedJob = appState.failedJobByVideoId[video.id] { Button { Task { await appState.retryJob(failedJob) } } label: { Label("重试失败的 AI 任务", systemImage: "arrow.clockwise") } }
        Divider()
        Button { appState.revealInFinder(video) } label: { Label("在 Finder 中显示", systemImage: "folder") }
        CRRemoveVideoButton(appState: appState, video: video)
    }
}


struct CRRemoveVideoButton: View {
    let appState: AppState
    let video: VideoItem

    var body: some View {
        Button {
            Task { await appState.removeVideoFromLibrary(video) }
        } label: {
            Label("从媒体库移除", systemImage: "minus.circle")
        }
    }
}
