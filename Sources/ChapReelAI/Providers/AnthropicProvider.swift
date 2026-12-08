import ChapReelCore
import Foundation

/// Provider implementing the Anthropic Messages API (`/v1/messages`).
public final class AnthropicProvider: LLMProvider, Sendable {
    public let id: String = LLMProviderKind.anthropic.rawValue
    public let displayName: String = LLMProviderKind.anthropic.displayName
    private static let apiVersion = "2023-06-01"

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
    }

    public func complete(_ request: LLMRequest) async throws -> String {
        let urlRequest = try buildURLRequest(for: request, stream: false)
        let decoded = try await HTTPProviderSupport.performJSONRequest(
            AnthropicResponse.self,
            urlRequest: urlRequest,
            transport: transport,
            errorFallback: "Unknown Anthropic API error"
        )
        let text = decoded.content
            .filter { $0.type == "text" }
            .compactMap(\.text)
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw LLMError.invalidResponse }
        return text
    }

    public func streamComplete(_ request: LLMRequest) -> AsyncThrowingStream<String, Error> {
        HTTPProviderSupport.streamSSE(
            buildRequest: { try self.buildURLRequest(for: request, stream: true) },
            transport: transport,
            errorFallback: "Unknown Anthropic API error"
        ) { payload, decoder, continuation in
            guard let data = payload.data(using: .utf8),
                  let event = try? decoder.decode(AnthropicStreamEvent.self, from: data)
            else { return false }
            if event.type == "content_block_delta", let deltaText = event.delta?.text, !deltaText.isEmpty {
                continuation.yield(deltaText)
            } else if event.type == "message_stop" {
                return true
            }
            return false
        }
    }

    internal static func endpointURL(from baseURL: URL) throws -> URL {
        try HTTPProviderSupport.endpointURL(from: baseURL, defaultPath: "/v1/messages", suffix: "messages")
    }

    private func buildURLRequest(for request: LLMRequest, stream: Bool) throws -> URLRequest {
        guard let apiKey, !apiKey.isEmpty else { throw LLMError.missingAPIKey(displayName) }
        let url = try Self.endpointURL(from: configuration.baseURL)
        var urlRequest = URLRequest(url: url, timeoutInterval: timeoutInterval)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        urlRequest.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")

        let resolvedMaxTokens = [request.maxTokens, configuration.maxTokens].compactMap { $0 }.first(where: { $0 > 0 }) ?? 4096
        let payload = AnthropicRequestPayload(
            model: request.model.isEmpty ? configuration.modelName : request.model,
            max_tokens: resolvedMaxTokens,
            temperature: request.temperature,
            system: request.systemPrompt,
            messages: [AnthropicMessage(role: "user", content: request.userPrompt)],
            stream: stream ? true : nil
        )
        urlRequest.httpBody = try JSONEncoder().encode(payload)
        return urlRequest
    }
}

private struct AnthropicRequestPayload: Encodable {
    let model: String
    let max_tokens: Int
    let temperature: Double
    let system: String?
    let messages: [AnthropicMessage]
    let stream: Bool?
}

private struct AnthropicMessage: Encodable { let role: String; let content: String }
private struct AnthropicResponse: Decodable {
    struct Block: Decodable { let type: String; let text: String? }
    let content: [Block]
}
private struct AnthropicStreamEvent: Decodable {
    struct Delta: Decodable { let type: String?; let text: String? }
    let type: String
    let delta: Delta?
}
