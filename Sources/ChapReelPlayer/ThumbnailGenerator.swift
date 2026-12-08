import AppKit
import AVFoundation
import ChapReelCore
import Foundation

/// Abstraction over video thumbnail extraction so the library can be tested offline.
public protocol ThumbnailGenerating: Sendable {
    func generateThumbnail(forVideoId videoId: UUID, videoURL: URL, durationMs: Int64) async throws -> String?
}

/// AVFoundation-backed thumbnail generator that writes JPEG cover frames to disk.
public struct VideoThumbnailGenerator: ThumbnailGenerating {
    private let outputDirectory: URL

    public init(outputDirectory: URL) {
        self.outputDirectory = outputDirectory
    }

    public func generateThumbnail(forVideoId videoId: UUID, videoURL: URL, durationMs: Int64) async throws -> String? {
        let asset = AVURLAsset(url: videoURL)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 270)
        generator.requestedTimeToleranceBefore = .positiveInfinity
        generator.requestedTimeToleranceAfter = .positiveInfinity

        let durationSeconds: Double = durationMs > 0
            ? Double(durationMs) / 1_000
            : CMTimeGetSeconds(try await asset.load(.duration))

        let capture = Self.captureSeconds(for: durationSeconds)

        let (image, _) = try await generator.image(at: CMTime(seconds: capture, preferredTimescale: 600))
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let targetURL = outputDirectory.appendingPathComponent("\(videoId.uuidString).jpg")
        guard let data = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.82]) else {
            AppLog.library.warning("Failed to encode JPEG thumbnail for video \(videoId.uuidString)")
            return nil
        }
        try data.write(to: targetURL, options: .atomic)
        AppLog.library.debug("Generated thumbnail for video \(videoId.uuidString) at \(String(format: "%.2f", capture))s")
        return targetURL.path
    }

    static func captureSeconds(for durationSeconds: Double) -> Double {
        if durationSeconds.isFinite && durationSeconds > 1.0 {
            return min(max(durationSeconds * 0.1, 1.0), durationSeconds - 0.5)
        } else if durationSeconds.isFinite && durationSeconds > 0 {
            return max(0, durationSeconds * 0.25)
        }
        return 0
    }
}
