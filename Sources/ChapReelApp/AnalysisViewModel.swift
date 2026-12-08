import AppKit
import ChapReelAI
import ChapReelCore
import Foundation
import Observation
import UniformTypeIdentifiers

enum AppSettingsTab: String, CaseIterable, Identifiable {
    case general, asr, llm
    var id: String { rawValue }
    var label: String {
        switch self {
        case .general: return "外观与通用"
        case .asr: return "本地语音识别 (ASR)"
        case .llm: return "AI 大模型"
        }
    }
}

enum CloudConsentPurpose: Sendable {
    case summary, chapters, chapterSummary, qa, calibrateSubtitles
    var label: String {
        switch self {
        case .summary: return "AI 视频总结"
        case .chapters: return "智能章节划分"
        case .chapterSummary: return "按章节生成总结"
        case .qa: return "AI 视频问答"
        case .calibrateSubtitles: return "AI 字幕校准"
        }
    }
}

enum AnalysisFeedbackScope: Hashable {
    case summary, chapters, qa, calibration, references
}

enum AnalysisOperation: Hashable, Sendable {
    case summary, chapters, chapterSummary, qa, calibrateSubtitles

    var feedbackScope: AnalysisFeedbackScope {
        switch self {
        case .summary: return .summary
        case .chapters, .chapterSummary: return .chapters
        case .qa: return .qa
        case .calibrateSubtitles: return .calibration
        }
    }
}

struct AnalysisRunState: Equatable {
    var isRunning = false
    var stageLabel: String?
    var progress: Double = 0
}

private struct AnalysisRunKey: Hashable {
    let videoId: UUID
    let operation: AnalysisOperation
}

private enum PendingConsentAction {
    case summary(VideoItem, [SubtitleCue], String)
    case chapters(VideoItem, [SubtitleCue], String, String)
    case chapterSummary(VideoItem, UUID?, [SubtitleCue], String, [Chapter])
    case qa(VideoItem, String, [SubtitleCue], String, Int64?, [Chapter])
    case calibrateSubtitles(VideoItem, [SubtitleCue], String)

    var purpose: CloudConsentPurpose {
        switch self {
        case .summary: return .summary
        case .chapters: return .chapters
        case .chapterSummary: return .chapterSummary
        case .qa: return .qa
        case .calibrateSubtitles: return .calibrateSubtitles
        }
    }
}

/// Manages AI summary, chapters, inline chapter editing, Q&A, local file API key storage, and cloud consent.
@MainActor
@Observable
final class AnalysisViewModel {
    private static let configDefaultsKey = "chapreel.llm.configuration"
    private static let consentedHostsDefaultsKey = "chapreel.llm.cloudConsentedHosts"
    private static let chapterPromptDefaultsKey = "chapreel.chapters.prompt"

    var summary: VideoSummary?
    var chapters: [Chapter] = []
    var activeChapterId: UUID?
    var scrubHoverChapter: Chapter?
    var scrubHoverFraction: Double?

    var summaryState: AnalysisRunState { state(for: .summary) }
    var chaptersState: AnalysisRunState { state(for: .chapters) }
    var chapterSummaryState: AnalysisRunState { state(for: .chapterSummary) }
    var qaState: AnalysisRunState { state(for: .qa) }
    var calibrationState: AnalysisRunState { state(for: .calibrateSubtitles) }

    var references: [ReferenceMaterial] = []
    var isReferencesExpanded: Bool = false
    var referenceURLDraft: String = ""
    var isAddingReference: Bool = false

    var qaExchanges: [VideoQAExchange] = []
    var qaDraft: String = ""
    private var noticesByScope: [AnalysisFeedbackScope: String] = [:]
    private var errorsByScope: [AnalysisFeedbackScope: String] = [:]

    var llmConfig: LLMConfiguration
    var baseURLText: String
    var apiKeyInput: String = ""
    var hasStoredAPIKey: Bool = false
    var connectionTestMessage: String?
    var isTestingConnection: Bool = false
    private var consentedCloudHosts: Set<String>

    var isCloudConsentSheetPresented: Bool = false
    var pendingConsentPurpose: CloudConsentPurpose?
    var rememberCloudConsent: Bool = false
    private var pendingAction: PendingConsentAction?

    var editingChapterId: UUID?
    var editChapterTitle: String = ""
    var editChapterSummary: String = ""
    var editChapterStartTimeText: String = ""

    /// Custom chaptering prompt appended to every chapter-generation pass; persisted across launches.
    var chapterPromptDraft: String
    var isChapterPromptEditorVisible: Bool = false

    var onChaptersChanged: (([Chapter]) -> Void)?
    var onAnalysisPersisted: ((UUID) -> Void)?
    var onSubtitlesCalibrated: ((UUID) -> Void)?

    private let analysisRepository: (any AnalysisRepository)?
    private let referenceRepository: (any ReferenceMaterialRepository)?
    private let subtitleRepository: (any SubtitleRepository)?
    private let secretStore: any SecretStore
    private let transport: any HTTPTransport
    private let userDefaults: UserDefaults
    private var currentVideoId: UUID?
    private var runStates: [AnalysisRunKey: AnalysisRunState] = [:]
    @ObservationIgnored private var activeTasks: [AnalysisRunKey: Task<Void, Never>] = [:]
    @ObservationIgnored private var activeRunIds: [AnalysisRunKey: UUID] = [:]
    @ObservationIgnored private var noticeDismissTasks: [AnalysisFeedbackScope: Task<Void, Never>] = [:]
    @ObservationIgnored private var connectionMessageDismissTask: Task<Void, Never>?
    private var lastPositionMs: Int64 = 0

    init(
        analysisRepository: (any AnalysisRepository)?,
        referenceRepository: (any ReferenceMaterialRepository)? = nil,
        subtitleRepository: (any SubtitleRepository)? = nil,
        secretStore: any SecretStore = FileSecretStore(),
        transport: any HTTPTransport = URLSessionHTTPTransport(),
        userDefaults: UserDefaults = .standard
    ) {
        self.analysisRepository = analysisRepository
        self.referenceRepository = referenceRepository
        self.subtitleRepository = subtitleRepository
        self.secretStore = secretStore
        self.transport = transport
        self.userDefaults = userDefaults

        let loadedConfig = userDefaults.data(forKey: Self.configDefaultsKey)
            .flatMap { try? JSONDecoder().decode(LLMConfiguration.self, from: $0) } ?? .ollamaDefault
        self.llmConfig = loadedConfig
        self.baseURLText = loadedConfig.baseURL.absoluteString
        self.consentedCloudHosts = Set(userDefaults.stringArray(forKey: Self.consentedHostsDefaultsKey) ?? [])
        self.chapterPromptDraft = userDefaults.string(forKey: Self.chapterPromptDefaultsKey) ?? ""
        Task { await refreshAPIKeyState() }
    }

    var previewIsLocalEndpoint: Bool {
        let trimmed = baseURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed), url.host != nil {
            return LLMConfiguration(kind: llmConfig.kind, baseURL: url, modelName: llmConfig.modelName).isLocalEndpoint
        }
        return llmConfig.isLocalEndpoint
    }

    var isCloudConsentRemembered: Bool {
        Self.consentHostKey(for: llmConfig.baseURL).map { consentedCloudHosts.contains($0) } ?? false
    }

    func setCloudConsentRemembered(_ granted: Bool) {
        guard let host = Self.consentHostKey(for: llmConfig.baseURL) else { return }
        if granted { consentedCloudHosts.insert(host) } else { consentedCloudHosts.remove(host) }
        userDefaults.set(Array(consentedCloudHosts).sorted(), forKey: Self.consentedHostsDefaultsKey)
    }

    private static func consentHostKey(for url: URL) -> String? {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        return "\(host):\(url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80))"
    }

    func loadAnalysis(for video: VideoItem?) async {
        if video?.id != currentVideoId {
            if let previousId = currentVideoId {
                cancel(.qa, for: previousId)
            }
            qaExchanges = []
            qaDraft = ""
            references = []
            referenceURLDraft = ""
            cancelCloudConsent()
        }
        currentVideoId = video?.id
        clearAllFeedback()
        cancelEditChapter()
        scrubHoverChapter = nil

        guard let video, let analysisRepository else {
            summary = nil
            chapters = []
            references = []
            activeChapterId = nil
            onChaptersChanged?([])
            return
        }

        do {
            async let loadedSummary = analysisRepository.fetchLatestSummary(videoId: video.id)
            async let loadedChapters = analysisRepository.fetchChapters(videoId: video.id)
            async let loadedReferences = fetchReferences(videoId: video.id)
            summary = try await loadedSummary
            chapters = (try await loadedChapters).sortedByTimeline()
            references = (try? await loadedReferences) ?? []
            onChaptersChanged?(chapters)
            updatePlaybackPosition(ms: lastPositionMs)
        } catch {
            AppLog.ai.error("Failed to load analysis for video \(video.id.uuidString): \(AppLog.truncate(error.localizedDescription))")
            let message = "加载 AI 分析结果失败：\(error.localizedDescription)"
            showError(message, in: .summary)
            showError(message, in: .chapters)
        }
    }

    private func fetchReferences(videoId: UUID) async throws -> [ReferenceMaterial] {
        try await referenceRepository?.fetch(videoId: videoId) ?? []
    }

    func updatePlaybackPosition(ms positionMs: Int64) {
        lastPositionMs = positionMs
        let matched = VideoWatchStatus.currentChapter(for: positionMs, in: chapters)
        if matched?.id != activeChapterId { activeChapterId = matched?.id }
    }

    var activeChapter: Chapter? { activeChapterId.flatMap { id in chapters.first { $0.id == id } } }
    func displayNumber(for chapter: Chapter) -> Int { (chapters.firstIndex { $0.id == chapter.id } ?? 0) + 1 }

    func updateHoverPosition(fraction: Double?, durationMs: Int64) {
        scrubHoverFraction = fraction
        guard let fraction, durationMs > 0, !chapters.isEmpty else {
            if scrubHoverChapter != nil { scrubHoverChapter = nil }
            return
        }
        let targetMs = Int64(Double(durationMs) * min(1.0, max(0.0, fraction)))
        let found = VideoWatchStatus.currentChapter(for: targetMs, in: chapters) ?? chapters.first
        if found?.id != scrubHoverChapter?.id { scrubHoverChapter = found }
    }

    func previousChapter(fromMs positionMs: Int64) -> Chapter? {
        guard !chapters.isEmpty else { return nil }
        guard let idx = chapters.lastIndex(where: { positionMs >= $0.startMs }) else { return chapters.first }
        return (positionMs - chapters[idx].startMs > 3_000 || idx == 0) ? chapters[idx] : chapters[idx - 1]
    }

    func nextChapter(fromMs positionMs: Int64) -> Chapter? { chapters.first { $0.startMs > positionMs + 500 } }

    func selectProviderKind(_ kind: LLMProviderKind) {
        applyPreset(LLMConfiguration(kind: kind, baseURL: kind.defaultBaseURL, modelName: kind.defaultModelName))
    }

    func applyPreset(_ preset: LLMConfiguration) {
        llmConfig = preset
        baseURLText = preset.baseURL.absoluteString
        dismissConnectionTestMessage()
        Task { await refreshAPIKeyState() }
    }

    func refreshAPIKeyState() async {
        let account = FileSecretStore.accountName(for: llmConfig.kind)
        do {
            let stored = try await secretStore.readSecret(forAccount: account)
            hasStoredAPIKey = !(stored?.isEmpty ?? true)
            apiKeyInput = stored ?? ""
        } catch {
            AppLog.ai.error("Failed to read API secret for account=\(account): \(AppLog.truncate(error.localizedDescription))")
            hasStoredAPIKey = false
        }
    }

    @discardableResult
    func saveLLMConfiguration() async -> Bool {
        let trimmedURL = baseURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URL(string: trimmedURL),
              let scheme = parsed.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              parsed.host != nil else {
            showConnectionTestMessage("无效的 Base URL，请输入完整的 http:// 或 https:// 地址。")
            return false
        }
        let trimmedModel = llmConfig.modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else {
            showConnectionTestMessage("请输入模型名称（Model Name）。")
            return false
        }
        llmConfig.baseURL = parsed
        llmConfig.modelName = trimmedModel
        llmConfig.contextWindowTokens = llmConfig.contextWindowTokens.flatMap { $0 > 0 ? $0 : nil }
        llmConfig.maxTokens = llmConfig.maxTokens.flatMap { $0 > 0 ? $0 : nil }
        if let encoded = try? JSONEncoder().encode(llmConfig) { userDefaults.set(encoded, forKey: Self.configDefaultsKey) }

        let account = FileSecretStore.accountName(for: llmConfig.kind)
        do {
            let trimmedKey = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedKey.isEmpty {
                try await secretStore.deleteSecret(forAccount: account)
                hasStoredAPIKey = false
            } else {
                try await secretStore.saveSecret(trimmedKey, forAccount: account)
                hasStoredAPIKey = true
            }
            showConnectionTestMessage("配置已保存（API Key 已保存在本地受限权限文件中）。", autoDismissAfter: .seconds(3.5))
            AppLog.ai.info("Saved LLM configuration kind=\(llmConfig.kind.rawValue) host=\(parsed.host ?? "unknown") model=\(trimmedModel) hasAPIKey=\(hasStoredAPIKey)")
            return true
        } catch {
            AppLog.ai.error("Failed to save API secret for account=\(account): \(AppLog.truncate(error.localizedDescription))")
            showConnectionTestMessage("保存本地凭据失败：\(error.localizedDescription)")
            return false
        }
    }

    func testConnection() async {
        guard await saveLLMConfiguration() else { return }
        isTestingConnection = true
        showConnectionTestMessage("正在测试模型连接...")
        AppLog.ai.info("Testing LLM connection kind=\(llmConfig.kind.rawValue) host=\(llmConfig.baseURL.host ?? "unknown") model=\(llmConfig.modelName)")
        defer { isTestingConnection = false }
        do {
            let provider = try await LLMProviderFactory.makeProvider(configuration: llmConfig, secretStore: secretStore, transport: transport)
            let reply = try await provider.complete(LLMRequest(
                systemPrompt: "Reply with OK.", userPrompt: "ping", model: llmConfig.modelName,
                temperature: 0, maxTokens: llmConfig.maxTokens.flatMap { $0 > 0 ? $0 : nil } ?? 512, responseJSONObject: false
            ))
            AppLog.ai.info("LLM connection test succeeded kind=\(llmConfig.kind.rawValue) model=\(llmConfig.modelName)")
            showConnectionTestMessage("连接成功：\(reply.prefix(80))", autoDismissAfter: .seconds(5))
        } catch {
            AppLog.ai.error("LLM connection test failed: \(AppLog.truncate(error.localizedDescription))")
            showConnectionTestMessage("连接失败：\(error.localizedDescription)")
        }
    }

    func requestSummaryGeneration(for video: VideoItem, cues: [SubtitleCue], language: String) async {
        guard validateTranscript(cues, in: .summary) else { return }
        await gateOrExecute(.summary(video, cues, language))
    }

    func requestChapterGeneration(for video: VideoItem, cues: [SubtitleCue], language: String) async {
        guard validateTranscript(cues, in: .chapters) else { return }
        let instructions = chapterPromptDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        chapterPromptDraft = instructions
        userDefaults.set(instructions, forKey: Self.chapterPromptDefaultsKey)
        if !instructions.isEmpty {
            AppLog.ai.info("Chapter generation requested with custom instructions chars=\(instructions.count)")
        }
        await gateOrExecute(.chapters(video, cues, language, instructions))
    }

    func requestChapterSummary(for video: VideoItem, chapterId: UUID?, cues: [SubtitleCue], language: String) async {
        guard validateTranscript(cues, in: .chapters) else { return }
        guard !chapters.isEmpty else { showError("请先划分章节，再生成分章总结。", in: .chapters); return }
        if let chapterId, !chapters.contains(where: { $0.id == chapterId }) { showError("找不到要总结的章节。", in: .chapters); return }
        guard runStates[AnalysisRunKey(videoId: video.id, operation: .chapterSummary)]?.isRunning != true else { return }
        await gateOrExecute(.chapterSummary(video, chapterId, cues, language, chapters))
    }

    func requestAnswer(for video: VideoItem, question: String, cues: [SubtitleCue], language: String) async {
        guard validateTranscript(cues, in: .qa) else { return }
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { showError("请输入要提问的内容。", in: .qa); return }
        guard runStates[AnalysisRunKey(videoId: video.id, operation: .qa)]?.isRunning != true else { return }
        await gateOrExecute(.qa(video, trimmed, cues, language, lastPositionMs, chapters))
    }

    func requestSubtitleCalibration(for video: VideoItem, cues: [SubtitleCue], language: String) async {
        guard validateTranscript(cues, in: .calibration) else { return }
        guard runStates[AnalysisRunKey(videoId: video.id, operation: .calibrateSubtitles)]?.isRunning != true else { return }
        await gateOrExecute(.calibrateSubtitles(video, cues, language))
    }

    func importReferenceFiles(urls: [URL], for video: VideoItem) async {
        guard !urls.isEmpty, let referenceRepository else { return }
        isAddingReference = true
        defer { isAddingReference = false }
        dismissError(in: .references)

        let outcome = await Task.detached(priority: .userInitiated) { () -> (materials: [ReferenceMaterial], errors: [String]) in
            let extractor = ReferenceMaterialExtractor()
            var materials: [ReferenceMaterial] = []
            var errors: [String] = []
            for url in urls {
                do {
                    materials.append(try extractor.extractFromFile(url: url, videoId: video.id))
                } catch {
                    errors.append("\(url.lastPathComponent)：\(error.localizedDescription)")
                }
            }
            return (materials, errors)
        }.value

        var savedCount = 0
        var allErrors = outcome.errors
        for material in outcome.materials {
            do {
                try await referenceRepository.upsert(material)
                savedCount += 1
            } catch {
                allErrors.append("\(material.title)：\(error.localizedDescription)")
            }
        }

        if currentVideoId == video.id {
            references = (try? await referenceRepository.fetch(videoId: video.id)) ?? references
        }
        if savedCount > 0 && allErrors.isEmpty {
            AppLog.ai.info("Imported \(savedCount) reference file(s) for video \(video.id.uuidString)")
            showNotice("已添加 \(savedCount) 份参考资料", in: .references)
        } else if savedCount > 0 {
            AppLog.ai.warning("Imported \(savedCount) reference file(s) with errors for video \(video.id.uuidString): \(AppLog.truncate(allErrors.first ?? ""))")
            showError("已添加 \(savedCount) 份，部分失败：\(allErrors.first ?? "")", in: .references)
        } else if let firstError = allErrors.first {
            AppLog.ai.error("Reference file import failed for video \(video.id.uuidString): \(AppLog.truncate(firstError))")
            showError(firstError, in: .references)
        }
    }

    func addReferenceURL(for video: VideoItem) async {
        let raw = referenceURLDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { showError("请输入网页 URL。", in: .references); return }
        guard let referenceRepository else { return }

        isAddingReference = true
        defer { isAddingReference = false }
        dismissError(in: .references)

        let http = transport
        do {
            let material = try await ReferenceMaterialExtractor(transport: http).extractFromURL(raw, videoId: video.id)
            try await referenceRepository.upsert(material)
            if currentVideoId == video.id {
                references = (try? await referenceRepository.fetch(videoId: video.id)) ?? references
                referenceURLDraft = ""
            }
            AppLog.ai.info("Added webpage reference for video \(video.id.uuidString) chars=\(material.extractedText.count)")
            showNotice("已添加网页资料：\(material.title)", in: .references)
        } catch {
            AppLog.ai.error("Failed to add reference URL for video \(video.id.uuidString): \(AppLog.truncate(error.localizedDescription))")
            showError(error.localizedDescription, in: .references)
        }
    }

    func deleteReference(_ material: ReferenceMaterial) async {
        guard let referenceRepository else { return }
        do {
            try await referenceRepository.delete(id: material.id)
            references.removeAll { $0.id == material.id }
            AppLog.ai.info("Deleted reference material id=\(material.id.uuidString)")
            showNotice("已移除参考资料", in: .references)
        } catch {
            AppLog.ai.error("Failed to delete reference material id=\(material.id.uuidString): \(AppLog.truncate(error.localizedDescription))")
            showError("移除参考资料失败：\(error.localizedDescription)", in: .references)
        }
    }

    func notice(for scope: AnalysisFeedbackScope) -> String? { noticesByScope[scope] }
    func error(for scope: AnalysisFeedbackScope) -> String? { errorsByScope[scope] }

    func showNotice(_ message: String, in scope: AnalysisFeedbackScope, autoDismissAfter duration: Duration = .seconds(3.5)) {
        noticeDismissTasks[scope]?.cancel()
        errorsByScope.removeValue(forKey: scope)
        noticesByScope[scope] = message
        noticeDismissTasks[scope] = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.noticesByScope.removeValue(forKey: scope)
            self?.noticeDismissTasks.removeValue(forKey: scope)
        }
    }

    func dismissNotice(in scope: AnalysisFeedbackScope) {
        noticeDismissTasks[scope]?.cancel()
        noticeDismissTasks.removeValue(forKey: scope)
        noticesByScope.removeValue(forKey: scope)
    }

    func showError(_ message: String, in scope: AnalysisFeedbackScope) {
        dismissNotice(in: scope)
        errorsByScope[scope] = message
    }

    func dismissError(in scope: AnalysisFeedbackScope) {
        errorsByScope.removeValue(forKey: scope)
    }

    func clearAllFeedback() {
        for task in noticeDismissTasks.values { task.cancel() }
        noticeDismissTasks.removeAll()
        noticesByScope.removeAll()
        errorsByScope.removeAll()
    }

    func dismissConnectionTestMessage() {
        connectionMessageDismissTask?.cancel()
        connectionMessageDismissTask = nil
        connectionTestMessage = nil
    }

    private func showConnectionTestMessage(_ message: String, autoDismissAfter duration: Duration? = nil) {
        connectionMessageDismissTask?.cancel()
        connectionMessageDismissTask = nil
        connectionTestMessage = message
        guard let duration else { return }
        connectionMessageDismissTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.connectionTestMessage = nil
            self?.connectionMessageDismissTask = nil
        }
    }

    func confirmCloudConsent() async {
        if let purpose = pendingConsentPurpose {
            AppLog.ai.info("Cloud LLM consent granted purpose=\(String(describing: purpose)) host=\(llmConfig.baseURL.host ?? "unknown") remember=\(rememberCloudConsent)")
        }
        if rememberCloudConsent { setCloudConsentRemembered(true) }
        let action = pendingAction
        cancelCloudConsent()
        if let action { await executeAction(action) }
    }

    func cancelCloudConsent() {
        if let purpose = pendingConsentPurpose {
            AppLog.ai.info("Cloud LLM consent cancelled purpose=\(String(describing: purpose)) host=\(llmConfig.baseURL.host ?? "unknown")")
        }
        isCloudConsentSheetPresented = false
        pendingConsentPurpose = nil
        pendingAction = nil
    }

    private func validateTranscript(_ cues: [SubtitleCue], in scope: AnalysisFeedbackScope) -> Bool {
        dismissError(in: scope)
        dismissNotice(in: scope)
        guard !cues.isEmpty else { showError(LLMError.emptyTranscript.localizedDescription, in: scope); return false }
        return true
    }

    private func gateOrExecute(_ action: PendingConsentAction) async {
        if llmConfig.isLocalEndpoint || isCloudConsentRemembered {
            await executeAction(action)
        } else {
            pendingAction = action
            pendingConsentPurpose = action.purpose
            rememberCloudConsent = false
            isCloudConsentSheetPresented = true
        }
    }

    private func executeAction(_ action: PendingConsentAction) async {
        switch action {
        case .summary(let v, let c, let l):
            await runDirectAnalysis(
                operation: .summary,
                video: v,
                initialStage: "正在分析字幕生成总结...",
                work: { pipeline, refs, progress in
                    try await pipeline.generateSummary(video: v, cues: c, language: l, references: refs, onProgress: progress)
                },
                onSuccess: { summary in
                    if self.currentVideoId == v.id {
                        self.summary = summary
                        self.showNotice("AI 视频总结已生成", in: .summary)
                    }
                    self.onAnalysisPersisted?(v.id)
                }
            )
        case .chapters(let v, let c, let l, let instructions):
            await runDirectAnalysis(
                operation: .chapters,
                video: v,
                initialStage: "正在分析字幕划分章节...",
                work: { pipeline, refs, progress in
                    try await pipeline.generateChapters(video: v, cues: c, language: l, references: refs, customInstructions: instructions, onProgress: progress)
                },
                onSuccess: { generated in
                    if self.currentVideoId == v.id {
                        self.chapters = generated.sortedByTimeline()
                        self.onChaptersChanged?(self.chapters)
                        self.updatePlaybackPosition(ms: self.lastPositionMs)
                        self.showNotice("智能章节划分已完成", in: .chapters)
                    }
                    self.onAnalysisPersisted?(v.id)
                }
            )
        case .chapterSummary(let v, let chId, let c, let l, let snap):
            await runDirectAnalysis(
                operation: .chapterSummary,
                video: v,
                initialStage: "正在生成章节总结...",
                work: { pipeline, refs, progress in
                    try await pipeline.generateChapterSummaries(
                        video: v, chapters: snap, cues: c, language: l, chapterId: chId, references: refs, onProgress: progress
                    )
                },
                onSuccess: { updatedChapters in
                    if self.currentVideoId == v.id {
                        self.chapters = updatedChapters.sortedByTimeline()
                        self.onChaptersChanged?(self.chapters)
                        self.updatePlaybackPosition(ms: self.lastPositionMs)
                        self.showNotice("章节总结已生成", in: .chapters)
                    }
                    self.onAnalysisPersisted?(v.id)
                },
                onEndedWithoutSuccess: { [weak self] in
                    guard let self else { return }
                    if self.currentVideoId == v.id, let analysisRepository = self.analysisRepository,
                       let fetched = try? await analysisRepository.fetchChapters(videoId: v.id) {
                        self.chapters = fetched.sortedByTimeline()
                        self.onChaptersChanged?(self.chapters)
                        self.updatePlaybackPosition(ms: self.lastPositionMs)
                    }
                    self.onAnalysisPersisted?(v.id)
                }
            )
        case .qa(let v, let q, let c, let l, let focusMs, let snap):
            qaDraft = ""
            let history = qaExchanges
            await runDirectAnalysis(
                operation: .qa,
                video: v,
                initialStage: "正在根据字幕回答...",
                initialProgress: 0.08,
                work: { pipeline, refs, _ in
                    try await pipeline.answerQuestion(
                        video: v, question: q, cues: c, chapters: snap, language: l, focusMs: focusMs, priorExchanges: history, references: refs
                    )
                },
                onSuccess: { exchange in
                    if self.currentVideoId == v.id {
                        self.qaExchanges.append(exchange)
                    }
                }
            )
        case .calibrateSubtitles(let v, let c, let l):
            let subRepo = subtitleRepository
            await runDirectAnalysis(
                operation: .calibrateSubtitles,
                video: v,
                initialStage: "正在校准字幕...",
                work: { pipeline, refs, progress in
                    try await pipeline.calibrateSubtitles(
                        video: v, cues: c, language: l, references: refs, subtitleRepository: subRepo, onProgress: progress
                    )
                },
                onSuccess: { result in
                    self.onSubtitlesCalibrated?(v.id)
                    if self.currentVideoId == v.id {
                        let msg = result.correctedCount > 0 ? "字幕校准完成，共修正 \(result.correctedCount) 处" : "字幕校准完成，未发现需要修正的内容"
                        self.showNotice(msg, in: .calibration)
                    }
                }
            )
        }
    }

    private func runDirectAnalysis<Result: Sendable>(
        operation: AnalysisOperation,
        video: VideoItem,
        initialStage: String,
        initialProgress: Double = 0.02,
        work: @escaping @Sendable (VideoAnalysisPipeline, [ReferenceMaterial], @escaping @Sendable (Double, String) -> Void) async throws -> Result,
        onSuccess: @escaping @MainActor (Result) -> Void,
        onEndedWithoutSuccess: (@MainActor () async -> Void)? = nil
    ) async {
        let scope = operation.feedbackScope
        dismissError(in: scope)
        dismissNotice(in: scope)
        guard let analysisRepository else {
            showError("数据库尚未初始化，无法运行 AI 分析。", in: scope)
            return
        }
        let key = AnalysisRunKey(videoId: video.id, operation: operation)
        guard activeTasks[key] == nil else { return }

        let (config, store, http) = (llmConfig, secretStore, transport)
        let refsSnapshot: [ReferenceMaterial]
        if currentVideoId == video.id {
            refsSnapshot = references
        } else {
            refsSnapshot = (try? await referenceRepository?.fetch(videoId: video.id)) ?? []
        }

        let runId = UUID()
        activeRunIds[key] = runId
        runStates[key] = AnalysisRunState(isRunning: true, stageLabel: initialStage, progress: initialProgress)
        AppLog.ai.info("Starting direct analysis op=\(String(describing: operation)) video=\(video.id.uuidString) refs=\(refsSnapshot.count) model=\(config.modelName)")

        let reportProgress: @Sendable (Double, String) -> Void = { [weak self] progress, stage in
            let target = self
            Task { @MainActor in
                target?.updateProgress(for: key, runId: runId, progress: progress, stageLabel: stage)
            }
        }

        let task = Task { [weak self] in
            do {
                let provider = try await LLMProviderFactory.makeProvider(configuration: config, secretStore: store, transport: http)
                let pipeline = VideoAnalysisPipeline(
                    provider: provider,
                    analysisRepository: analysisRepository,
                    modelName: config.modelName,
                    chapterMaxCharactersPerChunk: VideoAnalysisPipeline.chapterChunkCharacters(isLocalEndpoint: config.isLocalEndpoint, contextWindowTokens: config.contextWindowTokens),
                    referenceMaxCharacters: ReferenceContextBuilder.defaultMaxCharacters(isLocalEndpoint: config.isLocalEndpoint),
                    maxConcurrentRequests: VideoAnalysisPipeline.defaultMaxConcurrentRequests(isLocalEndpoint: config.isLocalEndpoint),
                    defaultMaxTokens: config.maxTokens
                )
                let result = try await work(pipeline, refsSnapshot, reportProgress)
                try Task.checkCancellation()
                guard let self, self.activeRunIds[key] == runId else { return }
                self.clearRunState(for: key)
                AppLog.ai.info("Completed direct analysis op=\(String(describing: operation)) video=\(video.id.uuidString)")
                onSuccess(result)
            } catch {
                let isCancelled = error is CancellationError || (error as? URLError)?.code == .cancelled || Task.isCancelled
                if isCancelled {
                    AppLog.ai.info("Cancelled direct analysis op=\(String(describing: operation)) video=\(video.id.uuidString)")
                } else {
                    AppLog.ai.error("Direct analysis failed op=\(String(describing: operation)) video=\(video.id.uuidString): \(AppLog.truncate(error.localizedDescription))")
                }
                guard let self, self.activeRunIds[key] == runId else { return }
                self.clearRunState(for: key)
                if let onEndedWithoutSuccess {
                    await Task { @MainActor in await onEndedWithoutSuccess() }.value
                }
                if self.currentVideoId == video.id {
                    if isCancelled {
                        self.showNotice("已取消生成", in: scope)
                    } else {
                        self.showError(error.localizedDescription, in: scope)
                    }
                }
            }
        }
        activeTasks[key] = task
        await task.value
    }

    func cancel(_ operation: AnalysisOperation) {
        guard let currentVideoId else { return }
        cancel(operation, for: currentVideoId)
    }

    func cancel(_ operation: AnalysisOperation, for videoId: UUID) {
        let key = AnalysisRunKey(videoId: videoId, operation: operation)
        activeTasks[key]?.cancel()
    }

    func cancelAll(for videoId: UUID) {
        for operation in [AnalysisOperation.summary, .chapters, .chapterSummary, .qa, .calibrateSubtitles] {
            cancel(operation, for: videoId)
        }
    }

    private func state(for operation: AnalysisOperation) -> AnalysisRunState {
        guard let currentVideoId else { return AnalysisRunState() }
        return runStates[AnalysisRunKey(videoId: currentVideoId, operation: operation)] ?? AnalysisRunState()
    }

    private func updateProgress(for key: AnalysisRunKey, runId: UUID, progress: Double, stageLabel: String) {
        guard activeRunIds[key] == runId else { return }
        let clamped = progress.isFinite ? min(1.0, max(0.0, progress)) : 0.0
        let current = runStates[key] ?? AnalysisRunState(isRunning: true)
        runStates[key] = AnalysisRunState(
            isRunning: true,
            stageLabel: stageLabel,
            progress: max(current.progress, clamped)
        )
    }

    private func clearRunState(for key: AnalysisRunKey) {
        activeTasks.removeValue(forKey: key)
        activeRunIds.removeValue(forKey: key)
        runStates.removeValue(forKey: key)
    }

    func beginEditChapter(_ chapter: Chapter) {
        editingChapterId = chapter.id
        editChapterTitle = chapter.title
        editChapterSummary = chapter.summary ?? ""
        editChapterStartTimeText = TimestampFormatter.formatDisplay(chapter.startMs)
    }

    func cancelEditChapter() {
        editingChapterId = nil; editChapterTitle = ""; editChapterSummary = ""; editChapterStartTimeText = ""
        dismissError(in: .chapters)
    }

    func commitChapterEditor(video: VideoItem, durationMs: Int64) async {
        guard let analysisRepository else { return }
        let title = editChapterTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { showError("章节标题不能为空。", in: .chapters); return }

        let effectiveDuration = max(video.durationMs, durationMs)
        let startMs: Int64
        do {
            let parsed = try TimestampFormatter.parseSubtitle(editChapterStartTimeText)
            startMs = effectiveDuration > 0 ? min(max(0, parsed), effectiveDuration) : max(0, parsed)
        } catch {
            showError("时间格式无效，请使用 MM:SS 或 HH:MM:SS。", in: .chapters)
            return
        }

        let summaryText = editChapterSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let id = editingChapterId, let existing = chapters.first(where: { $0.id == id }) else { cancelEditChapter(); return }
        let chapter = Chapter(
            id: existing.id, videoId: existing.videoId, source: existing.source, seq: existing.seq, title: title,
            summary: summaryText.isEmpty ? nil : summaryText, startMs: startMs, endMs: max(startMs, existing.endMs), isEdited: true
        )
        do {
            try await analysisRepository.upsertChapter(chapter)
            cancelEditChapter()
            await reloadChapters(videoId: video.id, effectiveDurationMs: effectiveDuration)
        } catch {
            AppLog.ai.error("Failed to save chapter edit id=\(chapter.id.uuidString): \(AppLog.truncate(error.localizedDescription))")
            showError("保存章节失败：\(error.localizedDescription)", in: .chapters)
        }
    }

    func deleteChapter(_ chapter: Chapter, video: VideoItem, durationMs: Int64) async {
        guard let analysisRepository else { return }
        do {
            try await analysisRepository.deleteChapter(id: chapter.id)
            if editingChapterId == chapter.id { cancelEditChapter() }
            await reloadChapters(videoId: video.id, effectiveDurationMs: max(video.durationMs, durationMs))
        } catch {
            AppLog.ai.error("Failed to delete chapter id=\(chapter.id.uuidString): \(AppLog.truncate(error.localizedDescription))")
            showError("删除章节失败：\(error.localizedDescription)", in: .chapters)
        }
    }

    private func reloadChapters(videoId: UUID, effectiveDurationMs: Int64) async {
        guard let analysisRepository else { return }
        do {
            var fetched = try await analysisRepository.fetchChapters(videoId: videoId).sortedByTimeline()
            for idx in fetched.indices {
                let endMs = (idx + 1 < fetched.count) ? max(fetched[idx].startMs, fetched[idx + 1].startMs) : max(fetched[idx].startMs, effectiveDurationMs)
                if fetched[idx].endMs != endMs || fetched[idx].seq != idx + 1 {
                    fetched[idx].endMs = endMs
                    fetched[idx].seq = idx + 1
                    try? await analysisRepository.upsertChapter(fetched[idx])
                }
            }
            chapters = fetched
            onChaptersChanged?(fetched)
            updatePlaybackPosition(ms: lastPositionMs)
        } catch {
            AppLog.ai.error("Failed to reload chapters for video \(videoId.uuidString): \(AppLog.truncate(error.localizedDescription))")
            showError("刷新章节失败：\(error.localizedDescription)", in: .chapters)
        }
    }

    func copySummaryMarkdown(video: VideoItem?) {
        guard let video, let summary else { return }
        let markdown = MarkdownSummaryExporter.export(videoTitle: video.title, summary: summary, chapters: chapters)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markdown, forType: .string)
        showNotice("已复制 Markdown 总结到剪贴板", in: .summary)
    }

    func exportMarkdown(video: VideoItem?) {
        guard let video, let summary else { return }
        let markdown = MarkdownSummaryExporter.export(videoTitle: video.title, summary: summary, chapters: chapters)
        let panel = NSSavePanel()
        panel.title = "导出 Markdown 总结"
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = "\(video.title).md"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try markdown.write(to: url, atomically: true, encoding: .utf8)
            AppLog.ai.info("Exported Markdown summary file=\(url.lastPathComponent)")
            showNotice("已导出：\(url.lastPathComponent)", in: .summary)
        } catch {
            AppLog.ai.error("Failed to export Markdown summary: \(AppLog.truncate(error.localizedDescription))")
            showError("导出 Markdown 失败：\(error.localizedDescription)", in: .summary)
        }
    }

}
