import ChapReelCore
import Foundation

/// Supported LLM provider backends.
public enum LLMProviderKind: String, Codable, CaseIterable, Sendable {
    case openAICompatible = "openai_compatible", ollama = "ollama", anthropic = "anthropic"

    public var displayName: String {
        switch self { case .openAICompatible: "OpenAI Compatible"; case .ollama: "Ollama (Local)"; case .anthropic: "Anthropic" }
    }
    public var defaultBaseURL: URL {
        switch self {
        case .openAICompatible: URL(string: "https://api.openai.com/v1")!
        case .ollama: URL(string: "http://127.0.0.1:11434/v1")!
        case .anthropic: URL(string: "https://api.anthropic.com/v1")!
        }
    }
    public var defaultModelName: String {
        switch self { case .openAICompatible: "gpt-4o-mini"; case .ollama: "qwen2.5:14b"; case .anthropic: "claude-sonnet-4-20250514" }
    }
}

/// Non-secret configuration for an LLM provider (API keys live in a user-only 0600 local secrets file).
public struct LLMConfiguration: Codable, Equatable, Sendable {
    public var kind: LLMProviderKind; public var baseURL: URL; public var modelName: String; public var maxTokens: Int?
    /// Model context window in tokens. When set, chapter chunking scales up so most videos fit a single LLM call.
    public var contextWindowTokens: Int?
    /// OpenAI-compatible `reasoning_effort` pass-through ("none"/"low"/"medium"/"high"). `nil` lets the endpoint use its default.
    /// Reasoning models can otherwise spend the entire `max_tokens` budget on hidden reasoning and return no content.
    public var reasoningEffort: String?

    public init(kind: LLMProviderKind, baseURL: URL, modelName: String, maxTokens: Int? = 4096, contextWindowTokens: Int? = nil, reasoningEffort: String? = nil) {
        self.kind = kind; self.baseURL = baseURL; self.modelName = modelName; self.maxTokens = maxTokens; self.contextWindowTokens = contextWindowTokens; self.reasoningEffort = reasoningEffort
    }

    public static let ollamaDefault = LLMConfiguration(kind: .ollama, baseURL: LLMProviderKind.ollama.defaultBaseURL, modelName: LLMProviderKind.ollama.defaultModelName)
    public static let openAIDefault = LLMConfiguration(kind: .openAICompatible, baseURL: LLMProviderKind.openAICompatible.defaultBaseURL, modelName: LLMProviderKind.openAICompatible.defaultModelName)
    public static let deepSeekDefault = LLMConfiguration(kind: .openAICompatible, baseURL: URL(string: "https://api.deepseek.com/v1")!, modelName: "deepseek-chat")
    public static let anthropicDefault = LLMConfiguration(kind: .anthropic, baseURL: LLMProviderKind.anthropic.defaultBaseURL, modelName: LLMProviderKind.anthropic.defaultModelName)

    /// Returns `true` strictly when `baseURL` targets localhost, loopback, `.local`, or RFC1918 IPv4.
    public var isLocalEndpoint: Bool {
        guard let rawHost = baseURL.host?.lowercased(), !rawHost.isEmpty else { return kind == .ollama }
        let host = (rawHost.hasPrefix("[") && rawHost.hasSuffix("]")) ? String(rawHost.dropFirst().dropLast()) : rawHost
        if host == "localhost" || host == "::1" || host == "0.0.0.0" || (host.hasSuffix(".local") && host.count > 6) { return true }
        let octets = host.split(separator: ".", omittingEmptySubsequences: false).compactMap { p -> Int? in
            guard !p.isEmpty, p.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }), let v = Int(p), (0...255).contains(v) else { return nil }
            return v
        }
        guard octets.count == 4 else { return false }
        return octets[0] == 127 || octets[0] == 10 || (octets[0] == 192 && octets[1] == 168) || (octets[0] == 172 && (16...31).contains(octets[1]))
    }
}

/// Errors thrown by the LLM integration and video analysis pipeline.
public enum LLMError: Error, LocalizedError, Equatable, Sendable {
    case missingAPIKey(String), invalidBaseURL(String), invalidResponse, httpError(statusCode: Int, message: String)
    case decodingFailed(String), emptyTranscript, noChapters, emptyQuestion, privacyConsentRequired
    case reasoningBudgetExhausted

    /// Heuristic detecting gateways (e.g. OpenCode Go) that report a reasoning model spending the
    /// whole `max_tokens` budget on hidden reasoning via an HTTP error with a plain-text message
    /// ("an empty reply … the whole output spent on reasoning … raise max_tokens") instead of a
    /// 200 response with `finish_reason = "length"`. Callers use it to escalate the budget on retry.
    public static func messageIndicatesBudgetExhaustion(_ message: String) -> Bool {
        let m = message.lowercased()
        let mentionsTokenBudget = m.contains("max_tokens") || m.contains("max tokens")
            || (m.contains("limit") && m.contains("token"))
        guard mentionsTokenBudget else { return false }
        return m.contains("reasoning") || m.contains("thought") || m.contains("empty") || m.contains("nothing")
    }

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey(let name): "API key is missing for \(name). Configure it in Settings > AI Model."
        case .invalidBaseURL(let url): "Invalid LLM endpoint URL: \(url)"
        case .invalidResponse: "The LLM endpoint returned an unexpected or empty response."
        case .httpError(let code, let msg): "LLM request failed (HTTP \(code)): \(msg)"
        case .decodingFailed(let detail): "Failed to parse structured JSON from LLM response: \(detail)"
        case .emptyTranscript: "No subtitle cues are available to analyze."
        case .noChapters: "No chapters are available to summarize."
        case .emptyQuestion: "Question text is empty."
        case .privacyConsentRequired: "Explicit confirmation is required before sending subtitle text to a cloud LLM endpoint."
        case .reasoningBudgetExhausted: "The model spent the entire max_tokens budget on reasoning before producing any content. Increase max_tokens or set a lower reasoning effort (or turn it off) in Settings > AI Model."
        }
    }
}

/// HTTP response container decoupled from `URLSession` for deterministic unit testing.
public struct HTTPResponseData: Sendable {
    public var statusCode: Int; public var data: Data
    public init(statusCode: Int, data: Data) { self.statusCode = statusCode; self.data = data }
}

/// Pluggable HTTP transport for LLM providers so network logic can be tested offline.
public protocol HTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> HTTPResponseData
    func lineStream(for request: URLRequest) async throws -> (Int, AsyncThrowingStream<String, Error>)
}

/// Default `URLSession`-backed HTTP transport.
public final class URLSessionHTTPTransport: HTTPTransport, @unchecked Sendable {
    private let session: URLSession
    public init(session: URLSession = .shared) { self.session = session }

    public func data(for request: URLRequest) async throws -> HTTPResponseData {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw LLMError.invalidResponse }
        return HTTPResponseData(statusCode: http.statusCode, data: data)
    }

    public func lineStream(for request: URLRequest) async throws -> (Int, AsyncThrowingStream<String, Error>) {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw LLMError.invalidResponse }
        let stream = AsyncThrowingStream<String, Error> { continuation in
            let task = Task {
                do { for try await line in bytes.lines { continuation.yield(line) }; continuation.finish() }
                catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return (http.statusCode, stream)
    }
}
