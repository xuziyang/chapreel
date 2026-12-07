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
        let response = try await transport.data(for: urlRequest)

        guard (200..<300).contains(response.statusCode) else {
            throw LLMError.httpError(
                statusCode: response.statusCode,
                message: Self.extractErrorMessage(from: response.data)
            )
        }

        let decoded: ChatCompletionResponse
        do {
            decoded = try JSONDecoder().decode(ChatCompletionResponse.self, from: response.data)
        } catch {
            throw LLMError.decodingFailed(error.localizedDescription)
        }

        guard let text = decoded.choices.first?.message.textContent?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty
        else {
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
                        let message = Self.extractErrorMessage(from: Data(rawBody.utf8))
                        throw LLMError.httpError(statusCode: statusCode, message: message)
                    }

                    let decoder = JSONDecoder()
                    for try await rawLine in lines {
                        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard line.hasPrefix("data:") else { continue }
                        let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                        if payload == "[DONE]" {
                            break
                        }
                        guard let data = payload.data(using: .utf8),
                              let chunk = try? decoder.decode(ChatCompletionChunk.self, from: data),
                              let delta = chunk.choices.first?.delta.content,
                              !delta.isEmpty
                        else {
                            continue
                        }
                        continuation.yield(delta)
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
            components.path = "/v1/chat/completions"
        } else if trimmedPath.hasSuffix("chat/completions") {
            components.path = "/" + trimmedPath
        } else {
            components.path = "/" + trimmedPath + "/chat/completions"
        }

        guard let url = components.url else {
            throw LLMError.invalidBaseURL(baseURL.absoluteString)
        }
        return url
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

        let resolvedModel = request.model.isEmpty ? configuration.modelName : request.model
        let resolvedMaxTokens = request.maxTokens ?? configuration.maxTokens
        let responseFormat = request.responseJSONObject ? ResponseFormat(type: "json_object") : nil

        let payload = ChatCompletionPayload(
            model: resolvedModel,
            messages: messages,
            temperature: request.temperature,
            max_tokens: resolvedMaxTokens,
            stream: stream ? true : nil,
            response_format: responseFormat
        )
        urlRequest.httpBody = try JSONEncoder().encode(payload)
        return urlRequest
    }

    private static func extractErrorMessage(from data: Data) -> String {
        if let errorResponse = try? JSONDecoder().decode(APIErrorEnvelope.self, from: data),
           let msg = errorResponse.error?.message,
           !msg.isEmpty
        {
            return msg
        }
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? "Unknown server error" : String(text.prefix(400))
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

private struct ChatMessage: Encodable {
    let role: String
    let content: String
}

private struct ResponseFormat: Encodable {
    let type: String
}

private struct ChatCompletionResponse: Decodable {
    struct Choice: Decodable {
        struct Message: Decodable {
            let content: MessageContent?

            var textContent: String? {
                switch content {
                case .string(let s):
                    return s
                case .parts(let parts):
                    return parts.compactMap(\.text).joined()
                case .none:
                    return nil
                }
            }
        }

        let message: Message
    }

    enum MessageContent: Decodable {
        case string(String)
        case parts([Part])

        struct Part: Decodable {
            let text: String?
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let text = try? container.decode(String.self) {
                self = .string(text)
                return
            }
            if let parts = try? container.decode([Part].self) {
                self = .parts(parts)
                return
            }
            throw DecodingError.typeMismatch(
                MessageContent.self,
                .init(codingPath: decoder.codingPath, debugDescription: "Expected String or [Part]")
            )
        }
    }

    let choices: [Choice]
}

private struct ChatCompletionChunk: Decodable {
    struct Choice: Decodable {
        struct Delta: Decodable {
            let content: String?
        }

        let delta: Delta
    }

    let choices: [Choice]
}

private struct APIErrorEnvelope: Decodable {
    struct Detail: Decodable {
        let message: String?
    }

    let error: Detail?
}
