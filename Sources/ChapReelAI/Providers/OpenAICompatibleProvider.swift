import ChapReelCore
import Foundation

/// Provider implementing OpenAI Chat Completions API (also compatible with Ollama `/v1` and DeepSeek).
public final class OpenAICompatibleProvider: LLMProvider, Sendable {
    public let id: String
    public let displayName: String

    private let configuration: LLMConfiguration
    private let apiKey: String?
    private let transport: any HTTPTransport
    private let timeoutInterval: TimeInterval

    public init(
        configuration: LLMConfiguration,
        apiKey: String? = nil,
        transport: any HTTPTransport = URLSessionHTTPTransport(),
        timeoutInterval: TimeInterval = 120
    ) {
        self.configuration = configuration
        self.apiKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.transport = transport
        self.timeoutInterval = timeoutInterval
        self.id = configuration.kind.rawValue
        self.displayName = configuration.kind.displayName
    }

    public func complete(_ request: LLMRequest) async throws -> String {
        let urlRequest = try buildURLRequest(for: request, stream: false)
        let decoded = try await HTTPProviderSupport.performJSONRequest(
            ChatCompletionResponse.self,
            urlRequest: urlRequest,
            transport: transport,
            errorFallback: "Unknown server error",
            includeBodyOnDecodeError: true
        )
        guard let text = decoded.choices.first?.message.textContent?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty
        else {
            throw LLMError.invalidResponse
        }
        return text
    }

    public func streamComplete(_ request: LLMRequest) -> AsyncThrowingStream<String, Error> {
        HTTPProviderSupport.streamSSE(
            buildRequest: { try self.buildURLRequest(for: request, stream: true) },
            transport: transport,
            errorFallback: "Unknown server error"
        ) { payload, decoder, continuation in
            if payload == "[DONE]" { return true }
            if let data = payload.data(using: .utf8),
               let chunk = try? decoder.decode(ChatCompletionChunk.self, from: data),
               let delta = chunk.choices.first?.delta.content, !delta.isEmpty {
                continuation.yield(delta)
            }
            return false
        }
    }

    internal static func endpointURL(from baseURL: URL) throws -> URL {
        try HTTPProviderSupport.endpointURL(from: baseURL, defaultPath: "/v1/chat/completions", suffix: "chat/completions")
    }

    private func buildURLRequest(for request: LLMRequest, stream: Bool) throws -> URLRequest {
        if !configuration.isLocalEndpoint, (apiKey == nil || apiKey?.isEmpty == true) {
            throw LLMError.missingAPIKey(displayName)
        }
        let url = try Self.endpointURL(from: configuration.baseURL)
        var urlRequest = URLRequest(url: url, timeoutInterval: timeoutInterval)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey, !apiKey.isEmpty {
            urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        var messages: [ChatMessage] = []
        if let system = request.systemPrompt, !system.isEmpty {
            messages.append(ChatMessage(role: "system", content: system))
        }
        messages.append(ChatMessage(role: "user", content: request.userPrompt))

        let payload = ChatCompletionPayload(
            model: request.model.isEmpty ? configuration.modelName : request.model,
            messages: messages,
            temperature: request.temperature,
            max_tokens: request.maxTokens ?? configuration.maxTokens,
            stream: stream ? true : nil,
            response_format: request.responseJSONObject ? ResponseFormat(type: "json_object") : nil
        )
        urlRequest.httpBody = try JSONEncoder().encode(payload)
        return urlRequest
    }
}

private struct ChatCompletionPayload: Encodable {
    let model: String
    let messages: [ChatMessage]
    let temperature: Double
    let max_tokens: Int?
    let stream: Bool?
    let response_format: ResponseFormat?
}

private struct ChatMessage: Encodable { let role: String; let content: String }
private struct ResponseFormat: Encodable { let type: String }

private struct ChatCompletionResponse: Decodable {
    struct Choice: Decodable {
        struct Message: Decodable {
            let content: MessageContent?
            let reasoningContent: String?
            enum CodingKeys: String, CodingKey { case content; case reasoningContent = "reasoning_content" }

            var textContent: String? {
                let text: String? = switch content {
                case .string(let s): s
                case .parts(let parts): parts.compactMap(\.text).joined()
                case .none: nil
                }
                if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
                return reasoningContent
            }
        }
        let message: Message
    }

    enum MessageContent: Decodable {
        case string(String)
        case parts([Part])
        struct Part: Decodable { let text: String? }

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let text = try? container.decode(String.self) { self = .string(text); return }
            if let parts = try? container.decode([Part].self) { self = .parts(parts); return }
            throw DecodingError.typeMismatch(MessageContent.self, .init(codingPath: decoder.codingPath, debugDescription: "Expected String or [Part]"))
        }
    }
    let choices: [Choice]
}

private struct ChatCompletionChunk: Decodable {
    struct Choice: Decodable {
        struct Delta: Decodable { let content: String? }
        let delta: Delta
    }
    let choices: [Choice]
}
