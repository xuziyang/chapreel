import ChapReelAI
import ChapReelASR
import ChapReelCore
import SwiftUI

struct CRSettingsSheet: View {
    @Bindable var appState: AppState; @Bindable var subtitleVM: SubtitleViewModel; @Bindable var analysisVM: AnalysisViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let tabs: [CRTabOption<AppSettingsTab>] = AppSettingsTab.allCases.map { CRTabOption(value: $0, title: $0.label) }
        VStack(spacing: 0) {
            HStack {
                Text("偏好设置").font(CRFont.titleMedium).foregroundStyle(CRTheme.textPrimary); Spacer()
                Button("完成") { dismiss() }.buttonStyle(CRPrimaryButtonStyle(height: 26))
            }.padding(.horizontal, 18).padding(.top, 14).padding(.bottom, 10)
            CRSegmentedControl(options: tabs, selection: $appState.selectedSettingsTab, height: 28).padding(.horizontal, 18).padding(.bottom, 12)
            Rectangle().fill(CRTheme.hairline).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch appState.selectedSettingsTab {
                    case .general: generalTab
                    case .asr: asrTab
                    case .llm: llmTab
                    }
                }.padding(18)
            }
        }.frame(width: 560, height: 480).background(CRTheme.windowBackground)
    }

    private var generalTab: some View {
        let modes: [CRTabOption<AppAppearanceMode>] = AppAppearanceMode.allCases.map { CRTabOption(value: $0, title: $0.label) }
        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                Text("界面外观").font(CRFont.headline).foregroundStyle(CRTheme.textPrimary)
                CRSegmentedControl(options: modes, selection: Binding(get: { appState.appearanceMode }, set: { appState.setAppearanceMode($0) }), height: 28)
            }.crCard(padding: 14)

            VStack(alignment: .leading, spacing: 8) {
                Text("屏幕字幕默认样式").font(CRFont.headline).foregroundStyle(CRTheme.textPrimary)
                sliderRow("默认字号", value: $appState.playerViewModel.subtitleFontSize, range: 16...48, suffix: "px")
                sliderRow("底部偏移", value: $appState.playerViewModel.subtitleBottomOffset, range: 8...96, suffix: "pt")
            }.crCard(padding: 14)

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("播放快捷键").font(CRFont.headline).foregroundStyle(CRTheme.textPrimary)
                    Spacer()
                    Button("恢复默认") { appState.resetPlaybackShortcuts() }.buttonStyle(CRSecondaryButtonStyle(height: 24, horizontalPadding: 8))
                }
                Text("播放视频时直接按对应按键，无需 ⌘ / ⌥ / ⌃ 修饰键；m 与 f 仍固定为静音和全屏。")
                    .font(CRFont.bodySmall).foregroundStyle(CRTheme.textSecondary)
                ForEach(PlaybackShortcutAction.allCases) { action in
                    shortcutRow(action)
                }
            }.crCard(padding: 14)

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("诊断日志").font(CRFont.headline).foregroundStyle(CRTheme.textPrimary)
                    Spacer()
                    Button("打开日志文件夹") { appState.revealLogsInFinder() }.buttonStyle(CRSecondaryButtonStyle(height: 24, horizontalPadding: 8))
                }
                Toggle("记录详细调试日志", isOn: Binding(get: { appState.isVerboseLoggingEnabled }, set: { appState.setVerboseLoggingEnabled($0) }))
                    .font(CRFont.bodySmall)
                Text("~/Library/Logs/ChapReel/chapreel.log")
                    .font(CRFont.monoSmall)
                    .foregroundStyle(CRTheme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }.crCard(padding: 14)
        }
    }

    private func shortcutRow(_ action: PlaybackShortcutAction) -> some View {
        let current = appState.playbackShortcuts.key(for: action)
        return HStack(spacing: 8) {
            Text(action.title).font(CRFont.bodySmall).foregroundStyle(CRTheme.textSecondary)
            Spacer()
            CRDropdownButton(title: current.uppercased(), accessibilityName: "\(action.title)快捷键", height: 26) {
                ForEach(PlaybackShortcutBindings.selectableKeys, id: \.self) { key in
                    let owner = appState.playbackShortcuts.action(forKey: key)
                    Button { appState.setPlaybackShortcut(key, for: action) } label: {
                        Text(
                            key == current ? "\(key.uppercased())  ✓"
                                : owner.map { "\(key.uppercased())（已用于\($0.shortTitle)）" } ?? key.uppercased()
                        )
                    }
                }
            }.accessibilityValue(current.uppercased())
        }
    }

    private var asrTab: some View {
        let status = subtitleVM.runtimeStatus
        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                Text("本地语音识别环境").font(CRFont.headline).foregroundStyle(CRTheme.textPrimary)
                statusRow("whisperkit-cli", value: status.whisperKitCLIPath ?? "未检测到（brew install whisperkit-cli）", ok: status.whisperKitCLIPath != nil)
                statusRow("ffmpeg", value: status.ffmpegPath ?? "未检测到（brew install ffmpeg）", ok: status.ffmpegPath != nil)
                statusRow("推荐模型", value: "\(status.recommendedPreset.crShortName) · 缓存 \(ByteCountFormatter.string(fromByteCount: status.cacheSizeBytes, countStyle: .file))")
            }.crCard(padding: 14)
            HStack {
                Button("刷新环境状态") { subtitleVM.refreshRuntimeStatus() }.buttonStyle(CRSecondaryButtonStyle())
                Button("清理本地模型缓存") { subtitleVM.clearModelCache() }.buttonStyle(CRSecondaryButtonStyle()); Spacer()
            }
            if let error = subtitleVM.lastError {
                HStack(alignment: .top, spacing: 6) {
                    Text(error).font(CRFont.bodySmall).foregroundStyle(CRTheme.red).frame(maxWidth: .infinity, alignment: .leading)
                    Button { subtitleVM.dismissError() } label: {
                        Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(CRTheme.textTertiary)
                    }.buttonStyle(.plain).help("关闭错误提示").accessibilityLabel("关闭错误提示")
                }
            } else if let notice = subtitleVM.lastNotice {
                HStack(alignment: .top, spacing: 6) {
                    Text(notice).font(CRFont.bodySmall).foregroundStyle(CRTheme.green).frame(maxWidth: .infinity, alignment: .leading)
                    Button { subtitleVM.dismissNotice() } label: {
                        Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(CRTheme.textTertiary)
                    }.buttonStyle(.plain).help("关闭提示").accessibilityLabel("关闭提示")
                }
            }
        }
    }

    private var llmTab: some View {
        let isLocal = analysisVM.previewIsLocalEndpoint
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: isLocal ? "lock.shield.fill" : "exclamationmark.triangle.fill").foregroundStyle(isLocal ? CRTheme.green : CRTheme.amber)
                Text(isLocal ? "本地推理端点：所有字幕文本仅在本机传输。" : "远程云端端点：发送 AI 请求前仅上传纯字幕文本，不上传视频或音频。").font(CRFont.bodySmall).foregroundStyle(CRTheme.textPrimary)
            }.frame(maxWidth: .infinity, alignment: .leading).crCard(padding: 10, fill: (isLocal ? CRTheme.green : CRTheme.amber).opacity(0.12), radius: CRTheme.radiusCard, stroke: (isLocal ? CRTheme.green : CRTheme.amber).opacity(0.35))

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Text("服务预设").font(CRFont.bodySmall).foregroundStyle(CRTheme.textSecondary).frame(width: 72, alignment: .leading)
                    ForEach(LLMProviderKind.allCases, id: \.self) { kind in
                        Button(kind.displayName) { analysisVM.selectProviderKind(kind) }.buttonStyle(CRSecondaryButtonStyle(height: 26))
                            .overlay { if analysisVM.llmConfig.kind == kind { RoundedRectangle(cornerRadius: CRTheme.radiusControl, style: .continuous).strokeBorder(CRTheme.accent, lineWidth: 1.5) } }
                    }
                }
                formRow("Base URL", placeholder: "http://127.0.0.1:11434/v1", text: $analysisVM.baseURLText)
                formRow("模型名称", placeholder: "qwen2.5:14b", text: $analysisVM.llmConfig.modelName)
                formRow(
                    "上下文窗口",
                    placeholder: "tokens，如 1000000；留空按默认分块",
                    text: Binding(
                        get: { analysisVM.llmConfig.contextWindowTokens.map(String.init) ?? "" },
                        set: { analysisVM.llmConfig.contextWindowTokens = Int($0.filter(\.isNumber)) }
                    )
                )
                formRow(
                    "max_tokens",
                    placeholder: "留空用服务端默认（预设 4096）；推理模型建议 ≥ 16384",
                    text: Binding(
                        get: { analysisVM.llmConfig.maxTokens.map(String.init) ?? "" },
                        set: { analysisVM.llmConfig.maxTokens = Int($0.filter(\.isNumber)).flatMap { $0 > 0 ? $0 : nil } }
                    )
                ).help("单次 LLM 回复的 token 上限。推理模型（reasoning）会把思考也算进这个预算——若日志反复出现 “reasoning budget exhausted”，请调大此值，或将推理强度设为“关闭”或“低”。")
                if analysisVM.llmConfig.kind != .anthropic {
                    let effortOptions: [CRTabOption<String>] = [
                        CRTabOption(value: "", title: "默认"),
                        CRTabOption(value: "none", title: "关闭"),
                        CRTabOption(value: "low", title: "低"),
                        CRTabOption(value: "medium", title: "中"),
                        CRTabOption(value: "high", title: "高")
                    ]
                    HStack(spacing: 8) {
                        Text("推理强度").font(CRFont.bodySmall).foregroundStyle(CRTheme.textSecondary).frame(width: 72, alignment: .leading)
                        CRSegmentedControl(
                            options: effortOptions,
                            selection: Binding(
                                get: { analysisVM.llmConfig.reasoningEffort ?? "" },
                                set: { analysisVM.llmConfig.reasoningEffort = $0.isEmpty ? nil : $0 }
                            ),
                            height: 26
                        ).frame(width: 260).accessibilityElement(children: .contain).accessibilityLabel("推理强度")
                    }.help("推理模型会在隐藏思考上消耗 token 预算。分章等 JSON 任务建议设为“关闭”或“低”，否则模型可能在输出内容前耗尽 max_tokens 预算。")
                }
                HStack(spacing: 8) {
                    Text("API Key").font(CRFont.bodySmall).foregroundStyle(CRTheme.textSecondary).frame(width: 72, alignment: .leading)
                    SecureField("保存在本地受限权限文件中（本地模型可留空）", text: $analysisVM.apiKeyInput).textFieldStyle(.plain).font(CRFont.bodySmall).padding(.horizontal, 8).padding(.vertical, 6).crSurface(fill: CRTheme.inset, radius: 5)
                }
                if !isLocal {
                    Toggle("不再提示当前云端主机的隐私确认弹窗", isOn: Binding(get: { analysisVM.isCloudConsentRemembered }, set: { analysisVM.setCloudConsentRemembered($0) })).font(CRFont.bodySmall)
                }
                HStack(spacing: 8) {
                    Button("保存配置") { Task { await analysisVM.saveLLMConfiguration() } }.buttonStyle(CRSecondaryButtonStyle())
                    Button(analysisVM.isTestingConnection ? "测试中…" : "测试连接") { Task { await analysisVM.testConnection() } }.buttonStyle(CRPrimaryButtonStyle()).disabled(analysisVM.isTestingConnection); Spacer()
                }
                if let msg = analysisVM.connectionTestMessage {
                    HStack(alignment: .top, spacing: 6) {
                        Text(msg).font(CRFont.bodySmall).foregroundStyle(CRTheme.textSecondary).frame(maxWidth: .infinity, alignment: .leading)
                        if !analysisVM.isTestingConnection {
                            Button { analysisVM.dismissConnectionTestMessage() } label: {
                                Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(CRTheme.textTertiary)
                            }.buttonStyle(.plain).help("关闭提示").accessibilityLabel("关闭提示")
                        }
                    }
                }
            }.crCard(padding: 14)
        }
    }

    private func sliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, suffix: String) -> some View {
        HStack {
            Text(title).font(CRFont.bodySmall).foregroundStyle(CRTheme.textSecondary); Spacer()
            Slider(value: value, in: range, step: 2).frame(width: 220)
            Text("\(Int(value.wrappedValue)) \(suffix)").font(CRFont.mono).foregroundStyle(CRTheme.textPrimary)
        }
    }

    private func formRow(_ label: String, placeholder: String, text: Binding<String>) -> some View {
        HStack(spacing: 8) {
            Text(label).font(CRFont.bodySmall).foregroundStyle(CRTheme.textSecondary).frame(width: 72, alignment: .leading)
            TextField(placeholder, text: text).textFieldStyle(.plain).font(CRFont.bodySmall).padding(.horizontal, 8).padding(.vertical, 6).crSurface(fill: CRTheme.inset, radius: 5)
        }
    }

    private func statusRow(_ title: String, value: String, ok: Bool? = nil) -> some View {
        let icon = ok.map { $0 ? "checkmark.circle.fill" : "exclamationmark.circle.fill" } ?? "info.circle"
        let tint = ok.map { $0 ? CRTheme.green : CRTheme.amber } ?? CRTheme.textSecondary
        return HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(tint).frame(width: 14).accessibilityHidden(true)
            Text(title).font(CRFont.bodySmallMedium).foregroundStyle(CRTheme.textPrimary).frame(width: 110, alignment: .leading)
            Text(value).font(CRFont.monoSmall).foregroundStyle(CRTheme.textSecondary).lineLimit(1).truncationMode(.middle)
        }
    }
}

struct CRJobPanel: View {
    @Bindable var appState: AppState; @Bindable var hudVM: JobHUDViewModel
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack { Text("转录字幕任务").font(CRFont.headline).foregroundStyle(CRTheme.textPrimary); Spacer(); Text("\(hudVM.activeJobs.count) 个进行中").font(CRFont.monoSmall).foregroundStyle(CRTheme.textSecondary) }
            if hudVM.jobs.isEmpty {
                Text("当前没有正在运行或排队的转录字幕任务。").font(CRFont.bodySmall).foregroundStyle(CRTheme.textSecondary).frame(maxWidth: .infinity, alignment: .center).padding(.vertical, 16)
            } else {
                ScrollView { LazyVStack(spacing: 8) { ForEach(hudVM.jobs) { jobRow($0) } } }.frame(maxHeight: 280)
            }
        }.padding(14).frame(width: 330)
    }

    private func jobRow(_ job: AIJob) -> some View {
        let tint: Color = switch job.status { case .queued: CRTheme.textSecondary; case .running: CRTheme.accentText; case .completed: CRTheme.green; case .failed: CRTheme.red; case .cancelled: CRTheme.amber }
        let title = appState.allVideos.first(where: { $0.id == job.videoId })?.title ?? CRJobLabels.title(for: job.jobType)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(CRFont.bodySmallMedium).foregroundStyle(CRTheme.textPrimary).lineLimit(1).truncationMode(.tail)
                CRChip(text: CRJobLabels.statusText(for: job.status), tint: tint); Spacer()
                if job.status == .running || job.status == .queued { Button("取消") { Task { await hudVM.cancel(jobId: job.id) } }.buttonStyle(CRSecondaryButtonStyle(height: 22, horizontalPadding: 8)) }
                else if job.status == .failed { Button("重试") { Task { await appState.retryJob(job) } }.buttonStyle(CRSecondaryButtonStyle(height: 22, horizontalPadding: 8)) }
            }
            if job.status == .running || job.status == .queued {
                HStack { Text(job.stageLabel ?? "处理中…").font(CRFont.monoSmall).foregroundStyle(CRTheme.textSecondary); Spacer(); Text("\(Int(job.progress * 100))%").font(CRFont.monoSmall).foregroundStyle(CRTheme.textSecondary) }
                CRProgressBar(value: job.progress)
            } else if let err = job.errorMessage, job.status == .failed {
                Text(err).font(CRFont.bodySmall).foregroundStyle(CRTheme.red).lineLimit(2)
            }
        }.crCard(padding: 10, fill: CRTheme.card, radius: CRTheme.radiusCard)
    }
}

enum CRJobLabels {
    static func title(for type: AIJobType) -> String {
        switch type { case .asr: "转录字幕"; case .summarize: "AI 视频总结"; case .chapters: "智能章节划分"; case .chapterSummary: "章节摘要"; case .qa: "AI 视频问答"; case .highlights: "精彩片段" }
    }
    static func statusText(for status: AIJobStatus) -> String {
        switch status { case .queued: "排队中"; case .running: "进行中"; case .completed: "已完成"; case .failed: "失败"; case .cancelled: "已取消" }
    }
}

struct CRCloudConsentSheet: View {
    @Bindable var analysisVM: AnalysisViewModel
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "hand.raised.fill").font(.system(size: 24)).foregroundStyle(CRTheme.amber).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("确认发送字幕到外部 AI 服务？").font(CRFont.titleMedium).foregroundStyle(CRTheme.textPrimary)
                    Text("用途：\(analysisVM.pendingConsentPurpose?.label ?? "AI 分析") · 主机：\(analysisVM.llmConfig.baseURL.host ?? "remote")").font(CRFont.bodySmall).foregroundStyle(CRTheme.textSecondary)
                }
            }
            Text("ChapReel 永远不会上传本地视频或音频文件，仅将当前视频的纯字幕文本及您附加的参考资料文本发送给您配置的外部模型端点。")
                .font(CRFont.bodySmall).foregroundStyle(CRTheme.textBodyMuted).lineSpacing(3).crCard(padding: 12, fill: CRTheme.card)
            Toggle("记住此主机的选择（之后不再弹窗）", isOn: $analysisVM.rememberCloudConsent).font(CRFont.bodySmall)
            HStack {
                Spacer()
                Button("取消") { analysisVM.cancelCloudConsent() }.buttonStyle(CRSecondaryButtonStyle())
                Button("同意并继续") { Task { await analysisVM.confirmCloudConsent() } }.buttonStyle(CRPrimaryButtonStyle())
            }
        }.padding(20).frame(width: 460).background(CRTheme.windowBackground)
    }
}
