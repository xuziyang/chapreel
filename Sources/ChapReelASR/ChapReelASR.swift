import ChapReelCore
import Foundation

/// Supported local Whisper model size presets.
public enum ASRModelPreset: String, Codable, CaseIterable, Sendable {
    case tiny = "tiny"
    case base = "base"
    case small = "small"
    case largeV3Turbo = "large-v3-turbo"

    public var displayName: String {
        switch self {
        case .tiny:
            return "Tiny (极速)"
        case .base:
            return "Base (轻量)"
        case .small:
            return "Small (均衡)"
        case .largeV3Turbo:
            return "Large v3 Turbo (高精度)"
        }
    }

    /// Model identifier recognized by `whisperkit-cli --model`.
    public var whisperKitModelName: String {
        switch self {
        case .tiny:
            return "openai_whisper-tiny"
        case .base:
            return "openai_whisper-base"
        case .small:
            return "openai_whisper-small"
        case .largeV3Turbo:
            return "openai_whisper-large-v3_turbo"
        }
    }

    /// Approximate peak memory footprint in megabytes during transcription.
    public var approximateMemoryMB: Int {
        switch self {
        case .tiny: return 250
        case .base: return 400
        case .small: return 900
        case .largeV3Turbo: return 2_200
        }
    }

    /// Recommends a balanced preset based on host physical RAM.
    public static func recommended(forPhysicalMemoryBytes bytes: UInt64) -> ASRModelPreset {
        let gib: UInt64 = 1024 * 1024 * 1024
        if bytes <= 8 * gib {
            return .base
        } else if bytes <= 16 * gib {
            return .small
        } else {
            return .largeV3Turbo
        }
    }
}

/// Supported local speech recognition backends.
public enum ASREngineKind: String, Codable, CaseIterable, Sendable {
    case whisperKitCLI = "whisperkit_cli"
    case whisperCpp = "whisper_cpp"

    public var displayName: String {
        switch self {
        case .whisperKitCLI:
            return "WhisperKit (Apple Neural Engine)"
        case .whisperCpp:
            return "whisper.cpp (Metal / GGML)"
        }
    }
}

/// Errors thrown by local ASR backends and pipelines.
public enum ASRError: Error, Equatable, Sendable {
    case runtimeNotFound(String)
    case modelNotFound(String)
    case processFailed(Int32, String)
    case invalidOutput(String)
    case cancelled
}

/// Options controlling local speech-to-text transcription.
public struct ASROptions: Codable, Equatable, Sendable {
    public var modelPreset: ASRModelPreset
    public var languageHint: String?

    public init(modelPreset: ASRModelPreset = .small, languageHint: String? = nil) {
        self.modelPreset = modelPreset
        self.languageHint = languageHint
    }
}
