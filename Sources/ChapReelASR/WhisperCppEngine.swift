import ChapReelCore
import Foundation

private final class WhisperCppProcessBox: @unchecked Sendable {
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

private final class WhisperCppLogBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var lineBuffer = Data()

    func append(_ chunk: Data, onLine: (String) -> Void) {
        lock.lock()
        data.append(chunk)
        lineBuffer.append(chunk)

        var lines: [String] = []
        while let newlineIndex = lineBuffer.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
            let lineData = lineBuffer.subdata(in: 0..<newlineIndex)
            lineBuffer.removeSubrange(0...newlineIndex)
            if let line = String(data: lineData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !line.isEmpty {
                lines.append(line)
            }
        }
        lock.unlock()

        for line in lines {
            onLine(line)
        }
    }

    func tailText(maxLength: Int = 600) -> String {
        lock.lock()
        defer { lock.unlock() }
        let full = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return full.count <= maxLength ? full : String(full.suffix(maxLength))
    }
}

/// Optional fallback ASR engine powered by `whisper.cpp` (`whisper-cli`).
public final class WhisperCppEngine: ASREngine, Sendable {
    public let engineId = "whisper.cpp"

    private let executablePath: String?
    private let modelFileURL: URL

    public init(executablePath: String? = nil, modelFileURL: URL) {
        self.executablePath = executablePath
        self.modelFileURL = modelFileURL
    }

    public func transcribe(
        audioURL: URL,
        language: String?,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> [SubtitleCueDraft] {
        guard let cliPath = executablePath ?? ASRModelManager().detectRuntimes().whisperCppPath else {
            throw ASRError.runtimeNotFound("未检测到 whisper-cli，请通过 `brew install whisper-cpp` 安装。")
        }
        guard FileManager.default.fileExists(atPath: modelFileURL.path) else {
            throw ASRError.modelNotFound(modelFileURL.path)
        }

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChapReelWhisperCpp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let outputPrefix = workDir.appendingPathComponent("output").path
        let expectedSRT = URL(fileURLWithPath: "\(outputPrefix).srt")

        var args = [
            "-m", modelFileURL.path,
            "-f", audioURL.path,
            "-osrt",
            "-of", outputPrefix,
            "-pp"
        ]
        if let language, !language.isEmpty, language.lowercased() != "auto" {
            args.append(contentsOf: ["-l", language])
        }

        let box = WhisperCppProcessBox()
        let logs = WhisperCppLogBuffer()

        onProgress(0.05, "正在启动 whisper.cpp")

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
                        if let fraction = WhisperOutputParser.parseProgressFraction(from: line) {
                            let pct = Int((fraction * 100).rounded())
                            onProgress(0.05 + fraction * 0.93, "语音识别 \(pct)%")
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

        guard FileManager.default.fileExists(atPath: expectedSRT.path) else {
            throw ASRError.invalidOutput("whisper.cpp 未生成 SRT 输出文件")
        }
        let srtText = try String(contentsOf: expectedSRT, encoding: .utf8)
        onProgress(1.0, "识别完成")
        return try WhisperOutputParser.parseSRTOutput(srtText)
    }
}
