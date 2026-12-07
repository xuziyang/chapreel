@testable import ChapReelAI
import ChapReelCore
import Foundation
import Testing

private actor MockHTTPTransport: HTTPTransport {
    struct RecordedRequest: Sendable {
        let url: URL?
        let headers: [String: String]
        let bodyString: String?
    }

    private(set) var requests: [RecordedRequest] = []
    private var nextResponses: [Result<HTTPResponseData, Error>] = []
    private var streamLinesQueue: [(Int, [String])] = []

    func enqueueDataResponse(statusCode: Int, jsonObject: Any) throws {
        let data = try JSONSerialization.data(withJSONObject: jsonObject)
        nextResponses.append(.success(HTTPResponseData(statusCode: statusCode, data: data)))
    }

    func enqueueStreamLines(statusCode: Int, lines: [String]) {
        streamLinesQueue.append((statusCode, lines))
    }

    func data(for request: URLRequest) async throws -> HTTPResponseData {
        let bodyString = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
        requests.append(
            RecordedRequest(
                url: request.url,
                headers: request.allHTTPHeaderFields ?? [:],
                bodyString: bodyString
            )
        )
        guard !nextResponses.isEmpty else {
            throw LLMError.invalidResponse
        }
        return try nextResponses.removeFirst().get()
    }

    func lineStream(for request: URLRequest) async throws -> (Int, AsyncThrowingStream<String, Error>) {
        let bodyString = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
        requests.append(
            RecordedRequest(
                url: request.url,
                headers: request.allHTTPHeaderFields ?? [:],
                bodyString: bodyString
            )
        )
        let entry = streamLinesQueue.isEmpty ? (200, []) : streamLinesQueue.removeFirst()
        let lines = entry.1
        let stream = AsyncThrowingStream<String, Error> { continuation in
            for line in lines {
                continuation.yield(line)
            }
            continuation.finish()
        }
        return (entry.0, stream)
    }
}

@Suite("LLM Providers & SecretStore")
struct LLMProvidersTests {
    @Test("OpenAICompatibleProvider builds headers, handles local Ollama without key, and parses completions")
    func openAIAndOllamaRequests() async throws {
        let transport = MockHTTPTransport()
        try await transport.enqueueDataResponse(
            statusCode: 200,
            jsonObject: [
                "choices": [
                    ["message": ["content": "{\"ok\":true}"]]
                ]
            ]
        )

        let ollamaProvider = OpenAICompatibleProvider(
            configuration: .ollamaDefault,
            apiKey: nil,
            transport: transport
        )

        let result = try await ollamaProvider.complete(
            LLMRequest(
                systemPrompt: "Respond JSON",
                userPrompt: "Test",
                model: "qwen2.5:14b",
                responseJSONObject: true
            )
        )
        #expect(result == "{\"ok\":true}")

        let recorded = await transport.requests
        #expect(recorded.count == 1)
        #expect(recorded[0].url?.absoluteString == "http://127.0.0.1:11434/v1/chat/completions")
        #expect(recorded[0].headers["Authorization"] == nil)

        // Cloud endpoint without API key must throw missingAPIKey.
        let cloudWithoutKey = OpenAICompatibleProvider(
            configuration: .openAIDefault,
            apiKey: "",
            transport: transport
        )
        await #expect(throws: LLMError.missingAPIKey("OpenAI Compatible")) {
            _ = try await cloudWithoutKey.complete(
                LLMRequest(userPrompt: "Hi", model: "gpt-4o-mini")
            )
        }
    }

    @Test("OpenAICompatibleProvider streams SSE deltas and parses API error envelopes")
    func openAISSEAndErrorHandling() async throws {
        let transport = MockHTTPTransport()
        await transport.enqueueStreamLines(
            statusCode: 200,
            lines: [
                "data: {\"choices\":[{\"delta\":{\"content\":\"Hello \"}}]}",
                "data: {\"choices\":[{\"delta\":{\"content\":\"ChapReel\"}}]}",
                "data: [DONE]"
            ]
        )

        let provider = OpenAICompatibleProvider(
            configuration: .openAIDefault,
            apiKey: "sk-test-123",
            transport: transport
        )

        var chunks: [String] = []
        for try await delta in provider.streamComplete(LLMRequest(userPrompt: "Say hi", model: "gpt-4o-mini")) {
            chunks.append(delta)
        }
        #expect(chunks.joined() == "Hello ChapReel")

        try await transport.enqueueDataResponse(
            statusCode: 401,
            jsonObject: ["error": ["message": "Incorrect API key provided"]]
        )
        await #expect(throws: LLMError.httpError(statusCode: 401, message: "Incorrect API key provided")) {
            _ = try await provider.complete(LLMRequest(userPrompt: "Test", model: "gpt-4o-mini"))
        }
    }

    @Test("AnthropicProvider sends required headers and joins text content blocks")
    func anthropicCompletionAndFactory() async throws {
        let transport = MockHTTPTransport()
        try await transport.enqueueDataResponse(
            statusCode: 200,
            jsonObject: [
                "content": [
                    ["type": "text", "text": "Part 1 "],
                    ["type": "text", "text": "Part 2"]
                ]
            ]
        )

        let secretStore = InMemorySecretStore()
        try await secretStore.saveSecret(
            "sk-ant-secret",
            forAccount: KeychainSecretStore.accountName(for: .anthropic)
        )

        let provider = try await LLMProviderFactory.makeProvider(
            configuration: .anthropicDefault,
            secretStore: secretStore,
            transport: transport
        )
        let output = try await provider.complete(
            LLMRequest(
                systemPrompt: "Be concise",
                userPrompt: "Summarize",
                model: LLMProviderKind.anthropic.defaultModelName
            )
        )
        #expect(output == "Part 1 Part 2")

        let recorded = await transport.requests
        #expect(recorded.count == 1)
        #expect(recorded[0].url?.absoluteString == "https://api.anthropic.com/v1/messages")
        #expect(recorded[0].headers["x-api-key"] == "sk-ant-secret")
        #expect(recorded[0].headers["anthropic-version"] == "2023-06-01")
    }
}
