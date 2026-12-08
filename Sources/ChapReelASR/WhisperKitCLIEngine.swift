import ChapReelCore
import Foundation

/// Local Apple Silicon ASR engine powered by `whisperkit-cli` (MIT, CoreML + Neural Engine).
public final class WhisperKitCLIEngine: ASREngine, Sendable {
    public let engineId = "whisperkit-cli"
    private let executablePath: String?, modelPreset: ASRModelPreset, modelCacheDirectory: URL

    private final class SupportCache: @unchecked Sendable {
        private let lock = NSLock(); private var entries: [String: Bool] = [:]
        func get(_ key: String) -> Bool? { lock.withLock { entries[key] } }
        func set(_ key: String, _ value: Bool) { lock.withLock { entries[key] = value } }
    }
    private static let supportCache = SupportCache()

    public init(executablePath: String? = nil, modelPreset: ASRModelPreset = .small, modelCacheDirectory: URL? = nil) {
        self.executablePath = executablePath; self.modelPreset = modelPreset
        self.modelCacheDirectory = modelCacheDirectory ?? ASRModelManager().cacheDirectory
    }

    public func transcribe(audioURL: URL, language: String?, onProgress: @escaping @Sendable (Double, String) -> Void) async throws -> [SubtitleCueDraft] {
        guard let cliPath = executablePath ?? ASRModelManager().locateWhisperKitCLI() else {
            AppLog.asr.error("whisperkit-cli runtime not found")
            throw ASRError.runtimeNotFound("未检测到 whisperkit-cli，请通过 `brew install whisperkit-cli` 安装。")
        }
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            AppLog.asr.error("Audio input missing for WhisperKit: \(audioURL.lastPathComponent)")
            throw ASRError.invalidOutput("找不到音频文件：\(audioURL.path)")
        }

        try FileManager.default.createDirectory(at: modelCacheDirectory, withIntermediateDirectories: true)
        let reportDir = FileManager.default.temporaryDirectory.appendingPathComponent("ChapReelWhisperKit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: reportDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: reportDir) }

        let args = Self.transcribeArguments(audioPath: audioURL.path, modelPreset: modelPreset, modelCacheDirectory: modelCacheDirectory,
            reportDirectory: reportDir, language: language, supportsModelPrefix: Self.supportsModelPrefix(executablePath: cliPath))
        AppLog.asr.info("Launching whisperkit-cli preset=\(modelPreset.rawValue) lang=\(language ?? "auto")")

        final class ProgressGate: @unchecked Sendable {
            private let lock = NSLock(); private var maxProgress = 0.02
            func emit(_ fraction: Double, stage: String, warmOnly: Bool = false, sink: (Double, String) -> Void) {
                let next: Double? = lock.withLock {
                    if warmOnly && maxProgress >= 0.1 { return nil }
                    let val = max(maxProgress, min(1.0, fraction))
                    guard val > maxProgress || !warmOnly else { return nil }
                    maxProgress = max(maxProgress, val); return val
                }
                if let next { sink(next, stage) }
            }
        }
        let gate = ProgressGate()
        onProgress(0.02, "正在启动 WhisperKit (\(modelPreset.displayName))")

        let handleLine: @Sendable (String) -> Void = { line in
            if let fraction = WhisperOutputParser.parseProgressFraction(from: line) {
                gate.emit(0.1 + fraction * 0.88, stage: "语音识别 \(Int((fraction * 100).rounded()))%", sink: onProgress)
            } else if line.localizedCaseInsensitiveContains("loading") || line.localizedCaseInsensitiveContains("compiling") || line.localizedCaseInsensitiveContains("specializing") {
                gate.emit(0.08, stage: "正在优化 CoreML 模型（首次较慢）...", warmOnly: true, sink: onProgress)
            }
        }

        let result: (exitCode: Int32, cancelled: Bool, stdoutTail: String, stderrTail: String)
        do { result = try await SubprocessRunner.run(executablePath: cliPath, arguments: args, splitOnCarriageReturn: true, onStdoutLine: handleLine, onStderrLine: handleLine) }
        catch is CancellationError {
            AppLog.asr.warning("whisperkit-cli transcription cancelled")
            throw ASRError.cancelled
        }
        catch {
            AppLog.asr.error("whisperkit-cli launch failed: \(AppLog.truncate(error.localizedDescription))")
            throw ASRError.processFailed(-1, error.localizedDescription)
        }

        if result.cancelled {
            AppLog.asr.warning("whisperkit-cli transcription cancelled")
            throw ASRError.cancelled
        }
        guard result.exitCode == 0 else {
            let detail = [result.stdoutTail, result.stderrTail].filter { !$0.isEmpty }.joined(separator: "\n")
            AppLog.asr.error("whisperkit-cli failed exitCode=\(result.exitCode) detail=\(AppLog.truncate(detail))")
            throw ASRError.processFailed(result.exitCode, detail)
        }
        let files = (try? FileManager.default.contentsOfDirectory(at: reportDir, includingPropertiesForKeys: nil)) ?? []
        if let jsonURL = files.first(where: { $0.pathExtension.lowercased() == "json" }) {
            AppLog.asr.debug("Parsing WhisperKit JSON report \(jsonURL.lastPathComponent)")
            onProgress(1.0, "识别完成"); return try WhisperOutputParser.parseWhisperKitJSON(try Data(contentsOf: jsonURL))
        }
        if let srtURL = files.first(where: { $0.pathExtension.lowercased() == "srt" }) {
            AppLog.asr.debug("Parsing WhisperKit SRT report \(srtURL.lastPathComponent)")
            onProgress(1.0, "识别完成"); return try WhisperOutputParser.parseSRTOutput(try String(contentsOf: srtURL, encoding: .utf8))
        }
        AppLog.asr.error("whisperkit-cli finished without JSON or SRT output in report directory")
        throw ASRError.invalidOutput("WhisperKit 未生成 JSON 或 SRT 结果文件")
    }

    static func transcribeArguments(audioPath: String, modelPreset: ASRModelPreset, modelCacheDirectory: URL, reportDirectory: URL, language: String?, supportsModelPrefix: Bool) -> [String] {
        var args = ["transcribe", "--audio-path", audioPath, "--model", supportsModelPrefix ? modelPreset.whisperKitBaseModelName : modelPreset.whisperKitModelName,
                    "--download-model-path", modelCacheDirectory.path, "--skip-special-tokens", "--verbose", "--report", "--report-path", reportDirectory.path]
        if supportsModelPrefix { args.append(contentsOf: ["--model-prefix", "openai"]) }
        if let language, !language.isEmpty, language.lowercased() != "auto" { args.append(contentsOf: ["--language", language]) }
        return args
    }

    static func supportsModelPrefix(executablePath: String) -> Bool {
        if let cached = supportCache.get(executablePath) { return cached }
        let p = Process(); p.executableURL = URL(fileURLWithPath: executablePath); p.arguments = ["transcribe", "--help"]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        let ok: Bool = (try? p.run()).map { _ in let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit(); return String(decoding: d, as: UTF8.self).contains("--model-prefix") } ?? false
        supportCache.set(executablePath, ok); return ok
    }
}
