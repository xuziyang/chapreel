import ChapReelAI
import ChapReelASR
import ChapReelCore
import ChapReelPlayer
import SwiftUI
import UniformTypeIdentifiers

private extension AppAppearanceMode {
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

struct MainWindowView: View {
    @Bindable var appState: AppState

    var body: some View {
        VStack(spacing: 0) {
            if let dbError = appState.databaseError {
                HStack(spacing: 8) {
                    Image(systemName: "externaldrive.badge.exclamationmark")
                        .foregroundStyle(.orange)
                    Text("本地数据库警告：\(dbError)")
                        .font(.caption)
                    Spacer()
                    Button("忽略") {
                        appState.databaseError = nil
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.orange.opacity(0.14))
                Divider()
            }

            HStack(spacing: 0) {
                if appState.isLeftSidebarVisible {
                    LeftSidebarView(appState: appState)
                        .frame(minWidth: 220, idealWidth: 250, maxWidth: 280)
                        .transition(.move(edge: .leading))
                    Divider()
                }

                PlayerStageView(appState: appState, playerVM: appState.playerViewModel)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if appState.isRightInspectorVisible {
                    Divider()
                    AIInspectorView(appState: appState)
                        .frame(minWidth: 340, idealWidth: 380, maxWidth: 460)
                        .transition(.move(edge: .trailing))
                }
            }
        }
        .preferredColorScheme(appState.appearanceMode.colorScheme)
        .navigationTitle(appState.selectedVideo?.title ?? "ChapReel")
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        appState.toggleLeftSidebar()
                    }
                } label: {
                    Image(systemName: "sidebar.left")
                }
                .help("显示/隐藏左侧边栏 (⌘⌥S)")
            }

            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    appState.jobHUDViewModel.isPopoverPresented.toggle()
                } label: {
                    HStack(spacing: 6) {
                        if appState.jobHUDViewModel.hasRunningJobs {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: "sparkles")
                        }
                        Text(appState.jobHUDViewModel.toolbarLabel)
                            .font(.caption)
                            .monospacedDigit()
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.quaternary.opacity(0.55), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("查看后台 AI 任务")
                .popover(isPresented: $appState.jobHUDViewModel.isPopoverPresented) {
                    JobHUDPopoverView(appState: appState, hudVM: appState.jobHUDViewModel)
                }

                Button {
                    appState.openSettings()
                } label: {
                    Image(systemName: "gearshape")
                }
                .help("设置：本地 ASR 与 AI 模型 (⌘,)")

                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        appState.toggleRightInspector()
                    }
                } label: {
                    Image(systemName: "sidebar.right")
                }
                .help("显示/隐藏 AI 面板 (⌘\\)")
            }
        }
        .sheet(isPresented: $appState.subtitleViewModel.isSettingsSheetPresented) {
            AppSettingsSheet(
                appState: appState,
                subtitleVM: appState.subtitleViewModel,
                analysisVM: appState.analysisViewModel
            )
        }
        .sheet(isPresented: $appState.analysisViewModel.isCloudConsentSheetPresented) {
            CloudConsentSheet(analysisVM: appState.analysisViewModel)
        }
    }
}

private struct JobHUDPopoverView: View {
    @Bindable var appState: AppState
    @Bindable var hudVM: JobHUDViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("AI 后台任务")
                    .font(.headline)
                Spacer()
                Text("\(hudVM.activeJobs.count) 个进行中")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider()

            if hudVM.jobs.isEmpty {
                Text("暂无近期任务")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 20)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(hudVM.jobs) { job in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text(jobTitle(job.jobType))
                                        .font(.callout)
                                        .fontWeight(.medium)
                                    Spacer()
                                    Text(jobStatusText(job))
                                        .font(.caption2)
                                        .foregroundStyle(statusColor(job.status))
                                        .monospacedDigit()
                                }

                                if job.status == .running || job.status == .queued {
                                    ProgressView(value: job.progress)
                                        .progressViewStyle(.linear)
                                        .controlSize(.small)

                                    HStack {
                                        Text(job.stageLabel ?? "排队中")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                        Spacer()
                                        Button("取消") {
                                            Task { await hudVM.cancel(jobId: job.id) }
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.mini)
                                    }
                                } else if job.status == .failed {
                                    if let errorMessage = job.errorMessage {
                                        Text(errorMessage)
                                            .font(.caption2)
                                            .foregroundStyle(.red)
                                            .lineLimit(2)
                                    }
                                    HStack {
                                        Spacer()
                                        Button("重试") {
                                            Task { await appState.retryJob(job) }
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.mini)
                                    }
                                }
                            }
                            .padding(8)
                            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
                .frame(maxHeight: 260)
            }
        }
        .padding(14)
        .frame(width: 320)
    }

    private func jobTitle(_ type: AIJobType) -> String {
        switch type {
        case .asr: return "AI 自动字幕"
        case .summarize: return "AI 视频总结"
        case .chapters: return "智能章节划分"
        case .highlights: return "重要片段识别"
        case .translate: return "字幕翻译"
        }
    }

    private func jobStatusText(_ job: AIJob) -> String {
        switch job.status {
        case .queued: return "排队中"
        case .running: return "\(Int((job.progress * 100).rounded()))%"
        case .completed: return "已完成"
        case .failed: return "失败"
        case .cancelled: return "已取消"
        }
    }

    private func statusColor(_ status: AIJobStatus) -> Color {
        switch status {
        case .queued, .running: return .accentColor
        case .completed: return .green
        case .failed: return .red
        case .cancelled: return .secondary
        }
    }
}

private struct AppSettingsSheet: View {
    @Bindable var appState: AppState
    @Bindable var subtitleVM: SubtitleViewModel
    @Bindable var analysisVM: AnalysisViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("ChapReel 设置")
                    .font(.headline)
                Spacer()
                Picker("设置分类", selection: $appState.selectedSettingsTab) {
                    ForEach(AppSettingsTab.allCases) { tab in
                        Text(tab.label).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 210)

                Spacer()
                Button("完成") {
                    subtitleVM.isSettingsSheetPresented = false
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            Divider()

            HStack {
                Text("外观主题")
                    .font(.callout)
                Spacer()
                Picker(
                    "外观主题",
                    selection: Binding(
                        get: { appState.appearanceMode },
                        set: { appState.setAppearanceMode($0) }
                    )
                ) {
                    ForEach(AppAppearanceMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 240)
            }

            switch appState.selectedSettingsTab {
            case .asr:
                ASRSettingsTabContent(subtitleVM: subtitleVM)
            case .llm:
                LLMSettingsTabContent(analysisVM: analysisVM)
            }
        }
        .padding(18)
        .frame(width: 540)
    }
}

private struct ASRSettingsTabContent: View {
    @Bindable var subtitleVM: SubtitleViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            GroupBox("运行时检测") {
                VStack(alignment: .leading, spacing: 8) {
                    RuntimeRow(
                        name: "WhisperKit CLI (ANE)",
                        path: subtitleVM.runtimeStatus.whisperKitCLIPath,
                        installHint: "brew install whisperkit-cli"
                    )
                    RuntimeRow(
                        name: "whisper.cpp CLI",
                        path: subtitleVM.runtimeStatus.whisperCppPath,
                        installHint: "brew install whisper-cpp"
                    )
                    RuntimeRow(
                        name: "FFmpeg 音频提取",
                        path: subtitleVM.runtimeStatus.ffmpegPath,
                        installHint: "brew install ffmpeg"
                    )
                }
                .padding(.vertical, 4)
            }

            GroupBox("模型与本地缓存") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("本机内存推荐预设")
                            .font(.callout)
                        Spacer()
                        Text(subtitleVM.runtimeStatus.recommendedPreset.displayName)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }

                    HStack {
                        Text("模型缓存目录")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(subtitleVM.runtimeStatus.cacheDirectory.path)
                            .font(.caption2)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    HStack {
                        Text("已占用空间：\(formattedSize(subtitleVM.runtimeStatus.cacheSizeBytes))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("清理模型缓存", role: .destructive) {
                            subtitleVM.clearModelCache()
                        }
                        .controlSize(.small)
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    private func formattedSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

private struct LLMSettingsTabContent: View {
    @Bindable var analysisVM: AnalysisViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            GroupBox("快速预设") {
                HStack(spacing: 8) {
                    Button("Ollama (本地)") {
                        analysisVM.applyPreset(.ollamaDefault)
                    }
                    Button("OpenAI") {
                        analysisVM.applyPreset(.openAIDefault)
                    }
                    Button("DeepSeek") {
                        analysisVM.applyPreset(.deepSeekDefault)
                    }
                    Button("Anthropic") {
                        analysisVM.applyPreset(.anthropicDefault)
                    }
                }
                .controlSize(.small)
                .padding(.vertical, 4)
            }

            GroupBox("模型连接配置") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("接口协议")
                            .font(.callout)
                            .frame(width: 96, alignment: .leading)
                        Picker(
                            "接口协议",
                            selection: Binding(
                                get: { analysisVM.llmConfig.kind },
                                set: { analysisVM.selectProviderKind($0) }
                            )
                        ) {
                            ForEach(LLMProviderKind.allCases, id: \.self) { kind in
                                Text(kind.displayName).tag(kind)
                            }
                        }
                        .labelsHidden()
                    }

                    HStack {
                        Text("Base URL")
                            .font(.callout)
                            .frame(width: 96, alignment: .leading)
                        TextField("https://api.openai.com/v1", text: $analysisVM.baseURLText)
                            .textFieldStyle(.roundedBorder)
                    }

                    HStack {
                        Text("模型名称")
                            .font(.callout)
                            .frame(width: 96, alignment: .leading)
                        TextField("例如 qwen2.5:14b / gpt-4o-mini", text: $analysisVM.llmConfig.modelName)
                            .textFieldStyle(.roundedBorder)
                    }

                    HStack {
                        Text("API Key")
                            .font(.callout)
                            .frame(width: 96, alignment: .leading)
                        SecureField(
                            analysisVM.llmConfig.isLocalEndpoint
                                ? "本地模型通常无需填写（可选）"
                                : (analysisVM.hasStoredAPIKey ? "已保存（输入新密钥可覆盖）" : "sk-..."),
                            text: $analysisVM.apiKeyInput
                        )
                        .textFieldStyle(.roundedBorder)
                    }

                    HStack(spacing: 8) {
                        Image(systemName: analysisVM.llmConfig.isLocalEndpoint ? "lock.shield.fill" : "network")
                            .foregroundStyle(analysisVM.llmConfig.isLocalEndpoint ? Color.green : Color.orange)
                        Text(
                            analysisVM.llmConfig.isLocalEndpoint
                                ? "当前为本地模型端点，仅在本机处理字幕文本。"
                                : "当前为云端端点：仅发送字幕文本（绝不上传视频/音频），首次使用需您确认。"
                        )
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }

                    if !analysisVM.llmConfig.isLocalEndpoint {
                        Toggle("记住云端发送确认（不再每次询问）", isOn: Binding(
                            get: { analysisVM.isCloudConsentRemembered },
                            set: { analysisVM.setCloudConsentRemembered($0) }
                        ))
                        .font(.caption)
                    }
                }
                .padding(.vertical, 4)
            }

            if let message = analysisVM.connectionTestMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(message.contains("失败") || message.contains("无效") ? Color.red : Color.secondary)
            }

            HStack {
                Button("测试连接") {
                    Task { await analysisVM.testConnection() }
                }
                .disabled(analysisVM.isTestingConnection)

                if analysisVM.isTestingConnection {
                    ProgressView()
                        .controlSize(.small)
                }

                Spacer()

                Button("保存配置") {
                    Task { _ = await analysisVM.saveLLMConfiguration() }
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }
}

private struct CloudConsentSheet: View {
    @Bindable var analysisVM: AnalysisViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "hand.raised.fill")
                    .font(.title2)
                    .foregroundStyle(.orange)
                Text("发送字幕文本至云端模型确认")
                    .font(.headline)
            }

            Text("即将执行「\(analysisVM.pendingConsentPurpose?.label ?? "AI 分析")」，目标模型端点为云端服务：")
                .font(.callout)

            VStack(alignment: .leading, spacing: 6) {
                Text("• 服务提供商：\(analysisVM.llmConfig.kind.displayName)")
                Text("• 目标地址：\(analysisVM.llmConfig.baseURL.host ?? analysisVM.llmConfig.baseURL.absoluteString)")
                Text("• 使用模型：\(analysisVM.llmConfig.modelName)")
                Text("• 隐私承诺：ChapReel 仅发送字幕纯文本，绝不会上传本地视频或音频文件。")
                    .fontWeight(.medium)
            }
            .font(.caption)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))

            Toggle("记住我的选择，以后向该云端端点发送字幕时不再提示", isOn: $analysisVM.rememberCloudConsent)
                .font(.caption)

            HStack {
                Spacer()
                Button("取消", role: .cancel) {
                    analysisVM.cancelCloudConsent()
                }
                Button("确认发送字幕并继续") {
                    Task { await analysisVM.confirmCloudConsent() }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

private struct RuntimeRow: View {
    let name: String
    let path: String?
    let installHint: String

    var body: some View {
        HStack {
            Image(systemName: path != nil ? "checkmark.circle.fill" : "xmark.circle")
                .foregroundStyle(path != nil ? Color.green : Color.secondary)
            Text(name)
                .font(.callout)
            Spacer()
            Text(path ?? "未安装（\(installHint)）")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

private struct LeftSidebarView: View {
    @Bindable var appState: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                appState.presentOpenPanel()
            } label: {
                Label("导入视频 / 文件夹", systemImage: "plus.rectangle.on.folder")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .padding(.horizontal, 12)
            .padding(.top, 12)

            List {
                if appState.playlist.count > 1 {
                    Section("当前播放列表 (\(appState.playlist.count))") {
                        ForEach(appState.playlist) { video in
                            SidebarVideoRow(
                                video: video,
                                isSelected: appState.selectedVideo?.id == video.id,
                                onSelect: { Task { await appState.selectVideo(video) } },
                                onReveal: { appState.revealInFinder(video) },
                                onRemove: { Task { await appState.removeRecentVideo(video) } }
                            )
                        }
                    }
                }

                Section("最近播放") {
                    if appState.recentVideos.isEmpty {
                        Text("暂无播放记录")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(appState.recentVideos) { video in
                            SidebarVideoRow(
                                video: video,
                                isSelected: appState.selectedVideo?.id == video.id,
                                onSelect: { Task { await appState.selectVideo(video) } },
                                onReveal: { appState.revealInFinder(video) },
                                onRemove: { Task { await appState.removeRecentVideo(video) } }
                            )
                        }
                    }
                }
            }
            .listStyle(.sidebar)
        }
        .background(.background)
    }
}

private struct SidebarVideoRow: View {
    let video: VideoItem
    let isSelected: Bool
    let onSelect: () -> Void
    let onReveal: () -> Void
    let onRemove: () -> Void

    private var progressFraction: Double {
        guard video.durationMs > 0 else { return 0 }
        return min(1.0, max(0.0, Double(video.lastPositionMs) / Double(video.durationMs)))
    }

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: isSelected ? "play.circle.fill" : "film")
                        .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                        .font(.caption)
                    Text(video.title)
                        .font(.callout)
                        .fontWeight(isSelected ? .semibold : .regular)
                        .lineLimit(1)
                }

                HStack {
                    Text(
                        "\(TimestampFormatter.formatDisplay(video.lastPositionMs)) / \(TimestampFormatter.formatDisplay(video.durationMs))"
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    Spacer()
                }

                if progressFraction > 0 {
                    ProgressView(value: progressFraction)
                        .progressViewStyle(.linear)
                        .controlSize(.mini)
                }
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(
            isSelected
                ? Color.accentColor.opacity(0.14)
                : Color.clear
        )
        .contextMenu {
            Button("在 Finder 中显示", action: onReveal)
            Divider()
            Button("移除记录", role: .destructive, action: onRemove)
        }
    }
}

private struct PlayerStageView: View {
    @Bindable var appState: AppState
    @Bindable var playerVM: PlayerViewModel

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black

                MPVVideoRepresentable(engine: playerVM.engine)
                    .opacity(appState.selectedVideo == nil ? 0.0 : 1.0)

                if appState.selectedVideo != nil,
                   appState.subtitleViewModel.isOverlaySubtitleEnabled,
                   let activeCue = appState.subtitleViewModel.activeCue {
                    SubtitleCanvasOverlay(
                        cue: activeCue,
                        fontSize: playerVM.subtitleFontSize,
                        bottomOffset: playerVM.subtitleBottomOffset
                    )
                    .allowsHitTesting(false)
                }

                if appState.selectedVideo == nil {
                    VStack(spacing: 12) {
                        Image(systemName: "play.rectangle.fill")
                            .font(.system(size: 52))
                            .foregroundStyle(.white.opacity(0.75))
                        Text("拖入视频文件、文件夹或字幕，或按 ⌘O 打开")
                            .font(.title3)
                            .foregroundStyle(.white.opacity(0.92))
                        Text("支持 MP4 / MKV / MOV / AVI / WebM 与 SRT / VTT / ASS 外部字幕")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.55))
                        Button("导入视频文件") {
                            appState.presentOpenPanel()
                        }
                        .buttonStyle(.borderedProminent)
                        .padding(.top, 4)
                    }
                    .padding()
                }

                if let errorMessage = playerVM.errorMessage {
                    VStack {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.yellow)
                            Text(errorMessage)
                                .font(.caption)
                                .foregroundStyle(.white)
                            Spacer()
                            Button("关闭") {
                                playerVM.errorMessage = nil
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                        .padding(10)
                        .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 8))
                        .padding()
                        Spacer()
                    }
                } else if let statusMessage = playerVM.statusMessage {
                    VStack {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                            Text(statusMessage)
                                .font(.caption)
                                .foregroundStyle(.white)
                            Spacer()
                            Button("知道了") {
                                playerVM.statusMessage = nil
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                        .padding(10)
                        .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 8))
                        .padding()
                        Spacer()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                handleDrop(providers: providers)
            }

            PlayerControlBar(appState: appState, playerVM: playerVM)
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        let validProviders = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }
        guard !validProviders.isEmpty else { return false }

        Task {
            var urls: [URL] = []
            for provider in validProviders {
                if let url = await loadFileURL(from: provider) {
                    urls.append(url)
                }
            }
            if !urls.isEmpty {
                await appState.importFilesAndFolders(urls: urls)
            }
        }
        return true
    }

    private func loadFileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let data = item as? Data,
                   let url = URL(dataRepresentation: data, relativeTo: nil) {
                    continuation.resume(returning: url)
                } else if let url = item as? URL {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}

private struct PlayerControlBar: View {
    @Bindable var appState: AppState
    @Bindable var playerVM: PlayerViewModel

    private let rateOptions: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    var body: some View {
        VStack(spacing: 8) {
            TimelineScrubBar(
                positionMs: playerVM.displayedPositionMs,
                durationMs: playerVM.playbackState.durationMs,
                chapters: playerVM.chapters,
                hoveredChapterTitle: appState.analysisViewModel.scrubHoverChapter?.title,
                isDisabled: appState.selectedVideo == nil,
                onScrubChanged: { targetMs in
                    playerVM.isScrubbing = true
                    playerVM.scrubPositionMs = targetMs
                },
                onScrubEnded: { targetMs in
                    playerVM.isScrubbing = false
                    Task { await playerVM.seek(toMs: targetMs) }
                },
                onHoverFraction: { fraction in
                    appState.analysisViewModel.updateHoverPosition(
                        fraction: fraction,
                        durationMs: playerVM.playbackState.durationMs
                    )
                }
            )

            HStack(spacing: 12) {
                Button {
                    Task { await appState.playPrevious() }
                } label: {
                    Image(systemName: "backward.end.fill")
                }
                .buttonStyle(.borderless)
                .disabled(appState.recentVideos.isEmpty && appState.playlist.isEmpty)
                .help("上一个视频")

                Button {
                    Task { await playerVM.togglePlayPause() }
                } label: {
                    Image(systemName: playerVM.playbackState.isPlaying ? "pause.fill" : "play.fill")
                        .frame(width: 16)
                }
                .buttonStyle(.borderless)
                .disabled(appState.selectedVideo == nil)
                .help("播放/暂停 (Space)")

                Button {
                    Task { await appState.playNext() }
                } label: {
                    Image(systemName: "forward.end.fill")
                }
                .buttonStyle(.borderless)
                .disabled(appState.recentVideos.isEmpty && appState.playlist.isEmpty)
                .help("下一个视频")

                Text(
                    "\(TimestampFormatter.formatDisplay(playerVM.displayedPositionMs)) / \(TimestampFormatter.formatDisplay(playerVM.playbackState.durationMs))"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()

                if let activeChapter = appState.analysisViewModel.activeChapter {
                    Button {
                        if !appState.isRightInspectorVisible {
                            appState.isRightInspectorVisible = true
                        }
                        appState.selectedInspectorTab = .chapters
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "bookmark.fill")
                                .font(.caption2)
                            Text(activeChapter.title)
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(.quaternary.opacity(0.6), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("当前章节（⇧← / ⇧→ 切换章节）")
                }

                Spacer()

                Menu {
                    ForEach(rateOptions, id: \.self) { rate in
                        Button {
                            Task { await playerVM.setRate(rate) }
                        } label: {
                            HStack {
                                Text(String(format: "%.2gx", rate))
                                if abs(playerVM.playbackState.playbackRate - rate) < 0.01 {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Text(String(format: "%.2gx", playerVM.playbackState.playbackRate))
                        .font(.caption)
                        .monospacedDigit()
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(appState.selectedVideo == nil)
                .help("播放倍速 ([ / ] / Backspace)")

                HStack(spacing: 4) {
                    Button {
                        Task { await playerVM.toggleMute() }
                    } label: {
                        Image(
                            systemName: playerVM.playbackState.isMuted || playerVM.playbackState.volume <= 0.01
                                ? "speaker.slash.fill"
                                : "speaker.wave.2.fill"
                        )
                    }
                    .buttonStyle(.borderless)
                    .help("静音 (M)")

                    Slider(
                        value: Binding(
                            get: { playerVM.playbackState.volume },
                            set: { newValue in
                                Task { await playerVM.setVolume(newValue) }
                            }
                        ),
                        in: 0...1
                    )
                    .frame(width: 68)
                    .controlSize(.mini)
                }
                .disabled(appState.selectedVideo == nil)

                Menu {
                    if playerVM.audioTracks.isEmpty {
                        Text("无可用音轨")
                    } else {
                        ForEach(playerVM.audioTracks) { track in
                            Button {
                                Task { await playerVM.selectAudioTrack(id: track.id) }
                            } label: {
                                let label = track.title ?? track.language ?? "音轨 #\(track.id)"
                                HStack {
                                    Text(label)
                                    if track.isSelected {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    }
                } label: {
                    Image(systemName: "waveform")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(appState.selectedVideo == nil)
                .help("切换音轨")

                Menu {
                    Button {
                        appState.toggleOverlaySubtitles()
                    } label: {
                        HStack {
                            Text("显示 AI 字幕叠层")
                            if appState.subtitleViewModel.isOverlaySubtitleEnabled {
                                Image(systemName: "checkmark")
                            }
                        }
                    }

                    Divider()

                    Button("关闭内置/外挂字幕") {
                        Task { await playerVM.selectSubtitleTrack(id: nil) }
                    }

                    if !playerVM.subtitleTracks.isEmpty {
                        Divider()
                        ForEach(playerVM.subtitleTracks) { track in
                            Button {
                                Task { await playerVM.selectSubtitleTrack(id: track.id) }
                            } label: {
                                let label = track.title ?? track.language ?? "字幕 #\(track.id)"
                                HStack {
                                    Text(label)
                                    if track.isSelected {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    }

                    Divider()
                    Button("加载外部字幕...") {
                        appState.presentSubtitleOpenPanel()
                    }
                    Button("字幕样式...") {
                        playerVM.isSubtitleStylePopoverPresented = true
                    }
                } label: {
                    Image(systemName: "captions.bubble")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(appState.selectedVideo == nil)
                .help("字幕轨道与样式")
                .popover(isPresented: $playerVM.isSubtitleStylePopoverPresented) {
                    SubtitleStylePopover(playerVM: playerVM)
                }

                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        appState.toggleFloatingMiniPlayer()
                    }
                } label: {
                    Image(systemName: appState.isFloatingMiniPlayer ? "pip.exit" : "pip.enter")
                }
                .buttonStyle(.borderless)
                .help("画中画 / 置顶迷你窗口 (⌘⇧P)")

                Button {
                    appState.toggleFullscreen()
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                }
                .buttonStyle(.borderless)
                .help("全屏 (F)")
            }
            .font(.body)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }
}

private struct TimelineScrubBar: View {
    let positionMs: Int64
    let durationMs: Int64
    let chapters: [Chapter]
    let hoveredChapterTitle: String?
    let isDisabled: Bool
    let onScrubChanged: (Int64) -> Void
    let onScrubEnded: (Int64) -> Void
    let onHoverFraction: (Double?) -> Void

    private var progress: Double {
        guard durationMs > 0 else { return 0 }
        return min(1.0, max(0.0, Double(positionMs) / Double(durationMs)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let hoveredChapterTitle {
                Text(hoveredChapterTitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            GeometryReader { proxy in
                let width = max(1, proxy.size.width)
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(.quaternary)
                        .frame(height: 5)

                    Capsule()
                        .fill(isDisabled ? Color.secondary.opacity(0.35) : Color.accentColor)
                        .frame(width: width * progress, height: 5)

                    if durationMs > 0 {
                        ForEach(chapters) { chapter in
                            if chapter.startMs > 0 && chapter.startMs < durationMs {
                                let ratio = Double(chapter.startMs) / Double(durationMs)
                                Rectangle()
                                    .fill(.background)
                                    .frame(width: 2.5, height: 9)
                                    .offset(x: width * ratio)
                            }
                        }
                    }

                    if !isDisabled {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 11, height: 11)
                            .offset(x: max(0, min(width - 11, width * progress - 5.5)))
                    }
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    guard !isDisabled, durationMs > 0 else {
                        onHoverFraction(nil)
                        return
                    }
                    switch phase {
                    case .active(let location):
                        onHoverFraction(location.x / width)
                    case .ended:
                        onHoverFraction(nil)
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard !isDisabled, durationMs > 0 else { return }
                            let fraction = min(1.0, max(0.0, value.location.x / width))
                            onScrubChanged(Int64(Double(durationMs) * fraction))
                        }
                        .onEnded { value in
                            guard !isDisabled, durationMs > 0 else { return }
                            let fraction = min(1.0, max(0.0, value.location.x / width))
                            onScrubEnded(Int64(Double(durationMs) * fraction))
                        }
                )
            }
            .frame(height: 16)
        }
    }
}

private struct SubtitleStylePopover: View {
    @Bindable var playerVM: PlayerViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("字幕样式")
                .font(.headline)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("字号")
                    Spacer()
                    Text("\(Int(playerVM.subtitleFontSize))")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .font(.caption)

                Slider(value: $playerVM.subtitleFontSize, in: 16...60, step: 2) {
                    Text("字号")
                } onEditingChanged: { editing in
                    if !editing {
                        Task { await playerVM.updateSubtitleStyle() }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("底部边距")
                    Spacer()
                    Text("\(Int(playerVM.subtitleBottomOffset))")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .font(.caption)

                Slider(value: $playerVM.subtitleBottomOffset, in: 0...100, step: 4) {
                    Text("底部边距")
                } onEditingChanged: { editing in
                    if !editing {
                        Task { await playerVM.updateSubtitleStyle() }
                    }
                }
            }

            HStack {
                Spacer()
                Button("应用") {
                    Task { await playerVM.updateSubtitleStyle() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 240)
    }
}

private struct AIInspectorView: View {
    @Bindable var appState: AppState

    var body: some View {
        VStack(spacing: 0) {
            Picker("AI 面板", selection: $appState.selectedInspectorTab) {
                ForEach(InspectorTab.allCases) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(12)

            Divider()

            switch appState.selectedInspectorTab {
            case .subtitles:
                SubtitleInspectorTab(
                    appState: appState,
                    subtitleVM: appState.subtitleViewModel,
                    playerVM: appState.playerViewModel
                )
            case .summary:
                SummaryInspectorTab(
                    appState: appState,
                    analysisVM: appState.analysisViewModel,
                    subtitleVM: appState.subtitleViewModel,
                    playerVM: appState.playerViewModel
                )
            case .chapters:
                ChaptersInspectorTab(
                    appState: appState,
                    analysisVM: appState.analysisViewModel,
                    subtitleVM: appState.subtitleViewModel,
                    playerVM: appState.playerViewModel
                )
            }
        }
        .background(.background)
    }
}

private struct SubtitleCanvasOverlay: View {
    let cue: SubtitleCue
    let fontSize: Double
    let bottomOffset: Double

    var body: some View {
        VStack {
            Spacer()
            Text(cue.text)
                .font(.system(size: max(14, fontSize * 0.72), weight: .semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .shadow(color: .black.opacity(0.85), radius: 2, x: 0, y: 1)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal, 28)
                .padding(.bottom, max(12, bottomOffset))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct SubtitleInspectorTab: View {
    @Bindable var appState: AppState
    @Bindable var subtitleVM: SubtitleViewModel
    @Bindable var playerVM: PlayerViewModel

    private let languageOptions: [(code: String, label: String)] = [
        ("auto", "自动检测"),
        ("zh", "中文"),
        ("en", "English"),
        ("ja", "日本語")
    ]

    private var displayedCues: [SubtitleCue] {
        subtitleVM.filteredCues
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Picker("模型", selection: $subtitleVM.selectedPreset) {
                        ForEach(ASRModelPreset.allCases, id: \.self) { preset in
                            Text(preset.displayName).tag(preset)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)

                    Picker("语言", selection: $subtitleVM.selectedLanguage) {
                        ForEach(languageOptions, id: \.code) { option in
                            Text(option.label).tag(option.code)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 92)
                }

                HStack(spacing: 8) {
                    Button {
                        let force = !subtitleVM.cues.isEmpty
                        Task { await appState.startTranscriptionForSelectedVideo(forceRegenerate: force) }
                    } label: {
                        Label(
                            subtitleVM.cues.isEmpty ? "生成 AI 字幕" : "重新生成",
                            systemImage: "waveform.and.mic"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(appState.selectedVideo == nil || subtitleVM.isTranscribing)

                    Button {
                        appState.toggleOverlaySubtitles()
                    } label: {
                        Image(
                            systemName: subtitleVM.isOverlaySubtitleEnabled
                                ? "captions.bubble.fill"
                                : "captions.bubble"
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(subtitleVM.isOverlaySubtitleEnabled ? "隐藏画布字幕" : "在播放器画布显示当前字幕")
                    .disabled(subtitleVM.cues.isEmpty)

                    Menu {
                        ForEach(SubtitleExportFormat.allCases) { format in
                            Button(format.label) {
                                let title = appState.selectedVideo?.title ?? "subtitles"
                                subtitleVM.exportSubtitles(format: format, videoTitle: title)
                            }
                        }
                    } label: {
                        Label("导出", systemImage: "square.and.arrow.up")
                    }
                    .menuStyle(.borderedButton)
                    .controlSize(.small)
                    .fixedSize()
                    .disabled(subtitleVM.cues.isEmpty)
                }

                if subtitleVM.tracks.count > 1 {
                    HStack(spacing: 6) {
                        Text("轨道")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Menu {
                            ForEach(subtitleVM.tracks) { track in
                                Button {
                                    Task { await subtitleVM.selectTrack(track) }
                                } label: {
                                    HStack {
                                        Text(track.label)
                                        if track.id == subtitleVM.activeTrack?.id {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        } label: {
                            Text(subtitleVM.activeTrack?.label ?? "选择字幕轨")
                                .font(.caption2)
                                .lineLimit(1)
                        }
                        .menuStyle(.borderedButton)
                        .controlSize(.mini)
                        Spacer()
                    }
                }

                if !subtitleVM.cues.isEmpty {
                    HStack(spacing: 6) {
                        FocusableSearchField(
                            text: $subtitleVM.searchQuery,
                            focusNonce: subtitleVM.searchFocusNonce
                        )
                        if !subtitleVM.searchQuery.isEmpty {
                            Text("命中 \(displayedCues.count)/\(subtitleVM.cues.count)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                }
            }
            .padding(12)

            Divider()

            if subtitleVM.isTranscribing {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(subtitleVM.activeStageLabel ?? "处理中")
                            .font(.caption)
                            .fontWeight(.medium)
                        Spacer()
                        Text("\(Int((subtitleVM.activeProgress * 100).rounded()))%")
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    ProgressView(value: subtitleVM.activeProgress)
                        .progressViewStyle(.linear)
                    HStack {
                        Spacer()
                        Button("取消") {
                            Task { await subtitleVM.cancelActiveTranscription() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
                .padding(10)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal, 12)
                .padding(.top, 10)
            }

            if let error = subtitleVM.lastError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(error)
                        .font(.caption2)
                        .lineLimit(3)
                    Spacer()
                }
                .padding(8)
                .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                .padding(.horizontal, 12)
                .padding(.top, 8)
            } else if let notice = subtitleVM.lastNotice {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(Color.accentColor)
                    Text(notice)
                        .font(.caption2)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(8)
                .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                .padding(.horizontal, 12)
                .padding(.top, 8)
            }

            if subtitleVM.cues.isEmpty {
                PlaceholderInspectorView(
                    icon: "captions.bubble",
                    title: appState.selectedVideo == nil ? "未选择视频" : "暂无 AI 字幕",
                    detail: appState.selectedVideo == nil
                        ? "导入视频后可离线识别语音并生成带时间戳的字幕。"
                        : "点击上方“生成 AI 字幕”，将优先复用本地缓存或通过 WhisperKit 离线识别。"
                )
            } else if displayedCues.isEmpty {
                PlaceholderInspectorView(
                    icon: "magnifyingglass",
                    title: "未找到匹配字幕",
                    detail: "请尝试更换关键词，或清空搜索框查看全部字幕。"
                )
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(displayedCues, id: \.seq) { cue in
                                SubtitleCueRowView(
                                    cue: cue,
                                    isActive: cue.id != nil && cue.id == subtitleVM.activeCueId,
                                    isEditing: cue.id != nil && cue.id == subtitleVM.editingCueId,
                                    editingText: $subtitleVM.editingText,
                                    onSeek: { Task { await playerVM.seek(toMs: cue.startMs) } },
                                    onBeginEdit: { subtitleVM.beginEditing(cue) },
                                    onCommitEdit: { Task { await subtitleVM.commitEditing() } },
                                    onCancelEdit: { subtitleVM.cancelEditing() }
                                )
                                .id(cue.id ?? Int64(-cue.seq))
                            }
                        }
                        .padding(.vertical, 6)
                    }
                    .onChange(of: subtitleVM.activeCueId) { _, newId in
                        guard let newId,
                              subtitleVM.isAutoScrollEnabled,
                              subtitleVM.searchQuery.isEmpty,
                              subtitleVM.editingCueId == nil else {
                            return
                        }
                        withAnimation(.easeInOut(duration: 0.2)) {
                            proxy.scrollTo(newId, anchor: .center)
                        }
                    }
                    .onChange(of: subtitleVM.scrollToActiveNonce) { _, _ in
                        guard let targetId = subtitleVM.activeCueId else { return }
                        withAnimation(.easeInOut(duration: 0.2)) {
                            proxy.scrollTo(targetId, anchor: .center)
                        }
                    }
                }

                Divider()

                HStack(spacing: 8) {
                    Toggle("自动跟随", isOn: $subtitleVM.isAutoScrollEnabled)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .font(.caption)

                    Spacer()

                    if subtitleVM.activeCueId != nil
                        && (!subtitleVM.isAutoScrollEnabled || !subtitleVM.searchQuery.isEmpty) {
                        Button {
                            subtitleVM.jumpBackToActiveCue()
                        } label: {
                            Label("回到当前", systemImage: "scope")
                                .font(.caption2)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.bar)
            }
        }
    }
}

private struct SubtitleCueRowView: View {
    let cue: SubtitleCue
    let isActive: Bool
    let isEditing: Bool
    @Binding var editingText: String
    let onSeek: () -> Void
    let onBeginEdit: () -> Void
    let onCommitEdit: () -> Void
    let onCancelEdit: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(isActive ? Color.accentColor : Color.clear)
                .frame(width: 3)

            Button(action: onSeek) {
                Text(TimestampFormatter.formatDisplay(cue.startMs))
                    .font(.caption2)
                    .monospacedDigit()
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        isActive ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.16),
                        in: RoundedRectangle(cornerRadius: 4)
                    )
                    .foregroundStyle(isActive ? Color.accentColor : .secondary)
            }
            .buttonStyle(.plain)

            if isEditing {
                VStack(alignment: .leading, spacing: 6) {
                    TextField("编辑字幕文本", text: $editingText, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .font(.callout)
                        .onSubmit(onCommitEdit)

                    HStack(spacing: 6) {
                        Button("保存", action: onCommitEdit)
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                        Button("取消", action: onCancelEdit)
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                    }
                }
            } else {
                Button(action: onSeek) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(cue.text)
                            .font(.callout)
                            .fontWeight(isActive ? .semibold : .regular)
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if cue.isEdited {
                            Text("已编辑")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if cue.id != nil {
                    Button(action: onBeginEdit) {
                        Image(systemName: "pencil")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("编辑字幕文本")
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            isActive ? Color.accentColor.opacity(0.11) : Color.clear,
            in: RoundedRectangle(cornerRadius: 6)
        )
        .padding(.horizontal, 4)
    }
}

private struct SummaryInspectorTab: View {
    @Bindable var appState: AppState
    @Bindable var analysisVM: AnalysisViewModel
    @Bindable var subtitleVM: SubtitleViewModel
    @Bindable var playerVM: PlayerViewModel

    private var summaryLanguage: String {
        subtitleVM.activeTrack?.language ?? subtitleVM.selectedLanguage
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Button {
                        guard let video = appState.selectedVideo else { return }
                        Task {
                            await analysisVM.requestSummaryGeneration(
                                for: video,
                                cues: subtitleVM.cues,
                                language: summaryLanguage
                            )
                        }
                    } label: {
                        Label(
                            analysisVM.summary == nil ? "生成 AI 总结" : "重新生成",
                            systemImage: "sparkles"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(
                        appState.selectedVideo == nil
                            || subtitleVM.cues.isEmpty
                            || analysisVM.isSummarizing
                    )

                    Spacer()

                    Button {
                        appState.openLLMSettings()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: analysisVM.llmConfig.isLocalEndpoint ? "cpu" : "cloud")
                            Text(analysisVM.llmConfig.modelName)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .font(.caption)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.quaternary.opacity(0.6), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("配置大模型供应商与 API Key")
                }

                if analysisVM.isSummarizing {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: analysisVM.summaryProgress)
                            .progressViewStyle(.linear)
                        HStack {
                            Text(analysisVM.summaryStageLabel ?? "正在总结视频内容...")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("取消") {
                                Task { await analysisVM.cancelSummaryJob() }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                }

                if let error = analysisVM.lastError {
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(.red)
                } else if let notice = analysisVM.lastNotice {
                    Text(notice)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(12)

            Divider()

            if appState.selectedVideo == nil {
                PlaceholderInspectorView(
                    icon: "film",
                    title: "尚未打开视频",
                    detail: "请先从左侧媒体库或播放列表选择视频，生成字幕后即可分析。"
                )
            } else if subtitleVM.cues.isEmpty {
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: "captions.bubble")
                        .font(.system(size: 30))
                        .foregroundStyle(.secondary)
                    Text("请先生成或导入字幕")
                        .font(.headline)
                    Text("AI 总结与章节划分基于字幕时间轴分析，不上传音视频文件。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    Button("前往字幕面板") {
                        appState.selectedInspectorTab = .subtitles
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    Spacer()
                }
            } else if let summary = analysisVM.summary {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("内容摘要")
                                    .font(.subheadline)
                                    .fontWeight(.semibold)
                                Spacer()
                                Text("\(summary.providerId) · \(summary.modelName)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Text(summary.overviewMarkdown)
                                .font(.callout)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(10)
                        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))

                        if !summary.keyPoints.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("核心观点与知识点（点击时间戳跳转）")
                                    .font(.subheadline)
                                    .fontWeight(.semibold)

                                ForEach(Array(summary.keyPoints.enumerated()), id: \.offset) { _, point in
                                    Button {
                                        Task { await playerVM.seek(toMs: point.startMs) }
                                    } label: {
                                        HStack(alignment: .top, spacing: 8) {
                                            Text(TimestampFormatter.formatDisplay(point.startMs))
                                                .font(.caption2)
                                                .monospacedDigit()
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(
                                                    Color.accentColor.opacity(0.18),
                                                    in: RoundedRectangle(cornerRadius: 4)
                                                )
                                                .foregroundStyle(Color.accentColor)

                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(point.title)
                                                    .font(.callout)
                                                    .fontWeight(.medium)
                                                    .foregroundStyle(.primary)
                                                    .multilineTextAlignment(.leading)
                                                if !point.detail.isEmpty {
                                                    Text(point.detail)
                                                        .font(.caption)
                                                        .foregroundStyle(.secondary)
                                                        .multilineTextAlignment(.leading)
                                                }
                                            }
                                            Spacer(minLength: 0)
                                        }
                                        .padding(8)
                                        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    .padding(12)
                }

                Divider()

                HStack {
                    Button {
                        analysisVM.copySummaryMarkdown(video: appState.selectedVideo)
                    } label: {
                        Label("复制 Markdown", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Spacer()

                    Button {
                        analysisVM.exportMarkdown(video: appState.selectedVideo)
                    } label: {
                        Label("导出 .md", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.bar)
            } else {
                PlaceholderInspectorView(
                    icon: "doc.text.magnifyingglass",
                    title: "尚未生成总结",
                    detail: "已有 \(subtitleVM.cues.count) 条字幕。点击上方「生成 AI 总结」提取摘要与带时间戳的关键知识点。"
                )
            }
        }
    }
}

private struct ChaptersInspectorTab: View {
    @Bindable var appState: AppState
    @Bindable var analysisVM: AnalysisViewModel
    @Bindable var subtitleVM: SubtitleViewModel
    @Bindable var playerVM: PlayerViewModel

    private var analysisLanguage: String {
        subtitleVM.activeTrack?.language ?? subtitleVM.selectedLanguage
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Button {
                        guard let video = appState.selectedVideo else { return }
                        Task {
                            await analysisVM.requestChapterGeneration(
                                for: video,
                                cues: subtitleVM.cues,
                                language: analysisLanguage
                            )
                        }
                    } label: {
                        Label(
                            analysisVM.chapters.isEmpty ? "AI 划分章节" : "重新划分",
                            systemImage: "sparkles"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(
                        appState.selectedVideo == nil
                            || subtitleVM.cues.isEmpty
                            || analysisVM.isGeneratingChapters
                    )

                    Button {
                        analysisVM.beginAddChapter(atMs: playerVM.displayedPositionMs)
                    } label: {
                        Label("新增章节", systemImage: "plus")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(appState.selectedVideo == nil)

                    Spacer()

                    HStack(spacing: 4) {
                        Button {
                            Task { await appState.jumpToPreviousChapter() }
                        } label: {
                            Image(systemName: "chevron.backward")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(analysisVM.chapters.isEmpty)
                        .help("上一章节 (⇧←)")

                        Button {
                            Task { await appState.jumpToNextChapter() }
                        } label: {
                            Image(systemName: "chevron.forward")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(analysisVM.chapters.isEmpty)
                        .help("下一章节 (⇧→)")
                    }
                }

                if analysisVM.isGeneratingChapters {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: analysisVM.chaptersProgress)
                            .progressViewStyle(.linear)
                        HStack {
                            Text(analysisVM.chaptersStageLabel ?? "正在生成智能章节...")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("取消") {
                                Task { await analysisVM.cancelChaptersJob() }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                }

                if let error = analysisVM.lastError {
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
            }
            .padding(12)

            Divider()

            if analysisVM.isAddingChapter, let video = appState.selectedVideo {
                VStack(alignment: .leading, spacing: 8) {
                    Text("在当前播放位置添加章节")
                        .font(.caption)
                        .fontWeight(.semibold)

                    HStack(spacing: 8) {
                        TextField("起始时间 (MM:SS)", text: $analysisVM.newChapterStartTimeText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 110)
                        TextField("章节标题", text: $analysisVM.newChapterTitle)
                            .textFieldStyle(.roundedBorder)
                    }

                    TextField("章节简介（可选）", text: $analysisVM.newChapterSummary)
                        .textFieldStyle(.roundedBorder)

                    HStack {
                        Spacer()
                        Button("取消") {
                            analysisVM.cancelAddChapter()
                        }
                        .controlSize(.small)
                        Button("保存章节") {
                            Task {
                                await analysisVM.commitAddChapter(
                                    video: video,
                                    durationMs: playerVM.playbackState.durationMs
                                )
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
                .padding(10)
                .background(.quaternary.opacity(0.4))

                Divider()
            }

            if appState.selectedVideo == nil {
                PlaceholderInspectorView(
                    icon: "list.bullet.rectangle",
                    title: "尚未打开视频",
                    detail: "请先选择视频并生成字幕后，再自动或手动创建章节。"
                )
            } else if analysisVM.chapters.isEmpty {
                PlaceholderInspectorView(
                    icon: "list.bullet.rectangle",
                    title: "暂无视频章节",
                    detail: subtitleVM.cues.isEmpty
                        ? "可点击「新增章节」手动标记，或先生成字幕再使用「AI 划分章节」。"
                        : "已有 \(subtitleVM.cues.count) 条字幕。点击「AI 划分章节」根据语义自动切分视频进度条。"
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(analysisVM.chapters) { chapter in
                            ChapterRowView(
                                chapter: chapter,
                                isActive: analysisVM.activeChapterId == chapter.id,
                                isEditing: analysisVM.editingChapterId == chapter.id,
                                analysisVM: analysisVM,
                                onSeek: {
                                    Task { await playerVM.seek(toMs: chapter.startMs) }
                                },
                                onCommitEdit: {
                                    guard let video = appState.selectedVideo else { return }
                                    Task {
                                        await analysisVM.commitEditChapter(
                                            video: video,
                                            durationMs: playerVM.playbackState.durationMs
                                        )
                                    }
                                },
                                onDelete: {
                                    guard let video = appState.selectedVideo else { return }
                                    Task {
                                        await analysisVM.deleteChapter(
                                            chapter,
                                            video: video,
                                            durationMs: playerVM.playbackState.durationMs
                                        )
                                    }
                                }
                            )
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
        }
    }
}

private struct ChapterRowView: View {
    let chapter: Chapter
    let isActive: Bool
    let isEditing: Bool
    @Bindable var analysisVM: AnalysisViewModel
    let onSeek: () -> Void
    let onCommitEdit: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(isActive ? Color.accentColor : Color.clear)
                .frame(width: 3)

            if isEditing {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        TextField("MM:SS", text: $analysisVM.editChapterStartTimeText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 90)
                        TextField("章节标题", text: $analysisVM.editChapterTitle)
                            .textFieldStyle(.roundedBorder)
                    }
                    TextField("章节简介（可选）", text: $analysisVM.editChapterSummary, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)

                    HStack(spacing: 6) {
                        Button("保存", action: onCommitEdit)
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                        Button("取消") {
                            analysisVM.cancelEditChapter()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
            } else {
                Button(action: onSeek) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(
                                "\(TimestampFormatter.formatDisplay(chapter.startMs)) - \(TimestampFormatter.formatDisplay(chapter.endMs))"
                            )
                            .font(.caption2)
                            .monospacedDigit()
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                isActive ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.16),
                                in: RoundedRectangle(cornerRadius: 4)
                            )
                            .foregroundStyle(isActive ? Color.accentColor : .secondary)

                            Text(chapter.source == .manual ? "手动" : "AI")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(.quaternary.opacity(0.55), in: Capsule())

                            if chapter.isEdited && chapter.source != .manual {
                                Text("已编辑")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }

                        Text(chapter.title)
                            .font(.callout)
                            .fontWeight(isActive ? .semibold : .medium)
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)

                        if let summary = chapter.summary, !summary.isEmpty {
                            Text(summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.leading)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                VStack(spacing: 4) {
                    Button {
                        analysisVM.beginEditChapter(chapter)
                    } label: {
                        Image(systemName: "pencil")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("编辑章节")

                    Button(role: .destructive, action: onDelete) {
                        Image(systemName: "trash")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("删除章节")
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(
            isActive ? Color.accentColor.opacity(0.11) : Color.clear,
            in: RoundedRectangle(cornerRadius: 6)
        )
        .padding(.horizontal, 4)
    }
}

private struct PlaceholderInspectorView: View {
    let icon: String
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: icon)
                .font(.system(size: 32))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.headline)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
