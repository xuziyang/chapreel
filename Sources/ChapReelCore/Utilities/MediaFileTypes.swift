import Foundation

/// Supported media/subtitle extensions and playback resume helpers.
public enum MediaFileTypes {
    public static let videoExtensions: Set<String> = [
        "mp4", "mkv", "mov", "avi", "webm", "m4v", "ts", "flv", "wmv"
    ]

    public static let subtitleExtensions: Set<String> = [
        "srt", "vtt", "ass", "ssa"
    ]

    public static func isVideoFile(_ url: URL) -> Bool {
        videoExtensions.contains(url.pathExtension.lowercased())
    }

    public static func isSubtitleFile(_ url: URL) -> Bool {
        subtitleExtensions.contains(url.pathExtension.lowercased())
    }

    /// Returns a safe resume position in milliseconds, restarting from 0 if the
    /// video was never started or already reached the final 3 seconds (for clips > 3s).
    public static func resumePositionMs(lastPositionMs: Int64, durationMs: Int64) -> Int64 {
        guard lastPositionMs > 0 else { return 0 }
        guard durationMs > 0 else { return lastPositionMs }
        if durationMs > 3_000 {
            if lastPositionMs >= durationMs - 3_000 { return 0 }
        } else if lastPositionMs >= durationMs {
            return 0
        }
        return min(lastPositionMs, durationMs)
    }
}
