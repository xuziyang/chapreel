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
        case .tiny: return "Tiny (极速)"
        case .base: return "Base (轻量)"
        case .small: return "Small (均衡)"
        case .largeV3Turbo: return "Large v3 Turbo (高精度)"
        }
    }

    public var whisperKitModelName: String {
        switch self {
        case .tiny: return "openai_whisper-tiny"
        case .base: return "openai_whisper-base"
        case .small: return "openai_whisper-small"
        case .largeV3Turbo: return "openai_whisper-large-v3_turbo"
        }
    }

    /// Model identifier without the `openai_` prefix for newer `whisperkit-cli` releases.
    public var whisperKitBaseModelName: String {
        let full = whisperKitModelName
        return full.hasPrefix("openai_") ? String(full.dropFirst(7)) : full
    }

    public static func recommended(forPhysicalMemoryBytes bytes: UInt64) -> ASRModelPreset {
        let gib: UInt64 = 1024 * 1024 * 1024
        if bytes <= 8 * gib { return .base }
        if bytes <= 16 * gib { return .small }
        return .largeV3Turbo
    }
}

/// Errors thrown by local ASR backends and pipelines.
public enum ASRError: LocalizedError, Equatable, Sendable {
    case runtimeNotFound(String)
    case modelNotFound(String)
    case processFailed(Int32, String)
    case invalidOutput(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .runtimeNotFound(let detail): return detail
        case .modelNotFound(let detail): return "WhisperKit 模型不可用：\(detail)"
        case .processFailed(let exitCode, let output):
            let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = trimmed.isEmpty ? "无输出" : String(trimmed.suffix(400))
            return "语音识别进程失败（退出码 \(exitCode)）：\(detail)"
        case .invalidOutput(let detail): return "语音识别输出无效：\(detail)"
        case .cancelled: return "语音识别已取消。"
        }
    }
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
