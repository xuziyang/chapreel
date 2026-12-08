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
            throw AudioExtractionError.inputNotFound(videoURL.path)
        }
        guard let ffmpegPath = Self.locateFFmpeg(explicitPath: explicitFFmpegPath) else {
            throw AudioExtractionError.ffmpegNotFound
        }

        try? FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: outputURL)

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
            throw AudioExtractionError.cancelled
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            throw AudioExtractionError.processFailed(-1, error.localizedDescription)
        }

        if result.cancelled {
            try? FileManager.default.removeItem(at: outputURL)
            throw AudioExtractionError.cancelled
        }

        if result.exitCode != 0 {
            try? FileManager.default.removeItem(at: outputURL)
            if result.stderrTail.localizedCaseInsensitiveContains("does not contain any stream")
                || result.stderrTail.localizedCaseInsensitiveContains("matches no streams") {
                throw AudioExtractionError.noAudioStream
            }
            throw AudioExtractionError.processFailed(result.exitCode, result.stderrTail)
        }

        guard FileManager.default.fileExists(atPath: outputURL.path) else {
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
