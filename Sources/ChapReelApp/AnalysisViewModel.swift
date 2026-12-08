import AppKit
import ChapReelAI
import ChapReelCore
import ChapReelJobs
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
    case summary, chapters, chapterSummary, qa
    var label: String {
        switch self {
        case .summary: return "AI 视频总结"
        case .chapters: return "智能章节划分"
        case .chapterSummary: return "按章节生成总结"
        case .qa: return "AI 视频问答"
        }
    }
}

struct AnalysisJobRunState {
    var isRunning = false
    var jobId: UUID?
    var stageLabel: String?
    var progress: Double = 0
}

private enum PendingConsentAction {
    case summary(VideoItem, [SubtitleCue], String)
    case chapters(VideoItem, [SubtitleCue], String)
    case chapterSummary(VideoItem, UUID?, [SubtitleCue], String, [Chapter])
    case qa(VideoItem, String, [SubtitleCue], String, Int64?, [Chapter])
    case retry(AIJob, VideoItem, [SubtitleCue], [Chapter], String)

    var purpose: CloudConsentPurpose {
        switch self {
        case .summary: return .summary
        case .chapters: return .chapters
        case .chapterSummary: return .chapterSummary
        case .qa: return .qa
        case .retry(let job, _, _, _, _):
            switch job.jobType {
            case .chapters: return .chapters
            case .chapterSummary: return .chapterSummary
            case .qa: return .qa
            default: return .summary
            }
        }
    }
}

/// Manages AI summary, chapters, inline chapter editing, Q&A, local file API key storage, and cloud consent.
@MainActor
@Observable
final class AnalysisViewModel {
    private static let configDefaultsKey = "chapreel.llm.configuration"
    private static let consentedHostsDefaultsKey = "chapreel.llm.cloudConsentedHosts"

    var summary: VideoSummary?
    var chapters: [Chapter] = []
    var activeChapterId: UUID?
    var scrubHoverChapter: Chapter?
    var scrubHoverFraction: Double?

    var summaryJob = AnalysisJobRunState()
    var chaptersJob = AnalysisJobRunState()
    var chapterSummaryJob = AnalysisJobRunState()
    var qaJob = AnalysisJobRunState()
    var summarizingChapterId: UUID?

    var qaExchanges: [VideoQAExchange] = []
    var qaDraft: String = ""
    var lastError: String?
    var lastNotice: String?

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
        secretStore: any SecretStore = FileSecretStore(),
        transport: any HTTPTransport = URLSessionHTTPTransport(),
        userDefaults: UserDefaults = .standard
    ) {
        self.analysisRepository = analysisRepository
        self.jobQueue = jobQueue
        self.secretStore = secretStore
        self.transport = transport
        self.userDefaults = userDefaults

        let loadedConfig = userDefaults.data(forKey: Self.configDefaultsKey)
            .flatMap { try? JSONDecoder().decode(LLMConfiguration.self, from: $0) } ?? .ollamaDefault
        self.llmConfig = loadedConfig
        self.baseURLText = loadedConfig.baseURL.absoluteString
        self.consentedCloudHosts = Set(userDefaults.stringArray(forKey: Self.consentedHostsDefaultsKey) ?? [])
        startObservingJobEvents()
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
            qaExchanges = []
            qaDraft = ""
            if let qaJobId = qaJob.jobId { await jobQueue?.cancel(jobId: qaJobId) }
            summaryJob = AnalysisJobRunState()
            chaptersJob = AnalysisJobRunState()
            chapterSummaryJob = AnalysisJobRunState()
            qaJob = AnalysisJobRunState()
            summarizingChapterId = nil
            cancelCloudConsent()
        }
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
            chapters = (try await loadedChapters).sortedByTimeline()
            onChaptersChanged?(chapters)
            updatePlaybackPosition(ms: lastPositionMs)

            if let jobs = try? await jobQueue?.listJobs(videoId: video.id) {
                for job in jobs where job.status == .queued || job.status == .running {
                    if let keyPath = jobKeyPath(for: job.jobType) {
                        self[keyPath: keyPath] = AnalysisJobRunState(isRunning: true, jobId: job.id, stageLabel: job.stageLabel, progress: job.progress)
                    }
                }
            }
        } catch {
            lastError = "加载 AI 分析结果失败：\(error.localizedDescription)"
        }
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
        connectionTestMessage = nil
        Task { await refreshAPIKeyState() }
    }

    func refreshAPIKeyState() async {
        let account = FileSecretStore.accountName(for: llmConfig.kind)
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
              parsed.host != nil else {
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
            connectionTestMessage = "配置已保存（API Key 已保存在本地受限权限文件中）。"
            return true
        } catch {
            connectionTestMessage = "保存本地凭据失败：\(error.localizedDescription)"
            return false
        }
    }

    func testConnection() async {
        guard await saveLLMConfiguration() else { return }
        isTestingConnection = true
        connectionTestMessage = "正在测试模型连接..."
        defer { isTestingConnection = false }
        do {
            let provider = try await LLMProviderFactory.makeProvider(configuration: llmConfig, secretStore: secretStore, transport: transport)
            let reply = try await provider.complete(LLMRequest(
                systemPrompt: "Reply with OK.", userPrompt: "ping", model: llmConfig.modelName,
                temperature: 0, maxTokens: 16, responseJSONObject: false
            ))
            connectionTestMessage = "连接成功：\(reply.prefix(80))"
        } catch {
            connectionTestMessage = "连接失败：\(error.localizedDescription)"
        }
    }

    func requestSummaryGeneration(for video: VideoItem, cues: [SubtitleCue], language: String) async {
        guard validateTranscript(cues) else { return }
        await gateOrExecute(.summary(video, cues, language))
    }

    func requestChapterGeneration(for video: VideoItem, cues: [SubtitleCue], language: String) async {
        guard validateTranscript(cues) else { return }
        await gateOrExecute(.chapters(video, cues, language))
    }

    func requestChapterSummary(for video: VideoItem, chapterId: UUID?, cues: [SubtitleCue], language: String) async {
        guard validateTranscript(cues) else { return }
        guard !chapters.isEmpty else { lastError = "请先划分章节，再生成分章总结。"; return }
        if let chapterId, !chapters.contains(where: { $0.id == chapterId }) { lastError = "找不到要总结的章节。"; return }
        guard !chapterSummaryJob.isRunning else { return }
        await gateOrExecute(.chapterSummary(video, chapterId, cues, language, chapters))
    }

    func requestAnswer(for video: VideoItem, question: String, cues: [SubtitleCue], language: String) async {
        guard validateTranscript(cues) else { return }
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { lastError = "请输入要提问的内容。"; return }
        guard !qaJob.isRunning else { return }
        await gateOrExecute(.qa(video, trimmed, cues, language, lastPositionMs, chapters))
    }

    func retryJob(_ job: AIJob, video: VideoItem, cues: [SubtitleCue], chapters chapterOverride: [Chapter]? = nil, language: String) async {
        guard validateTranscript(cues) else { return }
        await gateOrExecute(.retry(job, video, cues, chapterOverride ?? chapters, language))
    }

    func confirmCloudConsent() async {
        if rememberCloudConsent { setCloudConsentRemembered(true) }
        let action = pendingAction
        cancelCloudConsent()
        if let action { await executeAction(action) }
    }

    func cancelCloudConsent() {
        isCloudConsentSheetPresented = false
        pendingConsentPurpose = nil
        pendingAction = nil
    }

    private func validateTranscript(_ cues: [SubtitleCue]) -> Bool {
        lastError = nil
        lastNotice = nil
        guard !cues.isEmpty else { lastError = LLMError.emptyTranscript.localizedDescription; return false }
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
        case .summary(let v, let c, let l): await runPipelineJob(.summarize, video: v, cues: c, language: l)
        case .chapters(let v, let c, let l): await runPipelineJob(.chapters, video: v, cues: c, language: l)
        case .chapterSummary(let v, let chId, let c, let l, let snap):
            await runPipelineJob(.chapterSummary, video: v, cues: c, chapters: snap, chapterId: chId, language: l)
        case .qa(let v, let q, let c, let l, let focusMs, let snap):
            qaDraft = ""
            await executeQA(video: v, question: q, cues: c, chapters: snap, language: l, focusMs: focusMs, existingJob: nil)
        case .retry(let job, let v, let c, let jobCh, let l):
            switch job.jobType {
            case .summarize, .chapters:
                await runPipelineJob(job.jobType, video: v, cues: c, language: l, existingJob: job)
            case .chapterSummary:
                let chId = job.payloadJSON.flatMap { try? JSONDecoder().decode(ChapterSummaryJobPayload.self, from: Data($0.utf8)) }?.chapterId
                await runPipelineJob(.chapterSummary, video: v, cues: c, chapters: jobCh, chapterId: chId, language: l, existingJob: job)
            case .qa:
                guard let json = job.payloadJSON,
                      let payload = try? JSONDecoder().decode(VideoQuestionJobPayload.self, from: Data(json.utf8)),
                      !payload.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    lastError = "无法重试该提问：缺少原始问题。"
                    return
                }
                await executeQA(video: v, question: payload.question, cues: c, chapters: jobCh, language: l, focusMs: payload.focusMs, existingJob: job)
            default: break
            }
        }
    }

    private func runPipelineJob(
        _ type: AIJobType, video: VideoItem, cues: [SubtitleCue], chapters snap: [Chapter] = [],
        chapterId: UUID? = nil, language: String, existingJob: AIJob? = nil
    ) async {
        if type == .chapterSummary { summarizingChapterId = chapterId }
        let payload = (type == .chapterSummary && existingJob == nil) ? Self.encodeJSON(ChapterSummaryJobPayload(chapterId: chapterId)) : nil
        let stage = existingJob == nil ? "正在加入队列..." : "正在重试任务..."
        await runAnalysisJob(type: type, video: video, existingJob: existingJob, payloadJSON: payload, initialStage: stage) { pipeline, progress in
            switch type {
            case .summarize: _ = try await pipeline.generateSummary(video: video, cues: cues, language: language, onProgress: progress)
            case .chapters: _ = try await pipeline.generateChapters(video: video, cues: cues, language: language, onProgress: progress)
            case .chapterSummary:
                _ = try await pipeline.generateChapterSummaries(
                    video: video, chapters: snap, cues: cues, language: language, chapterId: chapterId, onProgress: progress
                )
            default: break
            }
        }
    }

    private func executeQA(
        video: VideoItem, question: String, cues: [SubtitleCue], chapters: [Chapter],
        language: String, focusMs: Int64?, existingJob: AIJob?
    ) async {
        let history = qaExchanges
        let box = QAResultBox()
        let payload = existingJob == nil ? Self.encodeJSON(VideoQuestionJobPayload(question: question, focusMs: focusMs)) : nil
        await runAnalysisJob(
            type: .qa, video: video, existingJob: existingJob, payloadJSON: payload,
            initialStage: existingJob == nil ? "正在根据字幕回答..." : "正在重试回答...", initialProgress: existingJob == nil ? 0.08 : 0, qaBox: box
        ) { pipeline, _ in
            await box.set(try await pipeline.answerQuestion(
                video: video, question: question, cues: cues, chapters: chapters, language: language, focusMs: focusMs, priorExchanges: history
            ))
        }
    }

    private func runAnalysisJob(
        type: AIJobType, video: VideoItem, existingJob: AIJob?, payloadJSON: String? = nil,
        initialStage: String, initialProgress: Double = 0.02, qaBox: QAResultBox? = nil,
        work: @escaping @Sendable (VideoAnalysisPipeline, @escaping @Sendable (Double, String) -> Void) async throws -> Void
    ) async {
        lastError = nil
        lastNotice = nil
        guard let analysisRepository, let jobQueue else { lastError = "数据库尚未初始化，无法运行 AI 分析。"; return }
        guard let keyPath = jobKeyPath(for: type), existingJob != nil || !self[keyPath: keyPath].isRunning else { return }

        let (config, store, http) = (llmConfig, secretStore, transport)
        self[keyPath: keyPath] = AnalysisJobRunState(isRunning: true, jobId: existingJob?.id, stageLabel: initialStage, progress: initialProgress)

        do {
            let jobWork: JobWork = { reportProgress in
                let provider = try await LLMProviderFactory.makeProvider(configuration: config, secretStore: store, transport: http)
                let pipeline = VideoAnalysisPipeline(
                    provider: provider,
                    analysisRepository: analysisRepository,
                    modelName: config.modelName,
                    chapterMaxCharactersPerChunk: VideoAnalysisPipeline.defaultChapterChunkCharacters(isLocalEndpoint: config.isLocalEndpoint),
                    maxConcurrentRequests: VideoAnalysisPipeline.defaultMaxConcurrentRequests(isLocalEndpoint: config.isLocalEndpoint)
                )
                try await work(pipeline) { p, s in Task { await reportProgress(s, p) } }
                if type == .qa { await reportProgress("回答已生成", 1.0) }
            }
            let job = if let existingJob {
                try await jobQueue.retry(jobId: existingJob.id, work: jobWork)
            } else {
                try await jobQueue.enqueue(videoId: video.id, jobType: type, payloadJSON: payloadJSON, work: jobWork)
            }
            self[keyPath: keyPath].jobId = job.id

            let finalStatus = await jobQueue.waitUntilFinished(jobId: job.id)
            let stillCurrent = currentVideoId == video.id
            self[keyPath: keyPath] = AnalysisJobRunState()
            if type == .chapterSummary { summarizingChapterId = nil }
            guard stillCurrent else { return }
            await applyCompletion(type: type, status: finalStatus, jobId: job.id, videoId: video.id, analysisRepository: analysisRepository, jobQueue: jobQueue, qaBox: qaBox)
        } catch {
            self[keyPath: keyPath] = AnalysisJobRunState()
            if type == .chapterSummary { summarizingChapterId = nil }
            lastError = "无法启动 AI 任务：\(error.localizedDescription)"
        }
    }

    private func applyCompletion(
        type: AIJobType, status: AIJobStatus, jobId: UUID, videoId: UUID,
        analysisRepository: any AnalysisRepository, jobQueue: JobQueue, qaBox: QAResultBox?
    ) async {
        if type == .chapters || type == .chapterSummary {
            let fetched = (try? await analysisRepository.fetchChapters(videoId: videoId))?.sortedByTimeline() ?? chapters
            if status == .completed || type == .chapterSummary {
                chapters = fetched
                onChaptersChanged?(fetched)
                updatePlaybackPosition(ms: lastPositionMs)
            }
        }
        switch status {
        case .completed:
            if type == .summarize { summary = try? await analysisRepository.fetchLatestSummary(videoId: videoId); lastNotice = "AI 视频总结已生成" }
            else if type == .chapters { lastNotice = "智能章节划分已完成" }
            else if type == .chapterSummary { lastNotice = "章节总结已生成" }
            else if type == .qa, let exchange = await qaBox?.get() { qaExchanges.append(exchange) }
        case .cancelled: lastNotice = "AI 任务已取消"
        case .failed: lastError = (try? await jobQueue.listJobs(videoId: videoId))?.first { $0.id == jobId }?.errorMessage ?? "AI 任务失败"
        case .queued, .running: break
        }
    }

    func cancelJob(type: AIJobType) async {
        guard let keyPath = jobKeyPath(for: type), let jobId = self[keyPath: keyPath].jobId else { return }
        await jobQueue?.cancel(jobId: jobId)
    }

    private func jobKeyPath(for type: AIJobType) -> ReferenceWritableKeyPath<AnalysisViewModel, AnalysisJobRunState>? {
        switch type {
        case .summarize: return \.summaryJob
        case .chapters: return \.chaptersJob
        case .chapterSummary: return \.chapterSummaryJob
        case .qa: return \.qaJob
        default: return nil
        }
    }

    func beginAddChapter(atMs positionMs: Int64) {
        cancelEditChapter()
        isAddingChapter = true
        newChapterTitle = ""
        newChapterSummary = ""
        newChapterStartTimeText = TimestampFormatter.formatDisplay(max(0, positionMs))
    }

    func cancelAddChapter() { isAddingChapter = false; newChapterTitle = ""; newChapterSummary = ""; newChapterStartTimeText = "" }

    func beginEditChapter(_ chapter: Chapter) {
        cancelAddChapter()
        editingChapterId = chapter.id
        editChapterTitle = chapter.title
        editChapterSummary = chapter.summary ?? ""
        editChapterStartTimeText = TimestampFormatter.formatDisplay(chapter.startMs)
    }

    func cancelEditChapter() { editingChapterId = nil; editChapterTitle = ""; editChapterSummary = ""; editChapterStartTimeText = "" }

    func commitChapterEditor(isNew: Bool, video: VideoItem, durationMs: Int64) async {
        guard let analysisRepository else { return }
        let title = (isNew ? newChapterTitle : editChapterTitle).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { lastError = "章节标题不能为空。"; return }

        let effectiveDuration = max(video.durationMs, durationMs)
        let rawTime = isNew ? newChapterStartTimeText : editChapterStartTimeText
        let startMs: Int64
        do {
            let parsed = try TimestampFormatter.parseSubtitle(rawTime)
            startMs = effectiveDuration > 0 ? min(max(0, parsed), effectiveDuration) : max(0, parsed)
        } catch {
            lastError = "时间格式无效，请使用 MM:SS 或 HH:MM:SS。"
            return
        }

        let summaryText = (isNew ? newChapterSummary : editChapterSummary).trimmingCharacters(in: .whitespacesAndNewlines)
        let chapter: Chapter
        if isNew {
            chapter = Chapter(
                videoId: video.id, source: .manual, seq: chapters.count + 1, title: title,
                summary: summaryText.isEmpty ? nil : summaryText, startMs: startMs, endMs: max(startMs, effectiveDuration), isEdited: true
            )
        } else {
            guard let id = editingChapterId, let existing = chapters.first(where: { $0.id == id }) else { cancelEditChapter(); return }
            chapter = Chapter(
                id: existing.id, videoId: existing.videoId, source: existing.source, seq: existing.seq, title: title,
                summary: summaryText.isEmpty ? nil : summaryText, startMs: startMs, endMs: max(startMs, existing.endMs), isEdited: true
            )
        }
        do {
            try await analysisRepository.upsertChapter(chapter)
            if isNew { cancelAddChapter(); lastNotice = "已添加自定义章节" } else { cancelEditChapter() }
            await reloadChapters(videoId: video.id, effectiveDurationMs: effectiveDuration)
        } catch {
            lastError = "保存章节失败：\(error.localizedDescription)"
        }
    }

    func deleteChapter(_ chapter: Chapter, video: VideoItem, durationMs: Int64) async {
        guard let analysisRepository else { return }
        do {
            try await analysisRepository.deleteChapter(id: chapter.id)
            if editingChapterId == chapter.id { cancelEditChapter() }
            await reloadChapters(videoId: video.id, effectiveDurationMs: max(video.durationMs, durationMs))
        } catch {
            lastError = "删除章节失败：\(error.localizedDescription)"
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
            lastError = "刷新章节失败：\(error.localizedDescription)"
        }
    }

    func copySummaryMarkdown(video: VideoItem?) {
        guard let video, let summary else { return }
        let markdown = MarkdownSummaryExporter.export(videoTitle: video.title, summary: summary, chapters: chapters)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markdown, forType: .string)
        lastNotice = "已复制 Markdown 总结到剪贴板"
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
            lastNotice = "已导出：\(url.lastPathComponent)"
        } catch {
            lastError = "导出 Markdown 失败：\(error.localizedDescription)"
        }
    }

    private func startObservingJobEvents() {
        guard let jobQueue else { return }
        eventStreamTask = Task { [weak self] in
            let stream = await jobQueue.makeEventStream()
            for await event in stream {
                guard let self else { return }
                let terminal = event.status == .completed || event.status == .failed || event.status == .cancelled
                for keyPath in [\.summaryJob, \.chaptersJob, \.chapterSummaryJob, \.qaJob] as [ReferenceWritableKeyPath<AnalysisViewModel, AnalysisJobRunState>] {
                    if self[keyPath: keyPath].jobId == event.jobId {
                        self[keyPath: keyPath].stageLabel = event.stageLabel
                        self[keyPath: keyPath].progress = event.progress
                        if terminal { self[keyPath: keyPath].isRunning = false }
                        break
                    }
                }
            }
        }
    }

    private static func encodeJSON<T: Encodable>(_ value: T) -> String? {
        (try? JSONEncoder().encode(value)).flatMap { String(data: $0, encoding: .utf8) }
    }
}

private actor QAResultBox {
    private var value: VideoQAExchange?
    func set(_ value: VideoQAExchange) { self.value = value }
    func get() -> VideoQAExchange? { value }
}
