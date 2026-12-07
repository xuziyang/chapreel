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
        let response = try await transport.data(for: urlRequest)

        guard (200..<300).contains(response.statusCode) else {
            throw LLMError.httpError(
                statusCode: response.statusCode,
                message: Self.extractErrorMessage(from: response.data)
            )
        }

        let decoded: AnthropicResponse
        do {
            decoded = try JSONDecoder().decode(AnthropicResponse.self, from: response.data)
        } catch {
            throw LLMError.decodingFailed(error.localizedDescription)
        }

        let text = decoded.content
            .filter { $0.type == "text" }
            .compactMap(\.text)
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !text.isEmpty else {
            throw LLMError.invalidResponse
        }
        return text
    }

    public func streamComplete(_ request: LLMRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let urlRequest = try buildURLRequest(for: request, stream: true)
                    let (statusCode, lines) = try await transport.lineStream(for: urlRequest)

                    if !(200..<300).contains(statusCode) {
                        var errorLines: [String] = []
                        for try await line in lines {
                            errorLines.append(line)
                            if errorLines.count >= 16 { break }
                        }
                        let rawBody = errorLines.joined(separator: "\n")
                        throw LLMError.httpError(
                            statusCode: statusCode,
                            message: Self.extractErrorMessage(from: Data(rawBody.utf8))
                        )
                    }

                    let decoder = JSONDecoder()
                    for try await rawLine in lines {
                        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard line.hasPrefix("data:") else { continue }
                        let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                        guard let data = payload.data(using: .utf8),
                              let event = try? decoder.decode(AnthropicStreamEvent.self, from: data)
                        else {
                            continue
                        }
                        if event.type == "content_block_delta",
                           let deltaText = event.delta?.text,
                           !deltaText.isEmpty
                        {
                            continuation.yield(deltaText)
                        } else if event.type == "message_stop" {
                            break
                        }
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
    }

    internal static func endpointURL(from baseURL: URL) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            throw LLMError.invalidBaseURL(baseURL.absoluteString)
        }

        let trimmedPath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmedPath.isEmpty {
            components.path = "/v1/messages"
        } else if trimmedPath.hasSuffix("messages") {
            components.path = "/" + trimmedPath
        } else {
            components.path = "/" + trimmedPath + "/messages"
        }

        guard let url = components.url else {
            throw LLMError.invalidBaseURL(baseURL.absoluteString)
        }
        return url
    }

    private func buildURLRequest(for request: LLMRequest, stream: Bool) throws -> URLRequest {
        guard let apiKey, !apiKey.isEmpty else {
            throw LLMError.missingAPIKey(displayName)
        }

        let url = try Self.endpointURL(from: configuration.baseURL)
        var urlRequest = URLRequest(url: url, timeoutInterval: timeoutInterval)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        urlRequest.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")

        let resolvedModel = request.model.isEmpty ? configuration.modelName : request.model
        let resolvedMaxTokens = request.maxTokens ?? configuration.maxTokens ?? 4096

        let payload = AnthropicRequestPayload(
            model: resolvedModel,
            max_tokens: resolvedMaxTokens,
            temperature: request.temperature,
            system: request.systemPrompt,
            messages: [AnthropicMessage(role: "user", content: request.userPrompt)],
            stream: stream ? true : nil
        )
        urlRequest.httpBody = try JSONEncoder().encode(payload)
        return urlRequest
    }

    private static func extractErrorMessage(from data: Data) -> String {
        if let err = try? JSONDecoder().decode(AnthropicErrorEnvelope.self, from: data),
           let msg = err.error?.message,
           !msg.isEmpty
        {
            return msg
        }
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? "Unknown Anthropic API error" : String(text.prefix(400))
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

private struct AnthropicMessage: Encodable {
    let role: String
    let content: String
}

private struct AnthropicResponse: Decodable {
    struct Block: Decodable {
        let type: String
        let text: String?
    }

    let content: [Block]
}

private struct AnthropicStreamEvent: Decodable {
    struct Delta: Decodable {
        let type: String?
        let text: String?
    }

    let type: String
    let delta: Delta?
}

private struct AnthropicErrorEnvelope: Decodable {
    struct Detail: Decodable {
        let message: String?
    }

    let error: Detail?
}
