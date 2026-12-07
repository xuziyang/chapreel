import AppKit
import ChapReelAI
import ChapReelCore
import ChapReelJobs
import Foundation
import Observation
import UniformTypeIdentifiers

enum AppSettingsTab: String, CaseIterable, Identifiable {
    case asr
    case llm

    var id: String { rawValue }

    var label: String {
        switch self {
        case .asr:
            return "本地 ASR"
        case .llm:
            return "AI 模型"
        }
    }
}

enum CloudConsentPurpose: Sendable {
    case summary
    case chapters

    var label: String {
        switch self {
        case .summary:
            return "AI 视频总结"
        case .chapters:
            return "智能章节划分"
        }
    }
}

/// Manages AI video summary, smart chapters, inline manual chapter editing,
/// pluggable LLM configuration (with Keychain secret storage), and cloud privacy consent.
@MainActor
@Observable
final class AnalysisViewModel {
    private static let configDefaultsKey = "chapreel.llm.configuration"
    private static let cloudConsentDefaultsKey = "chapreel.llm.cloudConsentGranted"

    var summary: VideoSummary?
    var chapters: [Chapter] = []
    var activeChapterId: UUID?
    var scrubHoverChapter: Chapter?

    var isSummarizing: Bool = false
    var summaryJobId: UUID?
    var summaryStageLabel: String?
    var summaryProgress: Double = 0

    var isGeneratingChapters: Bool = false
    var chaptersJobId: UUID?
    var chaptersStageLabel: String?
    var chaptersProgress: Double = 0

    var lastError: String?
    var lastNotice: String?

    // MARK: - LLM Settings State
    var llmConfig: LLMConfiguration
    var baseURLText: String
    var apiKeyInput: String = ""
    var hasStoredAPIKey: Bool = false
    var connectionTestMessage: String?
    var isTestingConnection: Bool = false
    var isCloudConsentRemembered: Bool

    // MARK: - Privacy Consent Modal State
    var isCloudConsentSheetPresented: Bool = false
    var pendingConsentPurpose: CloudConsentPurpose?
    var rememberCloudConsent: Bool = false
    private var pendingVideo: VideoItem?
    private var pendingCues: [SubtitleCue] = []
    private var pendingLanguage: String = "auto"

    // MARK: - Inline Chapter Editing State
    var editingChapterId: UUID?
    var editChapterTitle: String = ""
    var editChapterSummary: String = ""
    var editChapterStartTimeText: String = ""

    var isAddingChapter: Bool = false
    var newChapterTitle: String = ""
    var newChapterSummary: String = ""
    var newChapterStartTimeText: String = ""

    var onChaptersChanged: (([Chapter]) -> Void)?

    private let analysisRepository: (any AnalysisRepository)?
    private let jobQueue: JobQueue?
    private let secretStore: any SecretStore
    private let transport: any HTTPTransport
    private let userDefaults: UserDefaults

    private var currentVideoId: UUID?
    private var lastPositionMs: Int64 = 0
    private var eventStreamTask: Task<Void, Never>?

    init(
        analysisRepository: (any AnalysisRepository)?,
        jobQueue: JobQueue?,
        secretStore: any SecretStore = KeychainSecretStore(),
        transport: any HTTPTransport = URLSessionHTTPTransport(),
        userDefaults: UserDefaults = .standard
    ) {
        self.analysisRepository = analysisRepository
        self.jobQueue = jobQueue
        self.secretStore = secretStore
        self.transport = transport
        self.userDefaults = userDefaults

        let loadedConfig: LLMConfiguration
        if let data = userDefaults.data(forKey: Self.configDefaultsKey),
           let decoded = try? JSONDecoder().decode(LLMConfiguration.self, from: data)
        {
            loadedConfig = decoded
        } else {
            loadedConfig = .ollamaDefault
        }
        self.llmConfig = loadedConfig
        self.baseURLText = loadedConfig.baseURL.absoluteString
        self.isCloudConsentRemembered = userDefaults.bool(forKey: Self.cloudConsentDefaultsKey)

        startObservingJobEvents()
        Task { await refreshAPIKeyState() }
    }

    // MARK: - Data Loading & Timeline Sync

    func loadAnalysis(for video: VideoItem?) async {
        currentVideoId = video?.id
        lastError = nil
        lastNotice = nil
        cancelEditChapter()
        cancelAddChapter()
        scrubHoverChapter = nil

        guard let video, let analysisRepository else {
            summary = nil
            chapters = []
            activeChapterId = nil
            onChaptersChanged?([])
            return
        }

        do {
            async let loadedSummary = analysisRepository.fetchLatestSummary(videoId: video.id)
            async let loadedChapters = analysisRepository.fetchChapters(videoId: video.id)
            summary = try await loadedSummary
            let fetchedChapters = try await loadedChapters
            chapters = fetchedChapters
            onChaptersChanged?(fetchedChapters)
            updatePlaybackPosition(ms: lastPositionMs)
        } catch {
            lastError = "加载 AI 分析结果失败：\(error.localizedDescription)"
        }
    }

    func updatePlaybackPosition(ms positionMs: Int64) {
        lastPositionMs = positionMs
        let matched = chapter(atMs: positionMs)
        if matched?.id != activeChapterId {
            activeChapterId = matched?.id
        }
    }

    func chapter(atMs positionMs: Int64) -> Chapter? {
        guard !chapters.isEmpty else { return nil }
        // Prefer matching range [startMs, endMs), falling back to the latest chapter that already started.
        if let exact = chapters.last(where: { positionMs >= $0.startMs && positionMs < max($0.startMs + 1, $0.endMs) }) {
            return exact
        }
        return chapters.last(where: { positionMs >= $0.startMs })
    }

    var activeChapter: Chapter? {
        guard let activeChapterId else { return nil }
        return chapters.first { $0.id == activeChapterId }
    }

    func updateHoverPosition(fraction: Double?, durationMs: Int64) {
        guard let fraction, durationMs > 0, !chapters.isEmpty else {
            if scrubHoverChapter != nil {
                scrubHoverChapter = nil
            }
            return
        }
        let targetMs = Int64(Double(durationMs) * min(1.0, max(0.0, fraction)))
        let found = chapter(atMs: targetMs) ?? chapters.first
        if found?.id != scrubHoverChapter?.id {
            scrubHoverChapter = found
        }
    }

    func previousChapter(fromMs positionMs: Int64) -> Chapter? {
        guard !chapters.isEmpty else { return nil }
        let sorted = chapters.sorted { $0.startMs < $1.startMs }
        guard let currentIndex = sorted.lastIndex(where: { positionMs >= $0.startMs }) else {
            return sorted.first
        }
        let current = sorted[currentIndex]
        if positionMs - current.startMs > 3_000 || currentIndex == 0 {
            return current
        }
        return sorted[currentIndex - 1]
    }

    func nextChapter(fromMs positionMs: Int64) -> Chapter? {
        let sorted = chapters.sorted { $0.startMs < $1.startMs }
        return sorted.first(where: { $0.startMs > positionMs + 500 })
    }

    // MARK: - LLM Configuration & Secrets

    func selectProviderKind(_ kind: LLMProviderKind) {
        llmConfig.kind = kind
        llmConfig.baseURL = kind.defaultBaseURL
        llmConfig.modelName = kind.defaultModelName
        baseURLText = llmConfig.baseURL.absoluteString
        connectionTestMessage = nil
        Task { await refreshAPIKeyState() }
    }

    func applyPreset(_ preset: LLMConfiguration) {
        llmConfig = preset
        baseURLText = preset.baseURL.absoluteString
        connectionTestMessage = nil
        Task { await refreshAPIKeyState() }
    }

    func refreshAPIKeyState() async {
        let account = KeychainSecretStore.accountName(for: llmConfig.kind)
        do {
            let stored = try await secretStore.readSecret(forAccount: account)
            hasStoredAPIKey = !(stored?.isEmpty ?? true)
            apiKeyInput = stored ?? ""
        } catch {
            hasStoredAPIKey = false
        }
    }

    @discardableResult
    func saveLLMConfiguration() async -> Bool {
        let trimmedURL = baseURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URL(string: trimmedURL),
              let scheme = parsed.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              parsed.host != nil
        else {
            connectionTestMessage = "无效的 Base URL，请输入完整的 http:// 或 https:// 地址。"
            return false
        }

        let trimmedModel = llmConfig.modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else {
            connectionTestMessage = "请输入模型名称（Model Name）。"
            return false
        }

        llmConfig.baseURL = parsed
        llmConfig.modelName = trimmedModel

        if let encoded = try? JSONEncoder().encode(llmConfig) {
            userDefaults.set(encoded, forKey: Self.configDefaultsKey)
        }

        let account = KeychainSecretStore.accountName(for: llmConfig.kind)
        do {
            let trimmedKey = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedKey.isEmpty {
                try await secretStore.deleteSecret(forAccount: account)
                hasStoredAPIKey = false
            } else {
                try await secretStore.saveSecret(trimmedKey, forAccount: account)
                hasStoredAPIKey = true
            }
            connectionTestMessage = "配置已保存（API Key 已安全存储在 macOS Keychain）。"
            return true
        } catch {
            connectionTestMessage = "保存 Keychain 凭据失败：\(error.localizedDescription)"
            return false
        }
    }

    func testConnection() async {
        guard await saveLLMConfiguration() else { return }
        isTestingConnection = true
        connectionTestMessage = "正在测试模型连接..."
        defer { isTestingConnection = false }

        do {
            let provider = try await LLMProviderFactory.makeProvider(
                configuration: llmConfig,
                secretStore: secretStore,
                transport: transport
            )
            let reply = try await provider.complete(
                LLMRequest(
                    systemPrompt: "Reply with OK.",
                    userPrompt: "ping",
                    model: llmConfig.modelName,
                    temperature: 0,
                    maxTokens: 16,
                    responseJSONObject: false
                )
            )
            connectionTestMessage = "连接成功：\(reply.prefix(80))"
        } catch {
            connectionTestMessage = "连接失败：\(error.localizedDescription)"
        }
    }

    func setCloudConsentRemembered(_ granted: Bool) {
        isCloudConsentRemembered = granted
        userDefaults.set(granted, forKey: Self.cloudConsentDefaultsKey)
    }

    // MARK: - AI Job Triggering & Privacy Gate

    func requestSummaryGeneration(for video: VideoItem, cues: [SubtitleCue], language: String) async {
        lastError = nil
        lastNotice = nil
        guard !cues.isEmpty else {
            lastError = LLMError.emptyTranscript.localizedDescription
            return
        }
        guard llmConfig.isLocalEndpoint || isCloudConsentRemembered else {
            pendingConsentPurpose = .summary
            pendingVideo = video
            pendingCues = cues
            pendingLanguage = language
            rememberCloudConsent = false
            isCloudConsentSheetPresented = true
            return
        }
        await generateSummary(for: video, cues: cues, language: language)
    }

    func requestChapterGeneration(for video: VideoItem, cues: [SubtitleCue], language: String) async {
        lastError = nil
        lastNotice = nil
        guard !cues.isEmpty else {
            lastError = LLMError.emptyTranscript.localizedDescription
            return
        }
        guard llmConfig.isLocalEndpoint || isCloudConsentRemembered else {
            pendingConsentPurpose = .chapters
            pendingVideo = video
            pendingCues = cues
            pendingLanguage = language
            rememberCloudConsent = false
            isCloudConsentSheetPresented = true
            return
        }
        await generateChapters(for: video, cues: cues, language: language)
    }

    func confirmCloudConsent() async {
        if rememberCloudConsent {
            setCloudConsentRemembered(true)
        }
        isCloudConsentSheetPresented = false

        guard let purpose = pendingConsentPurpose, let video = pendingVideo else {
            clearPendingConsent()
            return
        }
        let cues = pendingCues
        let language = pendingLanguage
        clearPendingConsent()

        switch purpose {
        case .summary:
            await generateSummary(for: video, cues: cues, language: language)
        case .chapters:
            await generateChapters(for: video, cues: cues, language: language)
        }
    }

    func cancelCloudConsent() {
        isCloudConsentSheetPresented = false
        clearPendingConsent()
    }

    private func clearPendingConsent() {
        pendingConsentPurpose = nil
        pendingVideo = nil
        pendingCues = []
    }

    func generateSummary(for video: VideoItem, cues: [SubtitleCue], language: String) async {
        lastError = nil
        lastNotice = nil
        guard let analysisRepository, let jobQueue else {
            lastError = "数据库尚未初始化，无法运行 AI 总结。"
            return
        }

        let config = llmConfig
        let secretStore = self.secretStore
        let transport = self.transport

        do {
            isSummarizing = true
            summaryStageLabel = "正在加入总结队列..."
            summaryProgress = 0.02

            let job = try await jobQueue.enqueue(videoId: video.id, jobType: .summarize) { reportProgress in
                let provider = try await LLMProviderFactory.makeProvider(
                    configuration: config,
                    secretStore: secretStore,
                    transport: transport
                )
                let pipeline = VideoAnalysisPipeline(
                    provider: provider,
                    analysisRepository: analysisRepository,
                    modelName: config.modelName
                )
                _ = try await pipeline.generateSummary(
                    video: video,
                    cues: cues,
                    language: language
                ) { progress, stage in
                    Task { await reportProgress(stage, progress) }
                }
            }
            summaryJobId = job.id
            await awaitSummaryCompletion(of: job.id, for: video.id, analysisRepository: analysisRepository)
        } catch {
            isSummarizing = false
            summaryStageLabel = nil
            lastError = "无法启动 AI 总结：\(error.localizedDescription)"
        }
    }

    func generateChapters(for video: VideoItem, cues: [SubtitleCue], language: String) async {
        lastError = nil
        lastNotice = nil
        guard let analysisRepository, let jobQueue else {
            lastError = "数据库尚未初始化，无法运行智能章节划分。"
            return
        }

        let config = llmConfig
        let secretStore = self.secretStore
        let transport = self.transport

        do {
            isGeneratingChapters = true
            chaptersStageLabel = "正在加入章节划分队列..."
            chaptersProgress = 0.02

            let job = try await jobQueue.enqueue(videoId: video.id, jobType: .chapters) { reportProgress in
                let provider = try await LLMProviderFactory.makeProvider(
                    configuration: config,
                    secretStore: secretStore,
                    transport: transport
                )
                let pipeline = VideoAnalysisPipeline(
                    provider: provider,
                    analysisRepository: analysisRepository,
                    modelName: config.modelName
                )
                _ = try await pipeline.generateChapters(
                    video: video,
                    cues: cues,
                    language: language
                ) { progress, stage in
                    Task { await reportProgress(stage, progress) }
                }
            }
            chaptersJobId = job.id
            await awaitChaptersCompletion(of: job.id, for: video.id, analysisRepository: analysisRepository)
        } catch {
            isGeneratingChapters = false
            chaptersStageLabel = nil
            lastError = "无法启动智能章节划分：\(error.localizedDescription)"
        }
    }

    func cancelSummaryJob() async {
        guard let jobId = summaryJobId, let jobQueue else { return }
        await jobQueue.cancel(jobId: jobId)
    }

    func cancelChaptersJob() async {
        guard let jobId = chaptersJobId, let jobQueue else { return }
        await jobQueue.cancel(jobId: jobId)
    }

    func retryJob(_ job: AIJob, video: VideoItem, cues: [SubtitleCue], language: String) async {
        guard let analysisRepository, let jobQueue else { return }
        guard !cues.isEmpty else {
            lastError = LLMError.emptyTranscript.localizedDescription
            return
        }

        let config = llmConfig
        let secretStore = self.secretStore
        let transport = self.transport

        do {
            switch job.jobType {
            case .summarize:
                isSummarizing = true
                summaryStageLabel = "正在重试 AI 总结..."
                summaryProgress = 0
                let retried = try await jobQueue.retry(jobId: job.id) { reportProgress in
                    let provider = try await LLMProviderFactory.makeProvider(
                        configuration: config,
                        secretStore: secretStore,
                        transport: transport
                    )
                    let pipeline = VideoAnalysisPipeline(
                        provider: provider,
                        analysisRepository: analysisRepository,
                        modelName: config.modelName
                    )
                    _ = try await pipeline.generateSummary(
                        video: video,
                        cues: cues,
                        language: language
                    ) { progress, stage in
                        Task { await reportProgress(stage, progress) }
                    }
                }
                summaryJobId = retried.id
                await awaitSummaryCompletion(of: retried.id, for: video.id, analysisRepository: analysisRepository)

            case .chapters:
                isGeneratingChapters = true
                chaptersStageLabel = "正在重试智能章节划分..."
                chaptersProgress = 0
                let retried = try await jobQueue.retry(jobId: job.id) { reportProgress in
                    let provider = try await LLMProviderFactory.makeProvider(
                        configuration: config,
                        secretStore: secretStore,
                        transport: transport
                    )
                    let pipeline = VideoAnalysisPipeline(
                        provider: provider,
                        analysisRepository: analysisRepository,
                        modelName: config.modelName
                    )
                    _ = try await pipeline.generateChapters(
                        video: video,
                        cues: cues,
                        language: language
                    ) { progress, stage in
                        Task { await reportProgress(stage, progress) }
                    }
                }
                chaptersJobId = retried.id
                await awaitChaptersCompletion(of: retried.id, for: video.id, analysisRepository: analysisRepository)

            default:
                break
            }
        } catch {
            lastError = "重试 AI 任务失败：\(error.localizedDescription)"
        }
    }

    // MARK: - Manual Chapter Editing

    func beginAddChapter(atMs positionMs: Int64) {
        cancelEditChapter()
        isAddingChapter = true
        newChapterTitle = ""
        newChapterSummary = ""
        newChapterStartTimeText = TimestampFormatter.formatDisplay(max(0, positionMs))
    }

    func cancelAddChapter() {
        isAddingChapter = false
        newChapterTitle = ""
        newChapterSummary = ""
        newChapterStartTimeText = ""
    }

    func commitAddChapter(video: VideoItem, durationMs: Int64) async {
        guard let analysisRepository else { return }
        let title = newChapterTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            lastError = "章节标题不能为空。"
            return
        }

        let startMs: Int64
        do {
            let parsed = try TimestampFormatter.parseSubtitle(newChapterStartTimeText)
            let maxDur = max(video.durationMs, durationMs)
            startMs = maxDur > 0 ? min(max(0, parsed), maxDur) : max(0, parsed)
        } catch {
            lastError = "时间格式无效，请使用 MM:SS 或 HH:MM:SS。"
            return
        }

        let summaryText = newChapterSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveDuration = max(video.durationMs, durationMs)
        let chapter = Chapter(
            videoId: video.id,
            source: .manual,
            seq: chapters.count + 1,
            title: title,
            summary: summaryText.isEmpty ? nil : summaryText,
            startMs: startMs,
            endMs: max(startMs, effectiveDuration),
            isEdited: true
        )

        do {
            try await analysisRepository.upsertChapter(chapter)
            cancelAddChapter()
            await reloadChapters(videoId: video.id, effectiveDurationMs: effectiveDuration)
            lastNotice = "已添加自定义章节"
        } catch {
            lastError = "保存章节失败：\(error.localizedDescription)"
        }
    }

    func beginEditChapter(_ chapter: Chapter) {
        cancelAddChapter()
        editingChapterId = chapter.id
        editChapterTitle = chapter.title
        editChapterSummary = chapter.summary ?? ""
        editChapterStartTimeText = TimestampFormatter.formatDisplay(chapter.startMs)
    }

    func cancelEditChapter() {
        editingChapterId = nil
        editChapterTitle = ""
        editChapterSummary = ""
        editChapterStartTimeText = ""
    }

    func commitEditChapter(video: VideoItem, durationMs: Int64) async {
        guard let analysisRepository,
              let editingId = editingChapterId,
              let existing = chapters.first(where: { $0.id == editingId })
        else {
            cancelEditChapter()
            return
        }

        let title = editChapterTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            lastError = "章节标题不能为空。"
            return
        }

        let startMs: Int64
        do {
            let parsed = try TimestampFormatter.parseSubtitle(editChapterStartTimeText)
            let maxDur = max(video.durationMs, durationMs)
            startMs = maxDur > 0 ? min(max(0, parsed), maxDur) : max(0, parsed)
        } catch {
            lastError = "时间格式无效，请使用 MM:SS 或 HH:MM:SS。"
            return
        }

        let cleanedSummary = editChapterSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        let updated = Chapter(
            id: existing.id,
            videoId: existing.videoId,
            source: existing.source,
            seq: existing.seq,
            title: title,
            summary: cleanedSummary.isEmpty ? nil : cleanedSummary,
            startMs: startMs,
            endMs: max(startMs, existing.endMs),
            isEdited: true
        )

        do {
            try await analysisRepository.upsertChapter(updated)
            cancelEditChapter()
            await reloadChapters(videoId: video.id, effectiveDurationMs: max(video.durationMs, durationMs))
        } catch {
            lastError = "更新章节失败：\(error.localizedDescription)"
        }
    }

    func deleteChapter(_ chapter: Chapter, video: VideoItem, durationMs: Int64) async {
        guard let analysisRepository else { return }
        do {
            try await analysisRepository.deleteChapter(id: chapter.id)
            if editingChapterId == chapter.id {
                cancelEditChapter()
            }
            await reloadChapters(videoId: video.id, effectiveDurationMs: max(video.durationMs, durationMs))
        } catch {
            lastError = "删除章节失败：\(error.localizedDescription)"
        }
    }

    private func reloadChapters(videoId: UUID, effectiveDurationMs: Int64) async {
        guard let analysisRepository else { return }
        do {
            var fetched = try await analysisRepository.fetchChapters(videoId: videoId)
                .sorted { $0.startMs < $1.startMs }
            for idx in fetched.indices {
                let endMs: Int64 = (idx + 1 < fetched.count)
                    ? max(fetched[idx].startMs, fetched[idx + 1].startMs)
                    : max(fetched[idx].startMs, effectiveDurationMs)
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
            lastError = "刷新章节失败：\(error.localizedDescription)"
        }
    }

    // MARK: - Markdown Export & Clipboard

    func copySummaryMarkdown(video: VideoItem?) {
        guard let video, let summary else { return }
        let markdown = MarkdownSummaryExporter.export(
            videoTitle: video.title,
            summary: summary,
            chapters: chapters
        )
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markdown, forType: .string)
        lastNotice = "已复制 Markdown 总结到剪贴板"
    }

    func exportMarkdown(video: VideoItem?) {
        guard let video, let summary else { return }
        let markdown = MarkdownSummaryExporter.export(
            videoTitle: video.title,
            summary: summary,
            chapters: chapters
        )

        let panel = NSSavePanel()
        panel.title = "导出 Markdown 总结"
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = "\(video.title).md"

        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try markdown.write(to: url, atomically: true, encoding: .utf8)
            lastNotice = "已导出：\(url.lastPathComponent)"
        } catch {
            lastError = "导出 Markdown 失败：\(error.localizedDescription)"
        }
    }

    // MARK: - Job Events

    private func awaitSummaryCompletion(
        of jobId: UUID,
        for videoId: UUID,
        analysisRepository: any AnalysisRepository
    ) async {
        guard let jobQueue else { return }
        let finalStatus = await jobQueue.waitUntilFinished(jobId: jobId)

        guard currentVideoId == videoId else { return }
        isSummarizing = false
        summaryJobId = nil
        summaryStageLabel = nil

        switch finalStatus {
        case .completed:
            summary = try? await analysisRepository.fetchLatestSummary(videoId: videoId)
            lastNotice = "AI 视频总结已生成"
        case .cancelled:
            lastNotice = "AI 总结任务已取消"
        case .failed:
            if let job = (try? await jobQueue.listJobs(videoId: videoId))?.first(where: { $0.id == jobId }) {
                lastError = job.errorMessage ?? "AI 视频总结失败"
            } else {
                lastError = "AI 视频总结失败"
            }
        case .queued, .running:
            break
        }
    }

    private func awaitChaptersCompletion(
        of jobId: UUID,
        for videoId: UUID,
        analysisRepository: any AnalysisRepository
    ) async {
        guard let jobQueue else { return }
        let finalStatus = await jobQueue.waitUntilFinished(jobId: jobId)

        guard currentVideoId == videoId else { return }
        isGeneratingChapters = false
        chaptersJobId = nil
        chaptersStageLabel = nil

        switch finalStatus {
        case .completed:
            let fetched = (try? await analysisRepository.fetchChapters(videoId: videoId)) ?? []
            chapters = fetched
            onChaptersChanged?(fetched)
            updatePlaybackPosition(ms: lastPositionMs)
            lastNotice = "智能章节划分已完成"
        case .cancelled:
            lastNotice = "章节划分任务已取消"
        case .failed:
            if let job = (try? await jobQueue.listJobs(videoId: videoId))?.first(where: { $0.id == jobId }) {
                lastError = job.errorMessage ?? "智能章节划分失败"
            } else {
                lastError = "智能章节划分失败"
            }
        case .queued, .running:
            break
        }
    }

    private func startObservingJobEvents() {
        guard let jobQueue else { return }
        eventStreamTask = Task { [weak self] in
            let stream = await jobQueue.makeEventStream()
            for await event in stream {
                guard let self else { return }
                if self.summaryJobId == event.jobId {
                    self.summaryStageLabel = event.stageLabel
                    self.summaryProgress = event.progress
                    if event.status == .completed || event.status == .failed || event.status == .cancelled {
                        self.isSummarizing = false
                    }
                } else if self.chaptersJobId == event.jobId {
                    self.chaptersStageLabel = event.stageLabel
                    self.chaptersProgress = event.progress
                    if event.status == .completed || event.status == .failed || event.status == .cancelled {
                        self.isGeneratingChapters = false
                    }
                }
            }
        }
    }
}
