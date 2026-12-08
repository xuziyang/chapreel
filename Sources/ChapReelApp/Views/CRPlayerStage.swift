import ChapReelCore
import ChapReelPlayer
import SwiftUI

struct CRPlayerStage: View {
    @Bindable var appState: AppState
    @Bindable var playerVM: PlayerViewModel

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                CRTheme.stage
                MPVVideoRepresentable(engine: playerVM.engine).frame(maxWidth: .infinity, maxHeight: .infinity)
                if appState.subtitleViewModel.isOverlaySubtitleEnabled,
                   let cue = appState.subtitleViewModel.activeCue,
                   !cue.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    CRSubtitleCanvasOverlay(text: cue.text, fontSize: playerVM.subtitleFontSize, bottomOffset: playerVM.subtitleBottomOffset)
                }
                if appState.isFloatingMiniPlayer { miniPlayerOverlay }
                if let error = playerVM.errorMessage {
                    stageBanner(icon: "exclamationmark.triangle.fill", tint: CRTheme.amber, message: error) {
                        HStack(spacing: 6) {
                            Button("返回") { Task { await appState.returnToLibrary() } }.buttonStyle(CRSecondaryButtonStyle(height: 24))
                            Button { playerVM.dismissErrorMessage() } label: {
                                Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(CRTheme.textSecondary)
                            }.buttonStyle(.plain).accessibilityLabel("关闭错误提示").help("关闭错误提示")
                        }
                    }
                } else if let status = playerVM.statusMessage {
                    stageBanner(icon: "checkmark.circle.fill", tint: CRTheme.green, message: status) {
                        Button { playerVM.dismissStatusMessage() } label: {
                            Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(CRTheme.textSecondary)
                        }.buttonStyle(.plain).accessibilityLabel("关闭播放提示").help("关闭播放提示")
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity).clipped().contentShape(Rectangle())
            .onTapGesture(count: 2) { if !appState.isFloatingMiniPlayer { appState.toggleFullscreen() } }
            .onTapGesture { Task { await playerVM.togglePlayPause() } }
            if !appState.isFloatingMiniPlayer { CRPlayerControlBar(appState: appState, playerVM: playerVM) }
        }
    }

    private var miniPlayerOverlay: some View {
        VStack {
            HStack {
                miniButton("恢复主窗口", icon: "pip.exit", help: "恢复主窗口 (⇧⌘P)") {
                    appState.toggleFloatingMiniPlayer()
                }
                Spacer()
                let isPlaying = playerVM.playbackState.isPlaying
                miniButton(isPlaying ? "暂停" : "播放", icon: isPlaying ? "pause.fill" : "play.fill", help: isPlaying ? "暂停（空格）" : "播放（空格）") {
                    Task { await playerVM.togglePlayPause() }
                }
            }.padding(10)
            Spacer()
        }
    }

    private func miniButton(_ title: String, icon: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).labelStyle(.iconOnly).font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white).frame(width: 28, height: 28)
                .background(Color.black.opacity(0.65), in: Circle()).contentShape(Rectangle())
        }.buttonStyle(.plain).help(help)
    }

    private func stageBanner<Action: View>(icon: String, tint: Color, message: String, @ViewBuilder action: () -> Action) -> some View {
        VStack {
            HStack(spacing: 8) {
                Image(systemName: icon).foregroundStyle(tint)
                Text(message).font(CRFont.bodySmall).foregroundStyle(CRTheme.textPrimary).lineLimit(2)
                action()
            }.padding(.horizontal, 12).padding(.vertical, 8).crSurface(fill: CRTheme.sidebar.opacity(0.94), radius: CRTheme.radiusCard).padding(.top, 14)
            Spacer()
        }.transition(.opacity)
    }
}

struct CRSubtitleCanvasOverlay: View {
    let text: String; let fontSize: Double; let bottomOffset: Double
    var body: some View {
        VStack {
            Spacer()
            Text(text).font(.system(size: CGFloat(max(14, fontSize * 0.72)), weight: .semibold)).foregroundStyle(.white)
                .multilineTextAlignment(.center).padding(.horizontal, 14).padding(.vertical, 6)
                .background(Color.black.opacity(0.66), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .shadow(color: .black.opacity(0.45), radius: 6, y: 2).padding(.horizontal, 36).padding(.bottom, CGFloat(bottomOffset))
        }.allowsHitTesting(false)
    }
}

struct CRPlayerControlBar: View {
    @Bindable var appState: AppState; @Bindable var playerVM: PlayerViewModel
    private static let speedPresets: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0]

    private var overlaySubtitlesEnabled: Bool { appState.subtitleViewModel.isOverlaySubtitleEnabled }
    private var hasOverlaySubtitles: Bool { !appState.subtitleViewModel.cues.isEmpty }
    private var nativeSubtitlesEnabled: Bool {
        playerVM.playbackState.currentSubtitleTrackId != nil || playerVM.subtitleTracks.contains(where: \.isSelected)
    }
    private var subtitlesVisible: Bool { (overlaySubtitlesEnabled && hasOverlaySubtitles) || nativeSubtitlesEnabled }
    private var subtitlesAvailable: Bool { hasOverlaySubtitles || !playerVM.subtitleTracks.isEmpty }

    var body: some View {
        VStack(spacing: 8) {
            CRChapterTimeline(playerVM: playerVM, analysisVM: appState.analysisViewModel, chapters: playerVM.chapters)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    timeDisplay(showChapter: true)
                    Spacer(minLength: 8)
                    transportControls
                    Spacer(minLength: 8)
                    optionControls(compact: false)
                }
                VStack(spacing: 6) {
                    HStack {
                        timeDisplay(showChapter: false)
                        Spacer(minLength: 4)
                        transportControls
                    }
                    optionControls(compact: true).frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }.padding(.horizontal, 14).padding(.vertical, 10).background(CRTheme.controlBar)
            .overlay(alignment: .top) { Rectangle().fill(CRTheme.hairline).frame(height: 1) }
    }

    private func timeDisplay(showChapter: Bool) -> some View {
        HStack(spacing: 4) {
            Text(TimestampFormatter.formatDisplay(playerVM.displayedPositionMs)).foregroundStyle(CRTheme.textPrimary)
            Text("/").foregroundStyle(CRTheme.textTertiary)
            Text(TimestampFormatter.formatDisplay(playerVM.playbackState.durationMs)).foregroundStyle(CRTheme.textSecondary)
            if showChapter, let chapter = appState.analysisViewModel.activeChapter {
                CRTimestampPill(text: "第\(appState.analysisViewModel.displayNumber(for: chapter))章 · \(chapter.title)", isActive: true)
                    .lineLimit(1).frame(maxWidth: 185, alignment: .leading).padding(.leading, 4)
            }
        }.font(CRFont.mono)
    }

    private var transportControls: some View {
        let isEmptyQueue = appState.playbackQueue.isEmpty
        let isPlaying = playerVM.playbackState.isPlaying
        let skipSeconds = KeyboardShortcutMonitor.seekIntervalSeconds
        let skipMs = skipSeconds * 1_000
        return HStack(spacing: 4) {
            controlButton("上一个视频", icon: "backward.end.fill", disabled: isEmptyQueue) {
                Task { await appState.playPrevious() }
            }
            controlButton("快退 \(skipSeconds) 秒", icon: "gobackward.\(skipSeconds)", disabled: playerVM.currentVideo == nil, shortcut: "←") {
                Task { await playerVM.seekRelative(deltaMs: -skipMs) }
            }
            Button { Task { await playerVM.togglePlayPause() } } label: {
                Label(isPlaying ? "暂停" : "播放", systemImage: isPlaying ? "pause.fill" : "play.fill")
                    .labelStyle(.iconOnly).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: 30, height: 30).background(CRTheme.accent, in: Circle()).contentShape(Rectangle())
            }.buttonStyle(.plain).help(isPlaying ? "暂停（空格）" : "播放（空格）")
            controlButton("快进 \(skipSeconds) 秒", icon: "goforward.\(skipSeconds)", disabled: playerVM.currentVideo == nil, shortcut: "→") {
                Task { await playerVM.seekRelative(deltaMs: skipMs) }
            }
            controlButton("下一个视频", icon: "forward.end.fill", disabled: isEmptyQueue) {
                Task { await appState.playNext() }
            }
        }
    }

    private func optionControls(compact: Bool) -> some View {
        let isFullscreen = appState.isFullscreen
        let fullscreenAction = isFullscreen ? "退出全屏" : "进入全屏"
        return HStack(spacing: compact ? 4 : 6) {
            CRVolumeSlider(playerVM: playerVM, compact: compact)
            CRDropdownButton(title: speedLabel(playerVM.playbackState.playbackRate), accessibilityName: "播放倍速", height: 26, fill: CRTheme.card.opacity(0.95)) {
                ForEach(Self.speedPresets, id: \.self) { rate in
                    Button { Task { await playerVM.setRate(rate) } } label: {
                        Text(speedLabel(rate))
                        if abs(playerVM.playbackState.playbackRate - rate) < 0.01 { Image(systemName: "checkmark") }
                    }
                }
            }.accessibilityValue(speedLabel(playerVM.playbackState.playbackRate)).help("播放倍速（[ / ] / 1）")

            Button { Task { await appState.toggleSubtitleDisplay() } } label: {
                Image(systemName: subtitlesVisible ? "captions.bubble.fill" : CRMediaIcon.subtitles)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(subtitlesVisible ? CRTheme.accentText : CRTheme.textSecondary)
                    .frame(width: 28, height: 28)
                    .background(subtitlesVisible ? CRTheme.accent.opacity(0.18) : Color.clear, in: RoundedRectangle(cornerRadius: CRTheme.radiusControl))
            }
            .buttonStyle(.plain)
            .disabled(!subtitlesAvailable)
            .accessibilityLabel("显示字幕")
            .accessibilityValue(subtitlesVisible ? "已开启" : "已关闭")
            .accessibilityAddTraits(subtitlesVisible ? .isSelected : [])
            .help(subtitlesVisible ? "隐藏字幕" : "显示字幕")

            Button { playerVM.isSubtitleStylePopoverPresented.toggle() } label: {
                Label("字幕样式", systemImage: "slider.horizontal.3").labelStyle(.iconOnly)
            }
            .buttonStyle(CRIconButtonStyle(isActive: playerVM.isSubtitleStylePopoverPresented))
            .accessibilityValue(playerVM.isSubtitleStylePopoverPresented ? "已展开" : "已收起")
            .help("字幕样式（字号与底部位置）")
            .popover(isPresented: $playerVM.isSubtitleStylePopoverPresented, arrowEdge: .top) {
                CRSubtitleStylePopover(appState: appState, playerVM: playerVM)
            }
            if playerVM.audioTracks.count > 1 {
                CRMenuTrigger(title: "切换音轨") {
                    ForEach(playerVM.audioTracks) { track in
                        Button { Task { await playerVM.selectAudioTrack(id: track.id) } } label: {
                            Text(trackTitle(track))
                            if track.isSelected { Image(systemName: "checkmark") }
                        }
                    }
                } label: {
                    Image(systemName: "waveform").font(.system(size: 13))
                        .foregroundStyle(CRTheme.textSecondary).frame(width: 28, height: 28)
                }.accessibilityValue(playerVM.audioTracks.first(where: \.isSelected).map(trackTitle) ?? "未选择").help("切换音轨")
            }
            controlButton("打开迷你悬浮窗", icon: "pip.enter", shortcut: "⇧⌘P") { appState.toggleFloatingMiniPlayer() }
            controlButton(fullscreenAction, icon: isFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right", shortcut: "F") {
                appState.toggleFullscreen()
            }
        }.fixedSize(horizontal: true, vertical: false)
    }

    private func trackTitle(_ t: MediaTrackInfo) -> String { let p = [t.title, t.language].compactMap { $0 }.filter { !$0.isEmpty }; return p.isEmpty ? "轨道 \(t.id)" : p.joined(separator: " · ") }
    private func controlButton(_ title: String, icon: String, disabled: Bool = false, shortcut: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).labelStyle(.iconOnly)
        }.buttonStyle(CRIconButtonStyle()).disabled(disabled)
            .help(shortcut.map { "\(title) (\($0))" } ?? title)
    }

    private func speedLabel(_ rate: Double) -> String { abs(rate.rounded() - rate) < 0.01 ? "\(Int(rate))x" : "\(String(format: "%.2g", rate))x" }
}

struct CRChapterTimeline: View {
    @Bindable var playerVM: PlayerViewModel; @Bindable var analysisVM: AnalysisViewModel; let chapters: [Chapter]
    var body: some View {
        let durMs = max(1, playerVM.playbackState.durationMs)
        let progress = playerVM.playbackState.durationMs > 0 ? min(1.0, max(0.0, Double(playerVM.displayedPositionMs) / Double(durMs))) : 0.0
        let position = TimestampFormatter.formatDisplay(playerVM.displayedPositionMs)
        let duration = TimestampFormatter.formatDisplay(playerVM.playbackState.durationMs)
        GeometryReader { proxy in
            let w = max(1, proxy.size.width)
            ZStack(alignment: .leading) {
                Capsule().fill(CRTheme.textPrimary.opacity(0.14)).frame(height: 4)
                Capsule().fill(CRTheme.accent).frame(width: max(0, w * progress), height: 4)
                ForEach(chapters) { ch in
                    let f = min(1.0, max(0.0, Double(ch.startMs) / Double(durMs)))
                    if f > 0.005 { Rectangle().fill(CRTheme.controlBar).frame(width: 2.5, height: 8).offset(x: w * f - 1) }
                }
                Circle().fill(.white).shadow(color: .black.opacity(0.35), radius: 2, y: 1).frame(width: 11, height: 11).offset(x: max(0, min(w - 11, w * progress - 5.5)))
                if let hf = analysisVM.scrubHoverFraction, playerVM.playbackState.durationMs > 0 {
                    let ms = Int64(Double(durMs) * hf)
                    let label = analysisVM.scrubHoverChapter.map { "\(TimestampFormatter.formatDisplay(ms)) · 第\(analysisVM.displayNumber(for: $0))章 \($0.title)" } ?? TimestampFormatter.formatDisplay(ms)
                    VStack(spacing: 5) {
                        if let frame = playerVM.hoverPreviewImage {
                            Image(nsImage: frame).resizable().aspectRatio(contentMode: .fill)
                                .frame(width: 148, height: 83).clipped()
                                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 1))
                        } else {
                            ZStack {
                                RoundedRectangle(cornerRadius: 5, style: .continuous).fill(CRTheme.card)
                                Image(systemName: "photo").font(.system(size: 18)).foregroundStyle(CRTheme.textTertiary)
                            }.frame(width: 148, height: 83)
                        }
                        Text(label).font(CRFont.monoSmall).foregroundStyle(CRTheme.textPrimary).lineLimit(1)
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .crSurface(fill: CRTheme.card, radius: 5)
                    }
                    .position(x: min(max(82, w * hf), max(82, w - 82)), y: -62).allowsHitTesting(false)
                }
            }
            .frame(height: 16).contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let loc):
                    let f = min(1.0, max(0.0, loc.x / w))
                    analysisVM.updateHoverPosition(fraction: f, durationMs: playerVM.playbackState.durationMs)
                    playerVM.requestHoverFramePreview(atMs: Int64(Double(durMs) * f))
                default:
                    analysisVM.updateHoverPosition(fraction: nil, durationMs: playerVM.playbackState.durationMs)
                    playerVM.clearHoverFramePreview()
                }
            }
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { val in guard playerVM.playbackState.durationMs > 0 else { return }; let f = min(1.0, max(0.0, val.location.x / w)); playerVM.isScrubbing = true; playerVM.scrubPositionMs = Int64(Double(playerVM.playbackState.durationMs) * f); analysisVM.updateHoverPosition(fraction: f, durationMs: playerVM.playbackState.durationMs); playerVM.requestHoverFramePreview(atMs: Int64(Double(durMs) * f)) }
                .onEnded { val in guard playerVM.playbackState.durationMs > 0 else { playerVM.isScrubbing = false; return }; let target = Int64(Double(playerVM.playbackState.durationMs) * min(1.0, max(0.0, val.location.x / w))); playerVM.isScrubbing = false; Task { await playerVM.seek(toMs: target) } })
        }.frame(height: 16)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("播放进度")
            .accessibilityValue("\(position) / \(duration)")
            .accessibilityAdjustableAction { direction in
                let interval = KeyboardShortcutMonitor.seekIntervalSeconds * 1_000
                switch direction {
                case .increment: Task { await playerVM.seekRelative(deltaMs: interval) }
                case .decrement: Task { await playerVM.seekRelative(deltaMs: -interval) }
                @unknown default: break
                }
            }
    }
}

struct CRVolumeSlider: View {
    @Bindable var playerVM: PlayerViewModel
    let compact: Bool
    var body: some View {
        let vol = min(1.0, max(0.0, playerVM.playbackState.volume)), muted = playerVM.playbackState.isMuted
        let percent = Int((vol * 100).rounded())
        let frac = muted ? 0.0 : vol
        let icon: String = switch (muted, vol) {
        case (true, _): "speaker.slash.fill"
        case (_, ...0.005): "speaker.fill"
        case (_, ..<0.34): "speaker.wave.1.fill"
        case (_, ..<0.67): "speaker.wave.2.fill"
        default: "speaker.wave.3.fill"
        }
        let action = muted ? "取消静音" : "静音"
        HStack(spacing: 5) {
            Button { Task { await playerVM.toggleMute() } } label: {
                Label(action, systemImage: icon).labelStyle(.iconOnly)
            }.buttonStyle(CRIconButtonStyle()).help("\(action) (M)")
                .accessibilityValue(muted ? "已静音" : "音量 \(percent)%")
            GeometryReader { proxy in
                let w = max(1, proxy.size.width)
                ZStack(alignment: .leading) {
                    Capsule().fill(CRTheme.textPrimary.opacity(0.14)).frame(height: 3.5)
                    Capsule().fill(CRTheme.textSecondary).frame(width: max(0, w * frac), height: 3.5)
                }.frame(height: 16).contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { val in Task { await playerVM.setVolume(min(1.0, max(0.0, val.location.x / w))) } })
            }.frame(width: compact ? 48 : 56, height: 16)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("音量")
                .accessibilityValue("\(percent)%")
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: Task { await playerVM.setVolume(min(1.0, vol + 0.05)) }
                    case .decrement: Task { await playerVM.setVolume(max(0.0, vol - 0.05)) }
                    @unknown default: break
                    }
                }
        }
    }
}

struct CRSubtitleStylePopover: View {
    let appState: AppState
    @Bindable var playerVM: PlayerViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("显示屏幕字幕条", isOn: Binding(
                get: { appState.subtitleViewModel.isOverlaySubtitleEnabled },
                set: { enabled in
                    if enabled != appState.subtitleViewModel.isOverlaySubtitleEnabled { appState.toggleOverlaySubtitles() }
                }
            )).font(CRFont.bodySmall).disabled(appState.subtitleViewModel.cues.isEmpty)
            sliderRow("字幕字号", label: "\(Int(playerVM.subtitleFontSize)) px", value: $playerVM.subtitleFontSize, range: 16...48)
            sliderRow("底部边距", label: "\(Int(playerVM.subtitleBottomOffset)) pt", value: $playerVM.subtitleBottomOffset, range: 8...96)
        }.padding(14).frame(width: 240)
    }
    private func sliderRow(_ title: String, label: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack { Text(title).font(CRFont.bodySmall); Spacer(); Text(label).font(CRFont.mono).foregroundStyle(CRTheme.textSecondary) }
            Slider(value: value, in: range, step: 2) { Text(title) }
                .onChange(of: value.wrappedValue) { _, _ in Task { await playerVM.updateSubtitleStyle() } }
        }
    }
}
