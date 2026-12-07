import Foundation

/// Runtime availability and model cache inspection for local ASR execution.
public struct ASRRuntimeStatus: Equatable, Sendable {
    public var whisperKitCLIPath: String?
    public var whisperCppPath: String?
    public var ffmpegPath: String?
    public var recommendedPreset: ASRModelPreset
    public var cacheDirectory: URL
    public var cacheSizeBytes: Int64

    public var isWhisperKitAvailable: Bool {
        whisperKitCLIPath != nil
    }

    public init(
        whisperKitCLIPath: String?,
        whisperCppPath: String?,
        ffmpegPath: String?,
        recommendedPreset: ASRModelPreset,
        cacheDirectory: URL,
        cacheSizeBytes: Int64
    ) {
        self.whisperKitCLIPath = whisperKitCLIPath
        self.whisperCppPath = whisperCppPath
        self.ffmpegPath = ffmpegPath
        self.recommendedPreset = recommendedPreset
        self.cacheDirectory = cacheDirectory
        self.cacheSizeBytes = cacheSizeBytes
    }
}

/// Discovers installed Whisper / FFmpeg CLI runtimes and manages cached local WhisperKit models.
public final class ASRModelManager: Sendable {
    public let cacheDirectory: URL
    private let explicitWhisperKitPath: String?
    private let explicitWhisperCppPath: String?
    private let explicitFFmpegPath: String?

    public init(
        cacheDirectory: URL? = nil,
        whisperKitCLIPath: String? = nil,
        whisperCppPath: String? = nil,
        ffmpegPath: String? = nil
    ) {
        if let cacheDirectory {
            self.cacheDirectory = cacheDirectory
        } else {
            let appSupport = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first!
            self.cacheDirectory = appSupport
                .appendingPathComponent("ChapReel", isDirectory: true)
                .appendingPathComponent("Models", isDirectory: true)
                .appendingPathComponent("WhisperKit", isDirectory: true)
        }
        self.explicitWhisperKitPath = whisperKitCLIPath
        self.explicitWhisperCppPath = whisperCppPath
        self.explicitFFmpegPath = ffmpegPath
    }

    public func detectRuntimes() -> ASRRuntimeStatus {
        let whisperKit = locateExecutable(
            explicit: explicitWhisperKitPath,
            candidates: [
                "/opt/homebrew/bin/whisperkit-cli",
                "/usr/local/bin/whisperkit-cli"
            ]
        )
        let whisperCpp = locateExecutable(
            explicit: explicitWhisperCppPath,
            candidates: [
                "/opt/homebrew/bin/whisper-cli",
                "/usr/local/bin/whisper-cli",
                "/opt/homebrew/bin/whisper-cpp"
            ]
        )
        let ffmpeg = FFmpegAudioExtractor.locateFFmpeg(explicitPath: explicitFFmpegPath)
        let recommended = ASRModelPreset.recommended(
            forPhysicalMemoryBytes: ProcessInfo.processInfo.physicalMemory
        )
        let cacheBytes = computeDirectorySize(cacheDirectory)

        return ASRRuntimeStatus(
            whisperKitCLIPath: whisperKit,
            whisperCppPath: whisperCpp,
            ffmpegPath: ffmpeg,
            recommendedPreset: recommended,
            cacheDirectory: cacheDirectory,
            cacheSizeBytes: cacheBytes
        )
    }

    public func clearModelCache() throws {
        guard FileManager.default.fileExists(atPath: cacheDirectory.path) else {
            return
        }
        try FileManager.default.removeItem(at: cacheDirectory)
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
    }

    private func locateExecutable(explicit: String?, candidates: [String]) -> String? {
        if let explicit, FileManager.default.isExecutableFile(atPath: explicit) {
            return explicit
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func computeDirectorySize(_ directory: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else {
                continue
            }
            total += Int64(size)
        }
        return total
    }
}
