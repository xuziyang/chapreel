import ChapReelCore
import Foundation

/// Supported LLM provider backends.
public enum LLMProviderKind: String, Codable, CaseIterable, Sendable {
    case openAICompatible = "openai_compatible"
    case ollama = "ollama"
    case anthropic = "anthropic"

    public var displayName: String {
        switch self {
        case .openAICompatible:
            return "OpenAI Compatible"
        case .ollama:
            return "Ollama (Local)"
        case .anthropic:
            return "Anthropic"
        }
    }

    public var defaultBaseURL: URL {
        switch self {
        case .openAICompatible:
            return URL(string: "https://api.openai.com/v1")!
        case .ollama:
            return URL(string: "http://127.0.0.1:11434/v1")!
        case .anthropic:
            return URL(string: "https://api.anthropic.com/v1")!
        }
    }

    public var defaultModelName: String {
        switch self {
        case .openAICompatible:
            return "gpt-4o-mini"
        case .ollama:
            return "qwen2.5:14b"
        case .anthropic:
            return "claude-sonnet-4-20250514"
        }
    }
}

/// Non-secret configuration for an LLM provider (API keys live in macOS Keychain).
public struct LLMConfiguration: Codable, Equatable, Sendable {
    public var kind: LLMProviderKind
    public var baseURL: URL
    public var modelName: String
    public var maxTokens: Int?

    public init(
        kind: LLMProviderKind,
        baseURL: URL,
        modelName: String,
        maxTokens: Int? = 4096
    ) {
        self.kind = kind
        self.baseURL = baseURL
        self.modelName = modelName
        self.maxTokens = maxTokens
    }

    public static let ollamaDefault = LLMConfiguration(
        kind: .ollama,
        baseURL: LLMProviderKind.ollama.defaultBaseURL,
        modelName: LLMProviderKind.ollama.defaultModelName,
        maxTokens: 4096
    )

    public static let openAIDefault = LLMConfiguration(
        kind: .openAICompatible,
        baseURL: LLMProviderKind.openAICompatible.defaultBaseURL,
        modelName: LLMProviderKind.openAICompatible.defaultModelName,
        maxTokens: 4096
    )

    public static let deepSeekDefault = LLMConfiguration(
        kind: .openAICompatible,
        baseURL: URL(string: "https://api.deepseek.com/v1")!,
        modelName: "deepseek-chat",
        maxTokens: 4096
    )

    public static let anthropicDefault = LLMConfiguration(
        kind: .anthropic,
        baseURL: LLMProviderKind.anthropic.defaultBaseURL,
        modelName: LLMProviderKind.anthropic.defaultModelName,
        maxTokens: 4096
    )

    /// Returns `true` when `baseURL` targets localhost, loopback, or a private LAN host.
    public var isLocalEndpoint: Bool {
        guard let host = baseURL.host?.lowercased() else {
            return kind == .ollama
        }
        if host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]" || host == "0.0.0.0" {
            return true
        }
        if host.hasSuffix(".local") {
            return true
        }
        if host.hasPrefix("127.") || host.hasPrefix("10.") || host.hasPrefix("192.168.") {
            return true
        }
        if host.hasPrefix("172.") {
            let parts = host.split(separator: ".")
            if parts.count >= 2, let second = Int(parts[1]), (16...31).contains(second) {
                return true
            }
        }
        return false
    }
}

/// Errors thrown by the LLM integration and video analysis pipeline.
public enum LLMError: Error, LocalizedError, Equatable, Sendable {
    case missingAPIKey(String)
    case invalidBaseURL(String)
    case invalidResponse
    case httpError(statusCode: Int, message: String)
    case decodingFailed(String)
    case emptyTranscript
    case privacyConsentRequired

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey(let providerName):
            return "API key is missing for \(providerName). Configure it in Settings > AI Model."
        case .invalidBaseURL(let urlString):
            return "Invalid LLM endpoint URL: \(urlString)"
        case .invalidResponse:
            return "The LLM endpoint returned an unexpected or empty response."
        case .httpError(let statusCode, let message):
            return "LLM request failed (HTTP \(statusCode)): \(message)"
        case .decodingFailed(let detail):
            return "Failed to parse structured JSON from LLM response: \(detail)"
        case .emptyTranscript:
            return "No subtitle cues are available to analyze."
        case .privacyConsentRequired:
            return "Explicit confirmation is required before sending subtitle text to a cloud LLM endpoint."
        }
    }
}

/// HTTP response container decoupled from `URLSession` for deterministic unit testing.
public struct HTTPResponseData: Sendable {
    public var statusCode: Int
    public var data: Data

    public init(statusCode: Int, data: Data) {
        self.statusCode = statusCode
        self.data = data
    }
}

/// Pluggable HTTP transport for LLM providers so network logic can be tested offline.
public protocol HTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> HTTPResponseData
    func lineStream(for request: URLRequest) async throws -> (Int, AsyncThrowingStream<String, Error>)
}

/// Default `URLSession`-backed HTTP transport.
public final class URLSessionHTTPTransport: HTTPTransport, @unchecked Sendable {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func data(for request: URLRequest) async throws -> HTTPResponseData {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LLMError.invalidResponse
        }
        return HTTPResponseData(statusCode: http.statusCode, data: data)
    }

    public func lineStream(for request: URLRequest) async throws -> (Int, AsyncThrowingStream<String, Error>) {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LLMError.invalidResponse
        }
        let statusCode = http.statusCode
        let stream = AsyncThrowingStream<String, Error> { continuation in
            let task = Task {
                do {
                    for try await line in bytes.lines {
                        continuation.yield(line)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
        return (statusCode, stream)
    }
}
