import ChapReelAI
import ChapReelASR
import ChapReelCore
import SwiftUI

struct CRInspector: View {
    @Bindable var appState: AppState
    var body: some View {
        let tabs: [CRTabOption<InspectorTab>] = InspectorTab.allCases.map { CRTabOption(value: $0, title: $0.title) }
        VStack(spacing: 0) {
            CRSegmentedControl(options: tabs, selection: $appState.selectedInspectorTab, height: 28).padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 8)
            Rectangle().fill(CRTheme.hairline).frame(height: 1)
            Group {
                switch appState.selectedInspectorTab {
                case .subtitles: CRSubtitleTab(appState: appState, subtitleVM: appState.subtitleViewModel, playerVM: appState.playerViewModel)
                case .summary: CRSummaryTab(appState: appState, analysisVM: appState.analysisViewModel, subtitleVM: appState.subtitleViewModel, playerVM: appState.playerViewModel)
                case .chapters: CRChaptersTab(appState: appState, analysisVM: appState.analysisViewModel, subtitleVM: appState.subtitleViewModel, playerVM: appState.playerViewModel)
                case .qa: CRQATab(appState: appState, analysisVM: appState.analysisViewModel, subtitleVM: appState.subtitleViewModel, playerVM: appState.playerViewModel)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }.background(CRTheme.inspector).overlay(alignment: .leading) { Rectangle().fill(CRTheme.hairline).frame(width: 1) }
    }
}

private struct CRJobProgressBanner: View {
    let stageLabel: String?; let fallbackLabel: String; let progress: Double; let onCancel: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(stageLabel ?? fallbackLabel).font(CRFont.bodySmall).foregroundStyle(CRTheme.textSecondary); Spacer()
                Text("\(Int(progress * 100))%").font(CRFont.mono).foregroundStyle(CRTheme.textSecondary)
                Button("取消", action: onCancel).buttonStyle(CRSecondaryButtonStyle(height: 22, horizontalPadding: 8))
            }
            CRProgressBar(value: progress)
        }.crCard(padding: 10, fill: CRTheme.card, radius: CRTheme.radiusCard)
    }
}

private struct CRInspectorNoticeBanner: View {
    let error: String?; let notice: String?; var onDismissNotice: (() -> Void)? = nil
    var body: some View {
        if let error { Text(error).font(CRFont.bodySmall).foregroundStyle(CRTheme.red).frame(maxWidth: .infinity, alignment: .leading) }
        else if let notice {
            HStack(alignment: .top, spacing: 6) {
                Text(notice).font(CRFont.bodySmall).foregroundStyle(CRTheme.green).frame(maxWidth: .infinity, alignment: .leading)
                if let onDismissNotice {
                    Button(action: onDismissNotice) {
                        Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(CRTheme.textTertiary)
                    }.buttonStyle(.plain).help("关闭提示").accessibilityLabel("关闭提示")
                }
            }
        }
    }
}

private struct CRSubtitleTab: View {
    @Bindable var appState: AppState; @Bindable var subtitleVM: SubtitleViewModel; @Bindable var playerVM: PlayerViewModel
    private static let languages: [(code: String, label: String)] = [("auto", "自动"), ("zh", "中文"), ("en", "English"), ("ja", "日本語"), ("ko", "한국어")]

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 6) {
                CRDropdownButton(title: "模型：\(subtitleVM.selectedPreset.crShortName)", accessibilityName: "字幕识别模型") {
                    ForEach(ASRModelPreset.allCases, id: \.self) { p in Button { subtitleVM.selectedPreset = p } label: { Text(p.displayName); if subtitleVM.selectedPreset == p { Image(systemName: "checkmark") } } }
                }.accessibilityValue(subtitleVM.selectedPreset.displayName)
                let language = Self.languages.first { $0.code == subtitleVM.selectedLanguage }?.label ?? subtitleVM.selectedLanguage
                CRDropdownButton(title: language, accessibilityName: "字幕识别语言") {
                    ForEach(Self.languages, id: \.code) { item in Button { subtitleVM.selectedLanguage = item.code } label: { Text(item.label); if subtitleVM.selectedLanguage == item.code { Image(systemName: "checkmark") } } }
                }.accessibilityValue(language)
                Spacer(minLength: 4)
                if subtitleVM.isTranscribing {
                    Button("取消") { Task { await subtitleVM.cancelActiveTranscription() } }.buttonStyle(CRSecondaryButtonStyle(height: CRTheme.controlHeight))
                } else {
                    Button(subtitleVM.cues.isEmpty ? "生成字幕" : "重新识别") { Task { await appState.startTranscriptionForSelectedVideo(forceRegenerate: !subtitleVM.cues.isEmpty) } }
                        .buttonStyle(CRPrimaryButtonStyle(height: CRTheme.controlHeight)).disabled(playerVM.currentVideo == nil)
                }
            }
            if subtitleVM.isTranscribing {
                CRJobProgressBanner(stageLabel: subtitleVM.activeStageLabel, fallbackLabel: "正在本地识别音频...", progress: subtitleVM.activeProgress) { Task { await subtitleVM.cancelActiveTranscription() } }
            }
            HStack(spacing: 6) {
                CRSearchField(text: $subtitleVM.searchQuery, placeholder: "搜索字幕关键词…", shortcutHint: "⌘F", focusNonce: subtitleVM.searchFocusNonce)
                Button { subtitleVM.isAutoScrollEnabled.toggle() } label: {
                    Label("自动跟随字幕", systemImage: "arrow.up.and.down.text.horizontal").labelStyle(.iconOnly)
                }.buttonStyle(CRIconButtonStyle(isActive: subtitleVM.isAutoScrollEnabled))
                    .accessibilityValue(subtitleVM.isAutoScrollEnabled ? "已开启" : "已关闭")
                    .help(subtitleVM.isAutoScrollEnabled ? "关闭自动跟随字幕" : "开启自动跟随字幕")
                Button { subtitleVM.jumpBackToActiveCue() } label: {
                    Label("定位到当前播放字幕", systemImage: "scope").labelStyle(.iconOnly)
                }.buttonStyle(CRIconButtonStyle()).disabled(subtitleVM.activeCueId == nil).help("定位到当前播放字幕")
                if !subtitleVM.cues.isEmpty {
                    exportButton
                }
            }
            if subtitleVM.tracks.count > 1 {
                trackPicker
            }
            CRInspectorNoticeBanner(error: subtitleVM.lastError, notice: subtitleVM.lastNotice) { subtitleVM.dismissNotice() }
            if subtitleVM.cues.isEmpty {
                VStack(spacing: 10) {
                    Spacer(minLength: 8)
                    Image(systemName: CRMediaIcon.subtitles).font(.system(size: 26, weight: .light)).foregroundStyle(CRTheme.textTertiary).accessibilityHidden(true)
                    Text("暂无字幕").font(CRFont.headline).foregroundStyle(CRTheme.textPrimary)
                    Text(subtitleVM.runtimeStatus.whisperKitCLIPath == nil ? "请先点击「生成字幕」；若未安装 WhisperKit 请在设置查看路径。" : "点击「生成字幕」开始本地 WhisperKit 语音识别。")
                        .font(CRFont.bodySmall).foregroundStyle(CRTheme.textSecondary).multilineTextAlignment(.center).padding(.horizontal, 24)
                    Spacer(minLength: 8)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(subtitleVM.filteredCues) { cue in
                                CRCueRow(appState: appState, cue: cue, isActive: cue.id == subtitleVM.activeCueId, isEditing: cue.id != nil && cue.id == subtitleVM.editingCueId, subtitleVM: subtitleVM) {
                                    Task { await playerVM.seek(toMs: cue.startMs) }
                                }.id(cue.id ?? Int64(cue.seq))
                            }
                        }.padding(.vertical, 2)
                    }
                    .onChange(of: subtitleVM.activeCueId) { _, newValue in
                        guard subtitleVM.isAutoScrollEnabled, subtitleVM.searchQuery.isEmpty, subtitleVM.editingCueId == nil, let newValue else { return }
                        withAnimation(CRMotion.layout) { proxy.scrollTo(newValue, anchor: .center) }
                    }
                    .onChange(of: subtitleVM.scrollToActiveNonce) { _, _ in
                        guard let id = subtitleVM.activeCueId else { return }; withAnimation(CRMotion.layout) { proxy.scrollTo(id, anchor: .center) }
                    }
                }
            }
        }.padding(12)
    }

    private var exportButton: some View {
        Button { subtitleVM.isExportPickerPresented.toggle() } label: {
            Label("导出字幕", systemImage: "square.and.arrow.up").labelStyle(.iconOnly)
        }.buttonStyle(CRIconButtonStyle(isActive: subtitleVM.isExportPickerPresented))
            .help("导出字幕")
            .popover(isPresented: $subtitleVM.isExportPickerPresented, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(SubtitleExportFormat.allCases) { format in
                        Button {
                            subtitleVM.isExportPickerPresented = false
                            Task { subtitleVM.exportSubtitles(format: format, videoTitle: playerVM.currentVideo?.title ?? "subtitles") }
                        } label: {
                            Text(format.label).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }.padding(8).frame(width: 142)
            }
    }

    private var trackPicker: some View {
        let currentTrack = subtitleVM.activeTrack.map(trackTitle) ?? "选择轨道"
        return HStack(spacing: 8) {
            Text("字幕轨道").font(CRFont.bodySmallMedium).foregroundStyle(CRTheme.textSecondary)
            Button { subtitleVM.isTrackPickerPresented.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: CRMediaIcon.subtitles).foregroundStyle(CRTheme.textSecondary)
                    Text(currentTrack).lineLimit(1)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(CRTheme.textSecondary)
                }
            }.buttonStyle(CRSecondaryButtonStyle())
                .frame(maxWidth: 225)
                .accessibilityLabel("切换面板字幕轨道").accessibilityValue(currentTrack)
                .popover(isPresented: $subtitleVM.isTrackPickerPresented, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(subtitleVM.tracks) { track in
                            let isSelected = subtitleVM.activeTrack?.id == track.id
                            Button {
                                subtitleVM.isTrackPickerPresented = false
                                Task { await subtitleVM.selectTrack(track) }
                            } label: {
                                HStack {
                                    Text(trackTitle(track)).lineLimit(1)
                                    Spacer()
                                    if isSelected { Image(systemName: "checkmark").accessibilityHidden(true) }
                                }
                            }.accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }.padding(8).frame(width: 225)
                }
            Spacer(minLength: 0)
        }
    }

    private func trackTitle(_ track: SubtitleTrack) -> String {
        let source: String = switch track.sourceType {
        case .aiASR: "AI 识别"
        case .external: "外部字幕"
        case .embedded: "内嵌字幕"
        }
        let detail = track.modelName ?? (track.label.isEmpty ? track.language : track.label)
        return detail.isEmpty ? source : "\(source) · \(detail)"
    }

}

private struct CRCueRow: View {
    @Bindable var appState: AppState; let cue: SubtitleCue; let isActive: Bool; let isEditing: Bool; @Bindable var subtitleVM: SubtitleViewModel; let onSeek: () -> Void
    var body: some View {
        let hoverFlag = appState.hoverFlag(for: "cue.\(cue.id ?? Int64(cue.seq))")
        HStack(alignment: .top, spacing: 8) {
            CRTimestampPill(text: TimestampFormatter.formatDisplay(cue.startMs), isActive: isActive).padding(.top, 1)
            if isEditing {
                VStack(alignment: .leading, spacing: 6) {
                    TextField("编辑字幕内容…", text: $subtitleVM.editingText, axis: .vertical).textFieldStyle(.plain).font(CRFont.bodySmall).foregroundStyle(CRTheme.textPrimary).padding(6).crSurface(fill: CRTheme.inset, radius: 5)
                    HStack(spacing: 6) { Button("保存") { Task { await subtitleVM.commitEditing() } }.buttonStyle(CRPrimaryButtonStyle(height: 24)); Button("取消") { subtitleVM.cancelEditing() }.buttonStyle(CRSecondaryButtonStyle(height: 24)) }
                }
            } else {
                Text(cue.text).font(CRFont.bodySmall).foregroundStyle(isActive ? CRTheme.textPrimary : CRTheme.textBodyMuted).frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
                Button { subtitleVM.beginEditing(cue) } label: {
                    Label("编辑字幕", systemImage: "pencil").labelStyle(.iconOnly)
                }.buttonStyle(CRIconButtonStyle(size: 26)).help("编辑字幕")
                    .accessibilityLabel("编辑 \(TimestampFormatter.formatDisplay(cue.startMs)) 的字幕")
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(isActive ? CRTheme.accent.opacity(0.14) : (hoverFlag.isHovered ? CRTheme.surfaceHover : Color.clear), in: RoundedRectangle(cornerRadius: CRTheme.radiusControl, style: .continuous))
        .contentShape(Rectangle()).onHover { hoverFlag.isHovered = $0 }.onTapGesture { if !isEditing { onSeek() } }
        .contextMenu { Button("编辑字幕") { subtitleVM.beginEditing(cue) }; Button("跳转到此处") { onSeek() } }
    }
}

private struct CRSummaryTab: View {
    @Bindable var appState: AppState; @Bindable var analysisVM: AnalysisViewModel; @Bindable var subtitleVM: SubtitleViewModel; @Bindable var playerVM: PlayerViewModel
    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 6) {
                CRModelChip(analysisVM: analysisVM) { appState.openLLMSettings() }; Spacer(minLength: 4)
                if analysisVM.summary != nil {
                    Button { analysisVM.copySummaryMarkdown(video: playerVM.currentVideo) } label: { Label("复制 Markdown 总结", systemImage: "doc.on.doc").labelStyle(.iconOnly) }.buttonStyle(CRIconButtonStyle(size: CRTheme.controlHeight)).help("复制 Markdown 总结")
                    Button { analysisVM.exportMarkdown(video: playerVM.currentVideo) } label: { Label("导出 Markdown 总结", systemImage: "square.and.arrow.up").labelStyle(.iconOnly) }.buttonStyle(CRIconButtonStyle(size: CRTheme.controlHeight)).help("导出笔记为 Markdown")
                }
                if analysisVM.summaryJob.isRunning {
                    Button("取消") { Task { await analysisVM.cancelJob(type: .summarize) } }.buttonStyle(CRSecondaryButtonStyle(height: CRTheme.controlHeight))
                } else {
                    Button(analysisVM.summary == nil ? "生成总结" : "重新生成") {
                        guard let video = playerVM.currentVideo else { return }
                        Task { await analysisVM.requestSummaryGeneration(for: video, cues: subtitleVM.cues, language: subtitleVM.activeTrack?.language ?? subtitleVM.selectedLanguage); await appState.refreshLibraryBadge(for: video.id) }
                    }.buttonStyle(CRPrimaryButtonStyle(height: CRTheme.controlHeight)).disabled(playerVM.currentVideo == nil || subtitleVM.cues.isEmpty)
                }
            }
            if analysisVM.summaryJob.isRunning {
                CRJobProgressBanner(stageLabel: analysisVM.summaryJob.stageLabel, fallbackLabel: "正在分析字幕生成总结...", progress: analysisVM.summaryJob.progress) { Task { await analysisVM.cancelJob(type: .summarize) } }
            }
            CRInspectorNoticeBanner(error: analysisVM.lastError, notice: analysisVM.lastNotice)
            if let summary = analysisVM.summary {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if !summary.overviewMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack { Text("核心概览").font(CRFont.sidebarHeader).foregroundStyle(CRTheme.textSecondary); Spacer(); CRChip(text: summary.modelName, tint: CRTheme.textSecondary) }
                                CRMarkdownText(markdown: summary.overviewMarkdown).frame(maxWidth: .infinity, alignment: .leading)
                            }.crCard(padding: 12, fill: CRTheme.card)
                        }
                        if !summary.keyPoints.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("核心要点").font(CRFont.sidebarHeader).foregroundStyle(CRTheme.textSecondary)
                                ForEach(Array(summary.keyPoints.enumerated()), id: \.offset) { _, point in
                                    Button { Task { await playerVM.seek(toMs: point.startMs) } } label: {
                                        HStack(alignment: .top, spacing: 8) {
                                            CRTimestampPill(text: TimestampFormatter.formatDisplay(point.startMs))
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(point.title).font(CRFont.bodySmallMedium).foregroundStyle(CRTheme.textPrimary)
                                                Text(point.detail).font(CRFont.bodySmall).foregroundStyle(CRTheme.textBodyMuted).lineSpacing(2.5)
                                            }
                                            Spacer(minLength: 0)
                                        }.frame(maxWidth: .infinity, alignment: .leading).padding(8).crSurface(fill: CRTheme.card, radius: CRTheme.radiusControl)
                                    }.buttonStyle(.plain)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading).crCard(padding: 12, fill: CRTheme.card)
                        }
                    }.padding(.vertical, 2)
                }
            } else {
                CREmptyState(icon: CRMediaIcon.summary, title: "暂无 AI 总结",
                    detail: subtitleVM.cues.isEmpty ? "请先在「字幕」标签页生成字幕，再使用 AI 总结。" : "点击「生成总结」提取核心概览与带时间戳要点笔记。")
            }
        }.padding(12)
    }
}

private struct CRChaptersTab: View {
    @Bindable var appState: AppState; @Bindable var analysisVM: AnalysisViewModel; @Bindable var subtitleVM: SubtitleViewModel; @Bindable var playerVM: PlayerViewModel
    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 6) {
                Button { analysisVM.beginAddChapter(atMs: playerVM.displayedPositionMs) } label: { Label("添加手动章节", systemImage: "plus").labelStyle(.iconOnly) }
                    .buttonStyle(CRIconButtonStyle(size: CRTheme.controlHeight)).disabled(playerVM.currentVideo == nil).help("在当前时间点添加手动章节")
                if !analysisVM.chapters.isEmpty {
                    Button(analysisVM.chapterSummaryJob.isRunning ? "分章中…" : "分章总结") {
                        guard let video = playerVM.currentVideo else { return }
                        Task { await analysisVM.requestChapterSummary(for: video, chapterId: nil, cues: subtitleVM.cues, language: subtitleVM.activeTrack?.language ?? subtitleVM.selectedLanguage); await appState.refreshLibraryBadge(for: video.id) }
                    }.buttonStyle(CRSecondaryButtonStyle(height: CRTheme.controlHeight)).disabled(subtitleVM.cues.isEmpty || analysisVM.chapterSummaryJob.isRunning)
                }
                Spacer(minLength: 4)
                if analysisVM.chaptersJob.isRunning {
                    Button("取消") { Task { await analysisVM.cancelJob(type: .chapters) } }.buttonStyle(CRSecondaryButtonStyle(height: CRTheme.controlHeight))
                } else {
                    Button(analysisVM.chapters.isEmpty ? "智能章节划分" : "重新划分") {
                        guard let video = playerVM.currentVideo else { return }
                        Task { await analysisVM.requestChapterGeneration(for: video, cues: subtitleVM.cues, language: subtitleVM.activeTrack?.language ?? subtitleVM.selectedLanguage); await appState.refreshLibraryBadge(for: video.id) }
                    }.buttonStyle(CRPrimaryButtonStyle(height: CRTheme.controlHeight)).disabled(playerVM.currentVideo == nil || subtitleVM.cues.isEmpty)
                }
            }
            if analysisVM.chaptersJob.isRunning || analysisVM.chapterSummaryJob.isRunning {
                let job = analysisVM.chaptersJob.isRunning ? analysisVM.chaptersJob : analysisVM.chapterSummaryJob
                let type: AIJobType = analysisVM.chaptersJob.isRunning ? .chapters : .chapterSummary
                CRJobProgressBanner(stageLabel: job.stageLabel, fallbackLabel: "正在生成章节...", progress: job.progress) { Task { await analysisVM.cancelJob(type: type) } }
            }
            CRInspectorNoticeBanner(error: analysisVM.lastError, notice: analysisVM.lastNotice)
            if analysisVM.isAddingChapter {
                CRChapterEditorForm(title: $analysisVM.newChapterTitle, startTimeText: $analysisVM.newChapterStartTimeText, summary: $analysisVM.newChapterSummary, saveLabel: "添加",
                    onSave: { saveChapter(isNew: true) }, onCancel: { analysisVM.cancelAddChapter() })
            }
            if analysisVM.chapters.isEmpty {
                CREmptyState(icon: CRMediaIcon.chapters, title: "暂无章节",
                    detail: subtitleVM.cues.isEmpty ? "请先生成字幕，或点击左上角 + 添加手动书签。" : "点击「智能章节划分」自动生成带时间戳与摘要的视频大纲。")
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(analysisVM.chapters) { chapter in
                            CRChapterCard(
                                chapter: chapter, index: analysisVM.displayNumber(for: chapter),
                                isActive: chapter.id == analysisVM.activeChapterId, isEditing: chapter.id == analysisVM.editingChapterId,
                                analysisVM: analysisVM,
                                onSeek: { Task { await playerVM.seek(toMs: chapter.startMs) } },
                                onSaveEdit: { saveChapter(isNew: false) }
                            )
                        }
                    }.padding(.vertical, 2)
                }
            }
        }.padding(12)
    }

    private func saveChapter(isNew: Bool) {
        guard let video = playerVM.currentVideo else { return }
        Task { await analysisVM.commitChapterEditor(isNew: isNew, video: video, durationMs: playerVM.playbackState.durationMs); await appState.refreshLibraryBadge(for: video.id) }
    }
}

private struct CRChapterEditorForm: View {
    @Binding var title: String; @Binding var startTimeText: String; @Binding var summary: String
    var saveLabel: String; var onSave: () -> Void; var onCancel: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                TextField("章节标题", text: $title).textFieldStyle(.plain).font(CRFont.bodyMedium).padding(.horizontal, 8).padding(.vertical, 5).crSurface(fill: CRTheme.inset, radius: 5)
                TextField("MM:SS", text: $startTimeText).textFieldStyle(.plain).font(CRFont.mono).frame(width: 68).padding(.horizontal, 6).padding(.vertical, 5).crSurface(fill: CRTheme.inset, radius: 5)
            }
            TextField("章节概要（可选）", text: $summary, axis: .vertical).textFieldStyle(.plain).font(CRFont.bodySmall).padding(.horizontal, 8).padding(.vertical, 5).crSurface(fill: CRTheme.inset, radius: 5)
            HStack(spacing: 6) { Button(saveLabel, action: onSave).buttonStyle(CRPrimaryButtonStyle(height: 24)); Button("取消", action: onCancel).buttonStyle(CRSecondaryButtonStyle(height: 24)) }
        }.crCard(padding: 10, fill: CRTheme.card, radius: CRTheme.radiusCard)
    }
}

private struct CRChapterCard: View {
    let chapter: Chapter; let index: Int; let isActive: Bool; let isEditing: Bool
    @Bindable var analysisVM: AnalysisViewModel; let onSeek: () -> Void; let onSaveEdit: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if isEditing {
                CRChapterEditorForm(title: $analysisVM.editChapterTitle, startTimeText: $analysisVM.editChapterStartTimeText, summary: $analysisVM.editChapterSummary, saveLabel: "保存", onSave: onSaveEdit, onCancel: { analysisVM.cancelEditChapter() })
            } else {
                HStack(alignment: .center, spacing: 8) {
                    Text("\(index).")
                        .font(CRFont.mono)
                        .foregroundStyle(isActive ? CRTheme.accentText : CRTheme.textTertiary)
                        .frame(width: 22, alignment: .trailing)
                    Text(chapter.title)
                        .font(CRFont.cardTitle)
                        .foregroundStyle(CRTheme.textPrimary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    CRTimestampPill(text: TimestampFormatter.formatDisplay(chapter.startMs), isActive: isActive)
                        .fixedSize()
                    Button { analysisVM.beginEditChapter(chapter) } label: {
                        Label("编辑章节", systemImage: "pencil").labelStyle(.iconOnly)
                    }.buttonStyle(CRIconButtonStyle(size: 24)).help("编辑章节").accessibilityLabel("编辑章节：\(chapter.title)")
                }
                if chapter.source == .manual || chapter.isEdited {
                    HStack(spacing: 4) {
                        if chapter.source == .manual { CRChip(text: "手动", tint: CRTheme.amber) }
                        else if chapter.isEdited { CRChip(text: "已编辑", tint: CRTheme.textSecondary) }
                    }
                    .padding(.leading, 30)
                }
                if let summary = chapter.summary, !summary.isEmpty {
                    Text(summary).font(CRFont.bodySmall).foregroundStyle(CRTheme.textBodyMuted).lineSpacing(2.5)
                        .padding(.leading, 30)
                }
            }
        }
        .crCard(padding: 12, fill: isActive ? CRTheme.accent.opacity(0.14) : CRTheme.card, radius: CRTheme.radiusCard, stroke: isActive ? CRTheme.accent.opacity(0.45) : CRTheme.hairline)
        .contentShape(Rectangle()).onTapGesture { if !isEditing { onSeek() } }
    }
}

private struct CRQATab: View {
    @Bindable var appState: AppState; @Bindable var analysisVM: AnalysisViewModel; @Bindable var subtitleVM: SubtitleViewModel; @Bindable var playerVM: PlayerViewModel
    private static let suggestions = ["这个视频的核心观点是什么？", "当前播放段落讲了什么？", "列出关键步骤与时间戳"]

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                CRModelChip(analysisVM: analysisVM) { appState.openLLMSettings() }; Spacer()
                if !analysisVM.qaExchanges.isEmpty { Button("清空") { analysisVM.qaExchanges.removeAll() }.buttonStyle(CRSecondaryButtonStyle(height: 24)) }
            }
            CRInspectorNoticeBanner(error: analysisVM.lastError, notice: nil)
            if analysisVM.qaExchanges.isEmpty {
                VStack(spacing: 10) {
                    Spacer(minLength: 16)
                    Image(systemName: "bubble.left.and.bubble.right").font(.system(size: 26, weight: .light)).foregroundStyle(CRTheme.textTertiary).accessibilityHidden(true)
                    Text("向视频提问").font(CRFont.headline).foregroundStyle(CRTheme.textPrimary)
                    Text(subtitleVM.cues.isEmpty ? "请先生成字幕。" : "基于带时间戳的字幕检索片段回答问题，点击引用气泡可直接跳转播放。")
                        .font(CRFont.bodySmall).foregroundStyle(CRTheme.textSecondary).multilineTextAlignment(.center).padding(.horizontal, 16)
                    if !subtitleVM.cues.isEmpty {
                        VStack(spacing: 6) {
                            ForEach(Self.suggestions, id: \.self) { prompt in
                                Button { analysisVM.qaDraft = prompt; submitQuestion() } label: {
                                    Text(prompt).font(CRFont.bodySmall).foregroundStyle(CRTheme.textPrimary).frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal, 10).padding(.vertical, 7).crSurface(fill: CRTheme.card, radius: CRTheme.radiusControl)
                                }.buttonStyle(.plain)
                            }
                        }.padding(.top, 6)
                    }
                    Spacer(minLength: 16)
                }
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 10) {
                            ForEach(analysisVM.qaExchanges) { ex in CRQAExchangeCard(exchange: ex) { ms in Task { await playerVM.seek(toMs: ms) } }.id(ex.id) }
                        }.padding(.vertical, 2)
                    }.onChange(of: analysisVM.qaExchanges.count) { _, _ in
                        if let last = analysisVM.qaExchanges.last { withAnimation(CRMotion.layout) { proxy.scrollTo(last.id, anchor: .bottom) } }
                    }
                }
            }
            HStack(spacing: 6) {
                TextField("针对视频内容提问…", text: $analysisVM.qaDraft).textFieldStyle(.plain).font(CRFont.bodySmall).padding(.horizontal, 10).padding(.vertical, 7)
                    .crSurface(fill: CRTheme.card, radius: CRTheme.radiusControl).onSubmit { submitQuestion() }
                if analysisVM.qaJob.isRunning {
                    Button { Task { await analysisVM.cancelJob(type: .qa) } } label: {
                        Label("停止回答", systemImage: "stop.fill").labelStyle(.iconOnly)
                    }.buttonStyle(CRSecondaryButtonStyle(height: 30, horizontalPadding: 10)).help("停止回答")
                } else {
                    Button { submitQuestion() } label: { Label("发送问题", systemImage: "arrow.up").labelStyle(.iconOnly) }
                        .help("发送问题")
                        .buttonStyle(CRPrimaryButtonStyle(height: 30, horizontalPadding: 10))
                        .disabled(playerVM.currentVideo == nil || subtitleVM.cues.isEmpty || analysisVM.qaDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }.padding(12)
    }

    private func submitQuestion() {
        guard let video = playerVM.currentVideo else { return }
        let q = analysisVM.qaDraft; analysisVM.qaDraft = ""
        Task { await analysisVM.requestAnswer(for: video, question: q, cues: subtitleVM.cues, language: subtitleVM.activeTrack?.language ?? subtitleVM.selectedLanguage) }
    }
}

private struct CRQAExchangeCard: View {
    let exchange: VideoQAExchange; let onSeekCue: (Int64) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Spacer(minLength: 32)
                Text(exchange.question).font(CRFont.bodySmallMedium).foregroundStyle(.white).padding(.horizontal, 10).padding(.vertical, 7)
                    .background(CRTheme.accent, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            VStack(alignment: .leading, spacing: 8) {
                CRMarkdownText(markdown: exchange.answerMarkdown)
                if !exchange.citations.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(Array(exchange.citations.enumerated()), id: \.offset) { _, c in
                                Button { onSeekCue(c.startMs) } label: {
                                    HStack(spacing: 4) { Text(TimestampFormatter.formatDisplay(c.startMs)).font(CRFont.monoSmall); Text(c.quote).font(CRFont.monoSmall).lineLimit(1).frame(maxWidth: 130) }
                                        .foregroundStyle(CRTheme.accentText).padding(.horizontal, 7).padding(.vertical, 4).crSurface(fill: CRTheme.accent.opacity(0.14), radius: 5, stroke: CRTheme.accent.opacity(0.28))
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).crCard(padding: 10, fill: CRTheme.card)
        }
    }
}

private struct CRModelChip: View {
    @Bindable var analysisVM: AnalysisViewModel; let onOpenSettings: () -> Void
    var body: some View {
        let local = analysisVM.llmConfig.isLocalEndpoint
        let endpoint = local ? "本地" : "远程"
        let model = analysisVM.llmConfig.modelName
        Button(action: onOpenSettings) {
            HStack(spacing: 6) {
                Label(endpoint, systemImage: local ? "lock.shield.fill" : "cloud")
                    .font(CRFont.bodySmallMedium).foregroundStyle(local ? CRTheme.green : CRTheme.amber)
                Text(model).font(CRFont.mono).foregroundStyle(CRTheme.textPrimary).lineLimit(1)
                Image(systemName: "gearshape").font(.system(size: 11)).foregroundStyle(CRTheme.textSecondary)
            }.padding(.horizontal, 8).frame(height: CRTheme.controlHeight).crSurface(fill: CRTheme.card, radius: CRTheme.radiusControl)
        }.buttonStyle(.plain).help("打开 AI 模型设置")
            .accessibilityLabel("AI 模型设置").accessibilityValue("\(endpoint) · \(model)")
    }
}

private struct CRMarkdownText: View {
    let markdown: String
    var body: some View {
        let trimmed = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        if let attr = try? AttributedString(markdown: trimmed, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            Text(attr).font(CRFont.bodySmall).foregroundStyle(CRTheme.textBodyMuted).lineSpacing(3.5).textSelection(.enabled)
        } else {
            Text(trimmed).font(CRFont.bodySmall).foregroundStyle(CRTheme.textBodyMuted).lineSpacing(3.5).textSelection(.enabled)
        }
    }
}
