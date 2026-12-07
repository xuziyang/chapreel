import ChapReelCore
import Foundation

private final class ASRProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    func attach(_ process: Process) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { return false }
        self.process = process
        return true
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let running = process
        lock.unlock()
        if let running, running.isRunning {
            running.terminate()
        }
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

private final class ASRLogAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var lineBuffer = Data()

    func append(_ chunk: Data, onLine: (String) -> Void) {
        lock.lock()
        data.append(chunk)
        lineBuffer.append(chunk)

        var extracted: [String] = []
        while let newlineIndex = lineBuffer.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
            let lineData = lineBuffer.subdata(in: 0..<newlineIndex)
            lineBuffer.removeSubrange(0...newlineIndex)
            if let line = String(data: lineData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !line.isEmpty {
                extracted.append(line)
            }
        }
        lock.unlock()

        for line in extracted {
            onLine(line)
        }
    }

    func tailText(maxLength: Int = 600) -> String {
        lock.lock()
        defer { lock.unlock() }
        let full = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if full.count <= maxLength {
            return full
        }
        return String(full.suffix(maxLength))
    }
}

/// Local Apple Silicon ASR engine powered by `whisperkit-cli` (MIT, CoreML + Neural Engine).
public final class WhisperKitCLIEngine: ASREngine, Sendable {
    public let engineId = "whisperkit-cli"

    private let executablePath: String?
    private let modelPreset: ASRModelPreset
    private let modelCacheDirectory: URL

    public init(
        executablePath: String? = nil,
        modelPreset: ASRModelPreset = .small,
        modelCacheDirectory: URL? = nil
    ) {
        self.executablePath = executablePath
        self.modelPreset = modelPreset
        if let modelCacheDirectory {
            self.modelCacheDirectory = modelCacheDirectory
        } else {
            self.modelCacheDirectory = ASRModelManager().cacheDirectory
        }
    }

    public func transcribe(
        audioURL: URL,
        language: String?,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> [SubtitleCueDraft] {
        guard let cliPath = executablePath ?? ASRModelManager().detectRuntimes().whisperKitCLIPath else {
            throw ASRError.runtimeNotFound("未检测到 whisperkit-cli，请通过 `brew install whisperkit-cli` 安装。")
        }
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            throw ASRError.invalidOutput("找不到音频文件：\(audioURL.path)")
        }

        try FileManager.default.createDirectory(at: modelCacheDirectory, withIntermediateDirectories: true)
        let reportDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChapReelWhisperKit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: reportDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: reportDir) }

        var args = [
            "transcribe",
            "--audio-path", audioURL.path,
            "--model", modelPreset.whisperKitModelName,
            "--download-model-path", modelCacheDirectory.path,
            "--skip-special-tokens",
            "--verbose",
            "--report",
            "--report-path", reportDir.path
        ]
        if let language, !language.isEmpty, language.lowercased() != "auto" {
            args.append(contentsOf: ["--language", language])
        }

        let box = ASRProcessBox()
        let logs = ASRLogAccumulator()

        onProgress(0.02, "正在启动 WhisperKit (\(modelPreset.displayName))")

        let exitCode: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled || box.isCancelled {
                    continuation.resume(throwing: ASRError.cancelled)
                    return
                }

                let process = Process()
                process.executableURL = URL(fileURLWithPath: cliPath)
                process.arguments = args

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                let ioGroup = DispatchGroup()

                let handleChunk: @Sendable (Data) -> Void = { chunk in
                    logs.append(chunk) { line in
                        if line.localizedCaseInsensitiveContains("loading")
                            || line.localizedCaseInsensitiveContains("compiling")
                            || line.localizedCaseInsensitiveContains("specializing") {
                            onProgress(0.08, "正在优化 CoreML 模型（首次较慢）...")
                        } else if let fraction = WhisperOutputParser.parseProgressFraction(from: line) {
                            let pct = Int((fraction * 100).rounded())
                            onProgress(0.1 + fraction * 0.88, "语音识别 \(pct)%")
                        }
                    }
                }

                ioGroup.enter()
                stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    if chunk.isEmpty {
                        handle.readabilityHandler = nil
                        ioGroup.leave()
                        return
                    }
                    handleChunk(chunk)
                }

                ioGroup.enter()
                stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    if chunk.isEmpty {
                        handle.readabilityHandler = nil
                        ioGroup.leave()
                        return
                    }
                    handleChunk(chunk)
                }

                process.terminationHandler = { finished in
                    ioGroup.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                        continuation.resume(returning: finished.terminationStatus)
                    }
                }

                guard box.attach(process) else {
                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    continuation.resume(throwing: ASRError.cancelled)
                    return
                }

                do {
                    try process.run()
                } catch {
                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    continuation.resume(throwing: ASRError.processFailed(-1, error.localizedDescription))
                }
            }
        } onCancel: {
            box.cancel()
        }

        if box.isCancelled || Task.isCancelled {
            throw ASRError.cancelled
        }

        guard exitCode == 0 else {
            throw ASRError.processFailed(exitCode, logs.tailText())
        }

        let files = (try? FileManager.default.contentsOfDirectory(
            at: reportDir,
            includingPropertiesForKeys: nil
        )) ?? []

        if let jsonURL = files.first(where: { $0.pathExtension.lowercased() == "json" }) {
            let data = try Data(contentsOf: jsonURL)
            onProgress(1.0, "识别完成")
            return try WhisperOutputParser.parseWhisperKitJSON(data)
        }

        if let srtURL = files.first(where: { $0.pathExtension.lowercased() == "srt" }) {
            let text = try String(contentsOf: srtURL, encoding: .utf8)
            onProgress(1.0, "识别完成")
            return try WhisperOutputParser.parseSRTOutput(text)
        }

        throw ASRError.invalidOutput("WhisperKit 未生成 JSON 或 SRT 结果文件")
    }
}
