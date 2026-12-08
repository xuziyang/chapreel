import ChapReelCore
import Foundation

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
        return ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public func extractAudioToWAV(
        videoURL: URL,
        durationMs: Int64,
        outputURL: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        guard FileManager.default.fileExists(atPath: videoURL.path) else {
            AppLog.asr.error("FFmpeg input missing: \(videoURL.lastPathComponent)")
            throw AudioExtractionError.inputNotFound(videoURL.path)
        }
        guard let ffmpegPath = Self.locateFFmpeg(explicitPath: explicitFFmpegPath) else {
            AppLog.asr.error("FFmpeg executable not found")
            throw AudioExtractionError.ffmpegNotFound
        }

        try? FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: outputURL)

        AppLog.asr.debug("Launching ffmpeg (\(ffmpegPath)) for \(videoURL.lastPathComponent) durationMs=\(durationMs)")
        let args = [
            "-y", "-nostdin", "-i", videoURL.path,
            "-vn", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le",
            "-progress", "pipe:1", "-loglevel", "error", outputURL.path
        ]

        let result: (exitCode: Int32, cancelled: Bool, stdoutTail: String, stderrTail: String)
        do {
            result = try await SubprocessRunner.run(
                executablePath: ffmpegPath,
                arguments: args,
                onStdoutLine: { line in
                    if let fraction = Self.parseProgressLine(line, durationMs: durationMs) {
                        onProgress(fraction)
                    }
                }
            )
        } catch is CancellationError {
            try? FileManager.default.removeItem(at: outputURL)
            AppLog.asr.warning("FFmpeg extraction cancelled for \(videoURL.lastPathComponent)")
            throw AudioExtractionError.cancelled
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            AppLog.asr.error("FFmpeg launch error: \(AppLog.truncate(error.localizedDescription))")
            throw AudioExtractionError.processFailed(-1, error.localizedDescription)
        }

        if result.cancelled {
            try? FileManager.default.removeItem(at: outputURL)
            AppLog.asr.warning("FFmpeg extraction cancelled for \(videoURL.lastPathComponent)")
            throw AudioExtractionError.cancelled
        }

        if result.exitCode != 0 {
            try? FileManager.default.removeItem(at: outputURL)
            if result.stderrTail.localizedCaseInsensitiveContains("does not contain any stream")
                || result.stderrTail.localizedCaseInsensitiveContains("matches no streams") {
                AppLog.asr.warning("FFmpeg found no audio stream in \(videoURL.lastPathComponent)")
                throw AudioExtractionError.noAudioStream
            }
            AppLog.asr.error("FFmpeg failed exitCode=\(result.exitCode) stderr=\(AppLog.truncate(result.stderrTail))")
            throw AudioExtractionError.processFailed(result.exitCode, result.stderrTail)
        }

        guard FileManager.default.fileExists(atPath: outputURL.path) else {
            AppLog.asr.warning("FFmpeg produced no WAV output for \(videoURL.lastPathComponent)")
            throw AudioExtractionError.noAudioStream
        }
        onProgress(1.0)
    }

    private static func parseProgressLine(_ line: String, durationMs: Int64) -> Double? {
        guard durationMs > 0, line.hasPrefix("out_time_us="),
              let microseconds = Double(line.dropFirst("out_time_us=".count)), microseconds >= 0
        else { return nil }
        let totalMicroseconds = Double(durationMs) * 1000.0
        guard totalMicroseconds > 0 else { return nil }
        return min(0.99, max(0.0, microseconds / totalMicroseconds))
    }
}
