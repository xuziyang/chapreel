# ChapReel 项目进度与待办清单

- **更新日期**：2026-12-08
- **项目定位**：面向 macOS 14.0+（Apple Silicon 优先）的开源现代化 AI 视频播放器（MIT 许可证）
- **当前所处阶段**：**第一阶段（MVP）M0–M5 已完成**；**第二阶段进行中**：视频媒体库、首页原生 UI/UX 重构、按章节生成总结、AI 视频问答、全格式字幕导入覆盖（`.srt`/`.vtt`/`.ass`/`.ssa`）、AI 章节生成加速优化、图标与辅助功能优化、全链路性能优化（12x–55x）、代码精简（`17,467 -> 8,627` 行，精简 50.6%）、不变量形式化审计（`INVARIANTS.md`）已完成。Debug/Release 构建均已通过，6 个测试目标全部通过（**102 项测试**，含全套确定性属性测试）。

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
  - `FileSecretStore`（使用 `0600` 本地受限权限文件 `~/Library/Application Support/ChapReel/secrets.json` 替代 macOS Keychain，API Key 不写入 SQLite 或 `UserDefaults`）及无头测试用 `InMemorySecretStore`。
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

### 第二阶段（进行中）：视频媒体库
- 领域层新增 `LibraryFolder` 模型与 `LibraryFolderRepository` 协议；`VideoRepository` 扩展 `listAll()`、`setFavorite(videoId:isFavorite:)`、`updateThumbnail(videoId:thumbnailPath:)`。
- 数据库新增增量迁移 `v2_library`（`library_folders` 表）及 GRDB 仓储实现，未改动已发布的 `v1_initial`。
- 完成 `MediaLibraryService`（actor）：递归扫描已添加的媒体文件夹并导入视频、为缺失封面的视频生成缩略图、维护文件夹列表。
- 完成 `VideoThumbnailGenerator`（基于 AVFoundation 的封面帧提取，JPEG 落盘）与可注入的 `ThumbnailGenerating` 协议。
- 完成 `DirectoryWatcher`（FSEvents 递归监听 + 防抖），媒体文件夹内容变化后自动重新扫描。
- 左侧媒体库 UI：全部 / 收藏 / 文件夹分类筛选、最近播放 / 标题 / 时长 / 导入时间排序、封面缩略图、收藏星标、添加与移除媒体文件夹。
- 窗口布局：未选中视频时收起 AI 检查器与播放条，主区域改为封面网格；侧栏去掉品牌头和图标按钮，可在 200–320pt 间拖拽调宽；导入与返回放在工具栏。

### 第二阶段（进行中）：Stitch 设计系统 UI/UX 重设计

- 依据 `.stitch/DESIGN.md` 与 5 张设计稿（媒体库 / 播放字幕 / 章节 / 问答 / 设置与任务浮窗）重写界面：
  - `Views/CRDesignSystem.swift`：Stitch 语义色板（Carbon Studio / Smoked Slate / Graphite Lift / Subtle Graphite / Cinema Ink / Apple Blue / Porcelain / Pewter / Hairline 等，深浅色双套 token，基于动态 `NSColor`）、字号层级、圆角与通用组件（主/次/图标按钮、分段控件、搜索框、下拉按钮、芯片、时间戳胶囊、进度条、空状态、窗口拖拽区）。
  - `Views/CRTitleBar.swift`：隐藏系统标题栏后的统一 ~48pt 标题栏（红绿灯留白、侧栏开关、导入/添加文件夹、居中标题、搜索框、AI 任务胶囊、设置与 AI 面板开关）。
  - `Views/CRSidebar.swift`：媒体库分段导航（全部 / 收藏 / 最近播放 / 本地文件夹 + 计数）、播放模式下的当前播放列表、底部「本地媒体库 · 自动同步」状态。
  - `Views/CRLibraryView.swift`：4 列 16:9 封面网格与列表视图切换、排序菜单、时长角标、收藏星标、观看进度条、「已看 · AI 字幕 · N 章节」元信息。
  - `Views/CRPlayerStage.swift`：Cinema Ink 舞台、画布字幕叠层、当前章节角标、章节分段进度条（含悬停预览）、底部控制栏（上一/播放/下一、时间胶囊、章节胶囊、倍速、音量、音轨、字幕、画中画、全屏）。
  - `Views/CRInspector.swift`：四段式 Tab（字幕 / 总结 / 章节 / 问答），含单行控制条、行内编辑与「已编辑」标记、章节卡片（AI/手动来源、当前章节高亮与操作）、问答卡片（Markdown 渲染、可跳转引用胶囊、建议问题与输入框）。
  - `Views/CRSettings.swift`：设置弹窗（外观与通用 / 本地 ASR / AI 大模型三段式，模型预设卡片、分组表单、隐私提示条、运行时概览、测试连接与保存）、AI 后台任务浮窗、云端发送确认弹窗。
- 状态层新增：媒体库搜索、网格/列表视图、最近播放筛选、每个视频的字幕/章节徽标（`libraryBadges`）、外观同步到 AppKit（`applyAppKitAppearance`）、时间轴悬停位置、章节按时间轴顺序的显示序号。
- 修复：字幕与章节批量落库时 `seq` 重复导致记录丢失的问题（`GRDBSubtitleRepository.normalizedSeqs`，唯一且为正时保留原值，否则按顺序重编号）。
- 新增离线截图对比工具：`Sources/ChapReelApp/SnapshotSupport.swift`（`CHAPREEL_SNAPSHOT_DIR` 启动时在临时数据库注入演示数据并逐屏渲染 PNG，不触碰用户媒体库）与 `scripts/design-compare.sh`（构建 → 渲染 → 与 `.stitch/designs/*.png` 上下拼接对比），对比产物输出到 `.stitch/comparison/`。
- 完成 Stitch 视觉细节全量对齐：引入 `CRMenuTrigger` 修复 macOS SwiftUI `Menu` 在 `.borderlessButton` 下丢失背景/边框与图标错位的问题；校正标题栏、侧边栏、AI 检查器、播放控制栏及设置弹窗的表层/文字/强调色层级；修复 `CRPlainTextField` 深色模式占位符对比度、视频画面内嵌章节角标与字幕叠层定位、章节卡片左侧蓝条高亮、问答行内代码胶囊与内嵌发送框，以及 5 屏对比脚本的裁剪范围。

### 第二阶段（进行中）：按章节总结与视频问答- `VideoAnalysisPipeline` 新增分章精细总结：可针对单个章节或全部章节，只取该时间范围内的字幕；超长章节沿用 Map-Reduce。结果写回 `Chapter.summary`，不改变章节来源（手动章节保持 `.manual`）。
- 新增 `AIJobType.chapterSummary` 与 `AIJobType.qa`。章节面板提供「总结全部」和每行「生成本章精细总结」，云端端点仍走字幕发送确认。
- 右侧新增「问答」Tab：结合章节大纲、当前播放位置附近字幕，以及与问题关键词（含中文双字）重合的字幕行回答。引用通过 `cue_seq` 锚定到真实时间戳，点击即可跳转。会话仅保留在内存中，切换视频时清空。
- 问答、总结与章节都通过现有可插拔 LLM 接口调用（Ollama / OpenAI 兼容 / Anthropic），不在 App 进程内加载模型。

### 第二阶段（进行中）：首页与媒体库 macOS 原生 UI/UX 重构
- **原生统一工具栏（Unified Toolbar）**：切回 `.windowStyle(.titleBar)` 与 `.windowToolbarStyle(.unified(showsTitle: false))`，移除自定义双层标题栏与居中品牌标题；左侧保留折叠侧边栏与克制的「＋ 导入 ▾」下拉菜单（合并导入视频与添加文件夹），右侧集成自适应宽度原生 `NSSearchField`、AI 任务状态弹窗（`.popover`）与设置入口。
- **原生质感侧边栏**：默认宽度收窄至 `212pt`（可拖拽调整并持久化），基于 `NSVisualEffectView(.sidebar)` 实现原生半透明毛玻璃背景，整理为「媒体库（首页 / 全部视频 / 最近播放 / 收藏夹 / 未观看）」「智能媒体库（已生成字幕 / 已生成章节 / 已生成总结）」「本地文件夹」三组，弱化分组标题、计数与底部同步状态权重。
- **独立首页（`CRHomeView`）与纯逻辑分组（`LibraryPresentationHelpers`）**：按真实数据动态展示「继续观看」（含剩余时长、进度百分比、当前播放章节与继续播放按钮）、「最近导入」（含「查看全部」入口）与「最近播放」（自动去重），无数据区块自动隐藏，空库提供简洁导入引导与拖拽高亮反馈。
- **Apple TV 风格 16:9 无边框视频卡片（`CRVideoCard`）**：移除多余外框与背景容器，采用 16:9 圆角封面、底部细进度条、右下角时长角标、悬停快捷操作与完整文件名 Tooltip、最多两行标题，以及轻量级单行 AI 状态（字幕 / 章节数 / 总结 / 进行中进度 / 失败提示，未处理视频不堆叠标签）；支持单击选中、双击播放、方向键/回车/Esc 键盘导航与右键 AI 菜单直达对应面板或触发生成/重试。
- **实机真实窗口截图验证**：更新 `SnapshotSupport.swift` 直接捕获包含系统红绿灯与原生 `NSToolbar` 的真实 `NSWindow`，覆盖深色/浅色首页、单视频、空库、960pt 窄窗口、列表视图与播放器回归 7 个场景。

### 工程深度重构：性能优化、50% 代码精简、属性测试与不变量审计
- **热点性能提升（Release 实测对比 `baseline_timings.txt`）**：
  - `GRDBLibraryBadgeRepository` 单事务批量徽标加载（替换 4N 次串行查询）+ `v3_performance_indexes`（7 条索引）：200 视频加载 **22.25 ms → 1.57 ms（14.2x）**。
  - 纯 Swift UTF-8 字节格式化 `TimestampFormatter` 与单遍 UTF-8 扫描 `SRTCodec`：5000 条 SRT 导出 **83.20 ms → 1.51 ms（55.2x）**；解析 **134.21 ms → 11.42 ms（11.8x）**。
  - `LLMJSONExtractor` 直接解码快路径与 UTF-8 栈式平衡扫描（摆脱 `>100` 候选上限与 Markdown 围栏误切）：200 引用干扰解析 **3.17 ms → 0.061 ms（52.0x）**。
  - `VideoAnalysisPipeline.selectCuesForQuestion` 单遍评分预计算（替换 `sorted` 比较器内重复分词/扫描）：4000 条字幕检索 **200.04 ms → 9.22 ms（21.7x）**。
  - 增量媒体库扫描（解析路径 + 文件大小 + `mtime` 跳过重复哈希）、`BoundedLineLogBuffer` O(1) 游标日志环、App 退出零信号量同步落库、`JobQueue` O(1) 计数调度。
- **代码体量精简**：`Sources/` 从 **17,467 行**精简至 **8,627 行**（减少 **50.6%**），零功能回退，严格保持无 `@State` / `@FocusState`。
- **历史 Bug 属性测试化与形式化不变量审计**：详见 [INVARIANTS.md](INVARIANTS.md)，并在全部 6 个测试模块补充基于确定性 `SplitMix64` 的属性测试与差分对比测试。

### 第二阶段：图标、播放状态与辅助功能
- 统一媒体库筛选、卡片和空状态的字幕、章节、总结符号。视频操作提供明确名称和稳定的点击区域，收藏状态在列表中仅显示一次。视频菜单用「从媒体库移除」表达可通过重新导入恢复的操作。
- 区分 AI 面板入口、任务列表和失败提醒。字幕面板将导出格式与轨道选择拆为独立入口，播放器分别表达播放字幕、字幕样式、静音、迷你悬浮窗和全屏状态。方向键与快进快退按钮统一为 10 秒，悬浮窗的快捷键提示与菜单一致。
- 补充纯图标控件的辅助功能名称与状态，增强浅色模式中收藏、警告和选中状态的对比。修复云端授权弹窗的缺失图标，并为运行中的应用提供独立 Dock 图标。

### 当前构建与自动化测试验收状态
- **Debug 构建**：`swift build` 通过（0 错误）。
- **Release 构建**：`swift build -c release` 通过（0 错误）。
- **全量自动化测试**（6 个测试目标共 **102 项测试全部通过，0 失败，0 跳过**）：
  - `ChapReelCoreTests`：30 项通过（7 套件）
  - `ChapReelPersistenceTests`：11 项通过（2 套件）
  - `ChapReelPlayerTests`：13 项通过（4 套件）
  - `ChapReelJobsTests`：7 项通过（2 套件）
  - `ChapReelASRTests`：13 项通过（4 套件）
  - `ChapReelAITests`：28 项通过（5 套件）

### 第二阶段（进行中）：AI 章节生成速度优化
- **章节专用字幕压缩分块（`TranscriptChunker.chunkForChaptering`）**：按停顿间隔（`≥ 1.5s`）、句末标点（`≥ 6s`）、时间窗（短/中视频 `15s`、长视频 `25s`）和字符上限把连续短字幕合并为带首条 `[#seq MM:SS]` 锚点的语义块（CJK 语段无多余空格拼接），显著减少冗余元数据 Token。
- **端点自适应分片预算与受控并发（`VideoAnalysisPipeline` + `AnalysisViewModel`）**：云端端点默认章节分块上限提升至 `48_000` 字符、并发度 `4`（本地端点 `20_000` 字符、串行 `1`），并通过滑动窗口 `TaskGroup` 并行执行多段 Map 章节检测与多章节精细总结。
- **紧凑 Prompt 与智能跳过 Reduce**：精简章节检测输出指令（2–6 词标题、简短一句话摘要、每段 2–5 个主要转换）；当多段 Map 结果无跨段接缝碰撞/重叠、无重复标题且总数在 `1...14` 之间时自动跳过 Reduce 轮次，直接归一化落库。

### 第二阶段（已调整）：字幕导入下线与字幕显示开关
- 按产品决策下线外部字幕导入功能：移除右侧「字幕」面板工具栏、空状态卡片、播放器字幕菜单、系统菜单（`⌘⇧O`）及拖拽导入入口，不再向用户暴露 `.srt` / `.vtt` / `.ass` 导入路径。
- 播放器控制栏原「播放字幕」菜单改为单一字幕显示开关：有 AI 字幕时切换屏幕字幕条，仅有内嵌字幕轨时回退切换内嵌字幕，再点一次全部隐藏；按钮持续反映当前可见状态并提供辅助功能名称/状态。
- `SubtitleTimelineIndex.displayCue` 增加最长 2 秒的「间隙保持」：Whisper 段结束时间早于实际语音时，屏幕上一条字幕不再提前消失；保持范围不会越过下一条字幕起点，长静音仍会按时清空，且不修改持久化/导出的真实时间戳。
- 底层 `SubtitleFileParser`、`replaceAllTracks` 解析与落库能力保留，不影响既有 AI 字幕生成、编辑、检索、导出与章节/总结流程。

### 第二阶段（进行中）：章节列表样式优化
- 章节卡片标题行改为「序号 + 标题 + 时间戳 + 编辑」结构，时间戳从标题前移到标题右侧并固定宽度不压缩；编辑入口收进标题行，移除独立的底部操作行，卡片更紧凑。
- 手动/已编辑标签与章节概要统一对齐标题列，保留卡片内边距与列表间距；长标题与窄侧栏下的可读性更稳定。

### 第二阶段（进行中）：播放速度快捷键与自定义
- 播放器新增 `X` 减慢、`C` 加快、`Z` 恢复 `1.0x` 的播放速率快捷键，步进 `0.25x`（范围保持 `0.25x–4.0x`）；仅在播放器已打开视频且焦点不在文本输入框时生效。
- 设置「通用」新增播放快捷键自定义：三组动作可从字母/数字等可选键位中重新分配，键位冲突时自动互换，配置持久化到 `UserDefaults` 并即时生效；`M` 静音与 `F` 全屏保持固定。
- 章节卡片不再提供「删除章节」与「生成或更新本章总结」操作，仅保留编辑入口；已有章节概要仍正常展示，底部工具栏的批量「分章总结」不受影响。

### 第二阶段（进行中）：播放器音量滑块修复
- 修复音量滑块单位错配：`PlaybackState.volume` 以 `0...1` 表示音量，滑块却按 `0...100` 读写，导致拖动被引擎钳制为 100%、指示条几乎不显示。现统一使用 `0...1`，并同步修正音量图标阈值、辅助功能增减步长与百分比朗读。

### 第二阶段（进行中）：字幕展示时长自适应延长
- 在 `SubtitleTimelineIndex` 中预计算基于文本语种与标点的估算朗读时长（`estimatedSpeechDurationMs`，CJK/假名/谚文按 400ms/字、停顿标点 160ms、拉丁字母/数字 100ms，单条上限 `120_000` ms，且全程采用溢出安全加法）。
- `SubtitleTimelineIndex.displayCue` 以 `max(endMs, startMs + estimatedSpeechDurationMs) + maxHoldMs` 作为展示保持上限，并严格限制在下一条字幕 `startMs` 之前：对被截断/封顶的字幕（如 8 秒封顶的 SRT 段落或提前结束的 Whisper 片段）保持显示直到话音结束，同时对短句后的真实长静音仍按 `maxHoldMs` 准时清空，不改写持久化或导出的真实时间戳。

### 第二阶段（进行中）：精简左侧媒体库导航
- 移除左侧栏「智能媒体库」分组（有字幕 / 有章节 / 有总结）及对应的 `LibraryFilter`、`LibraryStats` 与空状态分支，保留卡片角标与右键 AI 快捷菜单。

### 第二阶段（进行中）：后台队列聚焦转录字幕任务与大模型直连
- 原工具栏「AI 任务」与后台任务队列（`JobHUDViewModel`、`GRDBLibraryBadgeRepository` 及新增迁移 `v6_transcription_only_jobs`）收缩为纯「转录字幕任务」（`.asr`），界面文案与失败重试入口同步统一为转录字幕。
- 总结、生成章节、分章总结与 AI 问答脱离后台 `JobQueue`（`AnalysisViewModel` 直接以异步 `Task` 调用大模型），保留远程端点隐私授权门控、进度反馈、取消支持与结果落库角标刷新。
- 优化提示横幅生命周期：`AnalysisViewModel` 提示与错误按标签页（`.summary` / `.chapters` / `.qa`）隔离，生成/取消/保存/连接成功等提示支持 3.5–5 秒自动消失与手动关闭；同步补齐字幕、播放器与设置页的互斥清理与手动关闭按钮。

### 第二阶段（进行中）：参考资料上下文、AI 字幕校准与精简章节添加
- 移除章节检查器的手动添加章节入口，保留既有章节编辑与智能章节划分能力。
- 新增按视频绑定的参考资料管理（`ReferenceMaterial`、`v7_reference_materials`、`GRDBReferenceMaterialRepository` 与 `ReferenceMaterialExtractor`），支持导入 PDF（`PDFKit`）、Markdown（`.md`）、纯文本（`.txt`）与网页 URL 正文提取，并在总结、智能章节划分、分章总结、AI 问答及字幕校准中按相关性与预算注入提示上下文。
- 在字幕检查器新增直连大模型的「校准字幕」功能（`VideoAnalysisPipeline.calibrateSubtitles` + `SubtitleRepository.updateCuesText` 批量原子落库），保留原有时间戳与编辑状态标记，且完全独立于后台转录任务队列。
- 设置页新增「上下文窗口」(tokens) 配置项（`LLMConfiguration.contextWindowTokens`）：设置后智能章节划分的转录分块预算按 `tokens × 75%` 缩放（上限 400 万字符），长上下文模型可单次调用完成划章并跳过 Map/Reduce 合并；留空则维持本地 20k / 云端 48k 默认分块。

### 第二阶段（进行中）：统一应用日志与诊断支持
- 在 `ChapReelCore` 新增零外部依赖的 `AppLogger` / `AppLog` 日志子系统：按模块划分类别（`app` / `database` / `library` / `player` / `asr` / `ai` / `jobs` / `subtitles`），同时接入 Apple 统一日志（`os.Logger`，subsystem `com.chapreel`）与 `ChapReelApp` 启用的 `0600` 权限滚动日志文件（`~/Library/Logs/ChapReel/chapreel.log`，单文件上限 5 MB、保留 3 份备份），支持 `CHAPREEL_LOG_LEVEL` 环境变量覆盖与退出刷盘。
- 在数据库迁移、后台任务队列、`libmpv`/OpenGL 渲染上下文、媒体库扫描/目录监听、FFmpeg/WhisperKit 转录管线、HTTP/SSE/LLM 分析管线及本地凭据操作中添加关键生命周期、耗时与错误日志；严格脱敏，不记录 API Key、完整提示词/字幕正文或高频播放帧/时间回调。
- 设置「通用」新增「诊断日志」卡片，支持开关详细调试日志（`DEBUG`）并在 Finder 中直达日志目录。

### 第二阶段（进行中）：智能章节划分自定义提示词- `VideoAnalysisPipeline.generateChapters` 新增 `customInstructions` 参数：经 `customInstructionBlock` 包装（去空白、上限 2000 字符、声明 JSON schema 与 `cue_seq` 锚定规则优先）后注入单次划分、多段 Map 与 Reduce 合并的全部提示词。
- 章节面板新增「提示词」入口与可选输入卡片（`AnalysisViewModel.chapterPromptDraft`，持久化到 UserDefaults，跨启动保留）；输入区改用 200pt 起步的 `TextEditor`，内容超出即可上下滚动，空内容时叠加占位示例文本；划分请求时自动修剪并随 `PendingConsentAction.chapters` 透传，清空后恢复默认行为。
- 取消章节数量限制：单次划分不再要求 3–12 章、Map 段不再限制 2–5 个转折、Reduce 不再合并到 4–14 章，`shouldSkipChapterReduce` 数量闸门（1...14）移除——章节数完全由内容密度决定，Reduce 仅在接缝碰撞或重复标题时触发。

### 第二阶段（进行中）：LLM 请求超时与进度条画面预览
- `LLMProviderFactory` 按端点类型注入空闲超时（`HTTPProviderSupport.defaultTimeoutInterval`）：本地推理 600 秒、云端 300 秒（此前所有请求统一 120 秒），避免大上下文单次划章/总结在非流式静默期触发 `URLError.timedOut`；Provider 的 `timeoutInterval` 参数化不变，测试断言工厂产出的请求携带端点匹配的超时值。
- 进度条悬停/拖动预览显示对应时间点的画面（`PlayerViewModel.requestHoverFramePreview`）：基于 `AVAssetImageGenerator` 的小尺寸内存取帧（320×180、±1s 容差命中最近关键帧），10 秒粒度分桶缓存（上限 48 帧后整清）、80ms 防抖 + 单飞行中任务取消，指针移出或换桶即作废旧请求；预览卡片为 148×83 画面 + 时间戳/章节标题，取帧完成前显示占位图。

### 第二阶段（进行中）：推理模型支持、`max_tokens` 可配置与可诊断错误
- 修复推理模型隐藏思考耗尽 `max_tokens` 预算导致的失败：同时覆盖「HTTP 200 + 空 `content`（含仅返回截断 `reasoning_content`）+ `finish_reason: "length"`」与「网关 5xx 纯文本报预算耗尽（如 OpenCode Go 返回 HTTP 502）」两类场景，分别在 `OpenAICompatibleProvider` 与 `VideoAnalysisPipeline.completeJSON`（`status >= 500` 配合 `LLMError.messageIndicatesBudgetExhaustion` 启发式，HTTP 429 仍走退避重试）映射为 `LLMError.reasoningBudgetExhausted` 并按当前预算倍增重试；`VideoAnalysisPipeline` 接收 `defaultMaxTokens`（由 `AnalysisViewModel` 透传 `config.maxTokens`），避免重试时从用户配置的高预算倒退回 `8192`。
- `LLMConfiguration` 新增可选 `reasoningEffort` 字段（additive Codable，旧配置解码为 `nil`），经 OpenAI 兼容端点透传 `reasoning_effort`（空白字符串自动省略）；设置页「AI 大模型」新增 `max_tokens` 输入（默认 4096，非正数自动清洗并在 Provider 发送时过滤）与风格统一的 `CRSegmentedControl`「推理强度」选择（默认/关闭/低/中/高，Anthropic 隐藏），「测试连接」同步尊重用户配置的 `maxTokens`（未设时回退 512）。
- 新增 Provider 预算耗尽（含带截断 `reasoning_content`）、`reasoning_effort`/非正 `max_tokens` 清洗、旧配置 Codable 兼容、启发式正/负样本、高 `defaultMaxTokens` 升级与 429 不误判及 502 预算耗尽重试等单测。

---

## 二、未完成事项

### A. MVP 实机验收与发布工程项
1. **桌面 GUI 人工实机联调验收**：
   - 使用 `PKG_CONFIG_PATH=/opt/homebrew/lib/pkgconfig:/opt/homebrew/opt/libarchive/lib/pkgconfig swift run ChapReelApp` 启动应用，实机验证多格式视频画面渲染、WhisperKit 真实模型下载与转写、真实 Ollama 或云端 LLM 总结/章节效果、画中画窗口与菜单快捷键交互。
2. **Git 版本管理**：
   - 已完成首次提交（`feat: add ChapReel macOS AI video player MVP`）；后续 UI 重设计、媒体库、章节总结与视频问答改动尚未提交。
3. **macOS `.app` 打包与分发准备**：
   - 当前环境仅安装 Command Line Tools，尚未配置完整 `Xcode.app` 项目或打包流程。发布时需在 `.app` 的 `Info.plist` 引用现有 `AppIcon.icns`，并完成 `libmpv` 及相关依赖的打包、签名和公证。
4. **渲染与状态管理技术债清理**：
   - `MPVVideoView.swift` 目前基于已弃用的 `CAOpenGLLayer` / OpenGL API（编译存在弃用警告），后续可评估迁移至 Metal/MoltenVK 或兼容层。
   - 当前因 CommandLineTools 缺少 `SwiftUIMacros`，所有 UI 状态均收敛在 `@MainActor @Observable` ViewModel 中；安装完整 Xcode 后可保持现状或按需简化局部临时绑定。

### B. 第二阶段功能（待开发）
1. **重要片段识别与收藏**：补充数据表与仓储方法、大模型提取管线（领域层已预留 `AIJobType.highlights`）及右侧「重要片段」Tab 与收藏功能。
2. **跨视频全文搜索**：基于 SQLite FTS5 建立字幕与 AI 分析结果索引，支持快速检索并直达对应视频时间点。

### C. 第三阶段功能（待开发）
1. **视频笔记系统**：支持边看边记、关联视频时间戳的富文本/Markdown 笔记。
2. **知识库管理**：跨视频知识点沉淀、标签整理与双向关联。
3. **多视频联合检索与问答**：跨整个媒体库/课程合集的 RAG 联合问答。
4. **视频片段导出**：基于 FFmpeg 按章节或重要片段时间范围无损/重编码裁剪导出独立视频片段。
5. **英语学习与逐句跟读模式**：复读循环、听写遮罩、逐句跳转与语音跟读辅助。
