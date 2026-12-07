# ChapReel 项目进度与待办清单

- **更新日期**：2026-12-07
- **项目定位**：面向 macOS 14.0+（Apple Silicon 优先）的开源现代化 AI 视频播放器（MIT 许可证）
- **当前所处阶段**：**第一阶段（MVP）M0–M5 代码实现与自动化测试全部完成**；构建（Debug / Release）均已通过，6 个测试目标共 **49/49 项测试全部通过**；当前工作区尚未执行首次 `git commit`。

---

## 一、已完成进度（第一阶段 MVP：M0–M5）

### M0：基础骨架与本地持久化
- 初始化 SwiftPM 多模块工程（`Package.swift`、`LICENSE` MIT、`.gitignore`、`README.md`）。
- 完成 `ChapReelCore` 领域模型（`VideoItem`、`SubtitleTrack`、`SubtitleCue`、`VideoSummary`、`Chapter`、`AIJob`）、服务协议（`VideoRepository`、`SubtitleRepository`、`AnalysisRepository`、`JobRepository`、`LLMProvider` 等）、文件指纹计算、时间戳格式化与编解码/导出工具（SRT / VTT / TXT / Markdown）。
- 完成 `ChapReelPersistence`：基于 `GRDB.swift` 初始化 SQLite（WAL 模式、外键约束、`v1_initial` 迁移表结构：`videos`、`subtitle_tracks`、`subtitle_cues`、`video_summaries`、`chapters`、`ai_jobs`）及各 GRDB 仓储实现。

### M1：多格式视频播放与媒体导入
- 引入系统动态库桥接模块 `CLibmpv`（`libmpv`，LGPL-2.1+ 动态链接）。
- 完成 `ChapReelPlayer`：
  - `LibMPVEngine`（支持 `vo=libmpv` 嵌入渲染与无头测试模式）、`MPVVideoView.swift`（`CAOpenGLLayer` 渲染视图）。
  - `MediaImportService`（支持 MP4 / MKV / MOV / AVI / WebM 单文件、文件夹递归导入与内容哈希断点恢复）。
  - 播放控制：倍速调节（`0.25x–4.0x`）、音轨/内置字幕切换、外挂字幕加载、字幕字号与底部偏移样式、全屏、播放列表与最近播放记录、播放进度自动持久化与近尾端重置。

### M2：异步任务队列与本地 ASR 字幕生成
- 完成 `ChapReelJobs`：Actor 隔离的 `JobQueue`（重任务并发=1 / 轻任务并发=2、广播进度事件流、取消时通过独立非取消任务安全落库终态、启动恢复中断任务、任务重试）。
- 完成 `ChapReelASR`：
  - `FFmpegAudioExtractor`（提取 16kHz 单声道 16-bit PCM WAV）。
  - `ASRModelManager`（本地运行时检测与内存推荐预设）。
  - `WhisperKitCLIEngine`（Apple Silicon / ANE 优先）与 `WhisperCppEngine`、`WhisperOutputParser`。
  - `TranscriptionPipeline`（按视频内容哈希缓存已有 ASR 字幕避免重复转写，支持强制重新生成与中途取消清理临时音频）。

### M3：实时字幕同步、搜索、编辑与三栏桌面壳层
- 完成 `SubtitleTimelineIndex`（`O(log N)` 二分查找当前时间轴字幕与关键字过滤）。
- 完成 `ChapReelApp` 三栏布局界面（左栏播放列表与最近记录、中间播放器舞台与控制栏、右栏 AI 检查器）、工具栏 Job HUD 进度/取消/重试浮层、`KeyboardShortcutMonitor` 局部快捷键监听，以及字幕时间轴自动跟随高亮、关键字搜索（`⌘F`）、行内编辑保存、画面底部 AI 字幕叠层开关、SRT / VTT / TXT 导出。

### M4：插件化大模型层、AI 总结与智能章节
- 扩展 `AnalysisRepository` 与 `GRDBAnalysisRepository`，支持 `deleteChapter(id:)`。
- 完成 `ChapReelAI`：
  - `LLMConfiguration`（Ollama / OpenAI / DeepSeek / Anthropic 预设及 `isLocalEndpoint` 本地/云端端点判定）与可注入 `HTTPTransport`。
  - `KeychainSecretStore`（基于 macOS `Security.framework`，API Key 仅存于 Keychain，不写入 SQLite 或 `UserDefaults`）及无头测试用 `InMemorySecretStore`。
  - `OpenAICompatibleProvider`（兼容 OpenAI / Ollama / LM Studio / DeepSeek）与 `AnthropicProvider`（`/v1/messages`），支持普通补全与 SSE 流式返回。
  - `TranscriptChunker`（带重叠的长字幕切片）与 `LLMJSONExtractor`（自动剥离 `<think>` 块与 Markdown 代码围栏并提取平衡 JSON）。
  - `VideoAnalysisPipeline`（单次请求与长字幕 Map-Reduce 总结/章节划分，利用 `cue_seq` 将时间戳锚定到真实字幕、钳位至视频时长、去重并保留 `.manual` 手动章节）。
- 完成 `AnalysisViewModel` 与 UI 面板：
  - 右侧「总结」Tab（摘要、点击时间戳跳转的核心知识点、复制/导出 Markdown `.md`）。
  - 右侧「章节」Tab（AI 划分、内联手动新增/编辑/删除、当前播放章节高亮、`⇧←` / `⇧→` 章节切换、进度条章节刻度与悬停章节预览）。
  - 统一设置弹窗（本地 ASR + AI 模型配置与连接测试）与云端发送字幕隐私确认门控（绝不上传本地音视频）。

### M5：MVP 收尾、体验打磨与集成验收
- 新增画中画 / 置顶迷你窗口切换（`⌘⇧P`，`.floating` + `.canJoinAllSpaces`，自动收起侧边栏并保存/恢复窗口布局与尺寸）及外观主题切换（跟随系统 / 浅色 / 深色）。
- 修复 `JobQueue` 在快速并发任务下的晚到进度回调覆写终态及 `waitUntilFinished` 重入竞态问题。
- 新增端到端离线 MVP 集成测试 [EndToEndMVPWorkflowTests.swift](file:///Users/xuziyang/code/github/xzygh/chapreel/Tests/ChapReelAITests/EndToEndMVPWorkflowTests.swift) 并完善 [README.md](file:///Users/xuziyang/code/github/xzygh/chapreel/README.md)。

### 当前构建与自动化测试验收状态
- **Debug 构建**：`swift build` 通过（0 错误）。
- **Release 构建**：`swift build -c release` 通过（0 错误）。
- **全量自动化测试**（6 个测试目标合计 **49/49 通过，0 失败**）：
  - `ChapReelCoreTests`：12/12 通过
  - `ChapReelPersistenceTests`：5/5 通过
  - `ChapReelPlayerTests`：7/7 通过
  - `ChapReelJobsTests`：5/5 通过
  - `ChapReelASRTests`：9/9 通过
  - `ChapReelAITests`：11/11 通过

---

## 二、未完成事项

### A. MVP 实机验收与发布工程项
1. **桌面 GUI 人工实机联调验收**：
   - 使用 `PKG_CONFIG_PATH=/opt/homebrew/lib/pkgconfig:/opt/homebrew/opt/libarchive/lib/pkgconfig swift run ChapReelApp` 启动应用，实机验证多格式视频画面渲染、WhisperKit 真实模型下载与转写、真实 Ollama 或云端 LLM 总结/章节效果、画中画窗口与菜单快捷键交互。
2. **首次 Git 提交与版本管理**：
   - 审查现有工作区新增文件并创建初始提交（`git add` / `git commit`）。
3. **macOS `.app` 打包与分发准备**：
   - 当前环境仅安装 Command Line Tools，尚未配置完整 `Xcode.app` 项目/打包流程；待安装 Xcode 后补充 `.app` Bundle、`Info.plist`、应用图标、`libmpv` 及相关依赖 dylib 打包签名与公证脚本。
4. **渲染与状态管理技术债清理**：
   - `MPVVideoView.swift` 目前基于已弃用的 `CAOpenGLLayer` / OpenGL API（编译存在弃用警告），后续可评估迁移至 Metal/MoltenVK 或兼容层。
   - 当前因 CommandLineTools 缺少 `SwiftUIMacros`，所有 UI 状态均收敛在 `@MainActor @Observable` ViewModel 中；安装完整 Xcode 后可保持现状或按需简化局部临时绑定。

### B. 第二阶段功能（待开发）
1. **视频媒体库**：指定目录自动扫描与监听、视频封面缩略图生成与展示、分类、收藏与筛选排序。
2. **字幕多语言翻译与双语编辑**：接入插件化 LLM 翻译流水线（数据库与模型层已预留 `SubtitleCue.translatedText` 与 `AIJobType.translate`），支持双语对照展示与编辑。
3. **重要片段识别与收藏**：补充数据表与仓储方法、大模型提取管线（领域层已预留 `AIJobType.highlights`）及右侧「重要片段」Tab 与收藏功能。
4. **按章节生成总结**：支持针对单个或全部智能章节生成分章精细摘要。
5. **跨视频全文搜索**：基于 SQLite FTS5 建立字幕与 AI 分析结果索引，支持快速检索并直达对应视频时间点。
6. **AI 视频问答**：结合当前视频字幕与章节上下文实现问答与时间戳引用跳转；同步评估接入本地 `mlx-swift` 作为端侧推理后端。

### C. 第三阶段功能（待开发）
1. **视频笔记系统**：支持边看边记、关联视频时间戳的富文本/Markdown 笔记。
2. **知识库管理**：跨视频知识点沉淀、标签整理与双向关联。
3. **多视频联合检索与问答**：跨整个媒体库/课程合集的 RAG 联合问答。
4. **视频片段导出**：基于 FFmpeg 按章节或重要片段时间范围无损/重编码裁剪导出独立视频片段。
5. **英语学习与逐句跟读模式**：复读循环、听写遮罩、逐句跳转与语音跟读辅助。
