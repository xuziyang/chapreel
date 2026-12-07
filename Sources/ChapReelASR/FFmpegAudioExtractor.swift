import ChapReelCore
import Foundation

private final class CancelableProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    func attach(_ process: Process) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelled {
            return false
        }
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

private final class SafeDataBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var pendingLineBuffer = Data()

    func append(_ chunk: Data, onLine: ((String) -> Void)? = nil) {
        lock.lock()
        data.append(chunk)
        if let onLine {
            pendingLineBuffer.append(chunk)
            while let newlineRange = pendingLineBuffer.firstRange(of: Data([0x0A])) {
                let lineData = pendingLineBuffer.subdata(in: 0..<newlineRange.lowerBound)
                pendingLineBuffer.removeSubrange(0...newlineRange.lowerBound)
                if let line = String(data: lineData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                   !line.isEmpty {
                    lock.unlock()
                    onLine(line)
                    lock.lock()
                }
            }
        }
        lock.unlock()
    }

    func stringValue() -> String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Extracts 16kHz mono 16-bit PCM WAV audio from any FFmpeg-supported container.
public final class FFmpegAudioExtractor: AudioExtracting, Sendable {
    private let explicitFFmpegPath: String?

    public init(ffmpegPath: String? = nil) {
        self.explicitFFmpegPath = ffmpegPath
    }

    public static func locateFFmpeg(explicitPath: String? = nil) -> String? {
        if let explicitPath, FileManager.default.isExecutableFile(atPath: explicitPath) {
            return explicitPath
        }
        let candidates = [
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
            "/usr/bin/ffmpeg"
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public func extractAudioToWAV(
        videoURL: URL,
        durationMs: Int64,
        outputURL: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        guard FileManager.default.fileExists(atPath: videoURL.path) else {
            throw AudioExtractionError.inputNotFound(videoURL.path)
        }
        guard let ffmpegPath = Self.locateFFmpeg(explicitPath: explicitFFmpegPath) else {
            throw AudioExtractionError.ffmpegNotFound
        }

        try? FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? FileManager.default.removeItem(at: outputURL)

        let box = CancelableProcessBox()
        let stdoutBuffer = SafeDataBuffer()
        let stderrBuffer = SafeDataBuffer()

        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled || box.isCancelled {
                    continuation.resume(throwing: AudioExtractionError.cancelled)
                    return
                }

                let process = Process()
                process.executableURL = URL(fileURLWithPath: ffmpegPath)
                process.arguments = [
                    "-y",
                    "-nostdin",
                    "-i", videoURL.path,
                    "-vn",
                    "-ac", "1",
                    "-ar", "16000",
                    "-c:a", "pcm_s16le",
                    "-progress", "pipe:1",
                    "-loglevel", "error",
                    outputURL.path
                ]

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                let ioGroup = DispatchGroup()
                ioGroup.enter()
                stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    if chunk.isEmpty {
                        handle.readabilityHandler = nil
                        ioGroup.leave()
                        return
                    }
                    stdoutBuffer.append(chunk) { line in
                        if let fraction = Self.parseProgressLine(line, durationMs: durationMs) {
                            onProgress(fraction)
                        }
                    }
                }

                ioGroup.enter()
                stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    if chunk.isEmpty {
                        handle.readabilityHandler = nil
                        ioGroup.leave()
                        return
                    }
                    stderrBuffer.append(chunk)
                }

                process.terminationHandler = { finishedProcess in
                    ioGroup.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                        continuation.resume(returning: finishedProcess.terminationStatus)
                    }
                }

                guard box.attach(process) else {
                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    continuation.resume(throwing: AudioExtractionError.cancelled)
                    return
                }

                do {
                    try process.run()
                } catch {
                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    continuation.resume(
                        throwing: AudioExtractionError.processFailed(-1, error.localizedDescription)
                    )
                }
            }
        } onCancel: {
            box.cancel()
        }

        if box.isCancelled || Task.isCancelled {
            try? FileManager.default.removeItem(at: outputURL)
            throw AudioExtractionError.cancelled
        }

        if status != 0 {
            try? FileManager.default.removeItem(at: outputURL)
            let errText = stderrBuffer.stringValue().trimmingCharacters(in: .whitespacesAndNewlines)
            if errText.localizedCaseInsensitiveContains("does not contain any stream")
                || errText.localizedCaseInsensitiveContains("matches no streams") {
                throw AudioExtractionError.noAudioStream
            }
            throw AudioExtractionError.processFailed(status, errText)
        }

        guard FileManager.default.fileExists(atPath: outputURL.path) else {
            throw AudioExtractionError.noAudioStream
        }
        onProgress(1.0)
    }

    private static func parseProgressLine(_ line: String, durationMs: Int64) -> Double? {
        guard durationMs > 0, line.hasPrefix("out_time_us=") else {
            return nil
        }
        let valueString = line.dropFirst("out_time_us=".count)
        guard let microseconds = Double(valueString), microseconds >= 0 else {
            return nil
        }
        let totalMicroseconds = Double(durationMs) * 1000.0
        guard totalMicroseconds > 0 else { return nil }
        return min(0.99, max(0.0, microseconds / totalMicroseconds))
    }
}
