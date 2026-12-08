@testable import ChapReelAI
import ChapReelCore
import Foundation
import Testing

private actor MockHTTPTransport: HTTPTransport {
    struct RecordedRequest: Sendable {
        let url: URL?
        let headers: [String: String]
        let bodyString: String?
        let timeoutInterval: TimeInterval?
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

    private func record(_ request: URLRequest) -> RecordedRequest {
        RecordedRequest(
            url: request.url,
            headers: request.allHTTPHeaderFields ?? [:],
            bodyString: request.httpBody.flatMap { String(data: $0, encoding: .utf8) },
            timeoutInterval: request.timeoutInterval
        )
    }

    func data(for request: URLRequest) async throws -> HTTPResponseData {
        let bodyString = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
        requests.append(
            RecordedRequest(
                url: request.url,
                headers: request.allHTTPHeaderFields ?? [:],
                bodyString: bodyString,
                timeoutInterval: request.timeoutInterval
            )
        )
        guard !nextResponses.isEmpty else {
            throw LLMError.invalidResponse
        }
        return try nextResponses.removeFirst().get()
    }

    func lineStream(for request: URLRequest) async throws -> (Int, AsyncThrowingStream<String, Error>) {
        requests.append(record(request))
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

    @Test("LLMProviderFactory sets endpoint-aware idle timeouts (local 600s, cloud 300s)")
    func factoryTimeoutsMatchEndpointClass() async throws {
        let transport = MockHTTPTransport()
        try await transport.enqueueDataResponse(
            statusCode: 200,
            jsonObject: ["choices": [["message": ["content": "{\"ok\":true}"]]]]
        )
        try await transport.enqueueDataResponse(
            statusCode: 200,
            jsonObject: ["choices": [["message": ["content": "{\"ok\":true}"]]]]
        )

        let localProvider = LLMProviderFactory.makeProvider(
            configuration: .ollamaDefault, apiKey: nil, transport: transport)
        _ = try await localProvider.complete(LLMRequest(userPrompt: "Hi", model: "qwen2.5:14b"))

        let cloudProvider = LLMProviderFactory.makeProvider(
            configuration: .openAIDefault, apiKey: "test-key", transport: transport)
        _ = try await cloudProvider.complete(LLMRequest(userPrompt: "Hi", model: "gpt-4o-mini"))

        let recorded = await transport.requests
        #expect(recorded.count == 2)
        #expect(recorded[0].timeoutInterval == 600) // Local inference: generous headroom.
        #expect(recorded[1].timeoutInterval == 300) // Cloud: still above the old flat 120s.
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

    @Test("OpenAICompatibleProvider falls back to reasoning_content when content is empty")
    func openAIReasoningFallback() async throws {
        let transport = MockHTTPTransport()
        try await transport.enqueueDataResponse(
            statusCode: 200,
            jsonObject: [
                "choices": [
                    ["message": ["content": "", "reasoning_content": "OK"]]
                ]
            ]
        )

        let provider = OpenAICompatibleProvider(
            configuration: .ollamaDefault,
            apiKey: nil,
            transport: transport
        )
        let result = try await provider.complete(LLMRequest(userPrompt: "ping", model: "deepseek-v4.1-flash"))
        #expect(result == "OK")
    }

    @Test("OpenAICompatibleProvider reports reasoningBudgetExhausted when reasoning consumes the token budget")
    func openAIReasoningBudgetExhausted() async throws {
        let transport = MockHTTPTransport()
        // Reasoning models return null content with finish_reason "length" when max_tokens is spent on reasoning.
        try await transport.enqueueDataResponse(
            statusCode: 200,
            jsonObject: [
                "choices": [
                    ["message": ["role": "assistant"], "finish_reason": "length"]
                ],
                "usage": ["completion_tokens": 16, "completion_tokens_details": ["reasoning_tokens": 16]]
            ]
        )

        let provider = OpenAICompatibleProvider(
            configuration: .ollamaDefault,
            apiKey: nil,
            transport: transport
        )
        await #expect(throws: LLMError.reasoningBudgetExhausted) {
            _ = try await provider.complete(LLMRequest(userPrompt: "ping", model: "reasoning-model"))
        }
    }

    @Test("OpenAICompatibleProvider reports reasoningBudgetExhausted even when reasoning_content is present on length finish")
    func openAIReasoningBudgetExhaustedWithReasoningContent() async throws {
        let transport = MockHTTPTransport()
        try await transport.enqueueDataResponse(
            statusCode: 200,
            jsonObject: [
                "choices": [
                    [
                        "message": [
                            "role": "assistant",
                            "content": "",
                            "reasoning_content": "Let me think step by step..."
                        ],
                        "finish_reason": "length"
                    ]
                ]
            ]
        )

        let provider = OpenAICompatibleProvider(
            configuration: .ollamaDefault,
            apiKey: nil,
            transport: transport
        )
        await #expect(throws: LLMError.reasoningBudgetExhausted) {
            _ = try await provider.complete(LLMRequest(userPrompt: "ping", model: "reasoning-model"))
        }
    }

    @Test("messageIndicatesBudgetExhaustion recognizes gateway budget-exhaustion messages and rejects lookalikes")
    func budgetExhaustionHeuristic() {
        // Real-world OpenCode Go gateway message: HTTP 502 plain text reporting a reasoning model
        // that spent the whole max_tokens budget on hidden reasoning.
        #expect(LLMError.messageIndicatesBudgetExhaustion(
            "OpenCode Go: an empty reply (the model answered nothing; try again) — cut at its length, the whole output spent on reasoning (the request's limit was 4096 tokens: raise max_tokens in the agent, or ask for less reasoning)"
        ))
        #expect(LLMError.messageIndicatesBudgetExhaustion(
            "The model's reasoning consumed the entire MAX_TOKENS budget before emitting content."
        ))

        // Lookalikes that must NOT be classified as budget exhaustion.
        #expect(!LLMError.messageIndicatesBudgetExhaustion("Rate limit exceeded: too many tokens per minute"))
        #expect(!LLMError.messageIndicatesBudgetExhaustion("max_tokens is too large: 4096 exceeds the model limit of 2048"))
        #expect(!LLMError.messageIndicatesBudgetExhaustion("This model's maximum context length is 8192 tokens, however you requested 10000"))
        #expect(!LLMError.messageIndicatesBudgetExhaustion("Internal server error"))
        #expect(!LLMError.messageIndicatesBudgetExhaustion(""))
    }

    @Test("OpenAICompatibleProvider passes reasoning_effort through and omits it when unset")
    func openAIReasoningEffortPassThrough() async throws {
        let transport = MockHTTPTransport()
        try await transport.enqueueDataResponse(
            statusCode: 200,
            jsonObject: ["choices": [["message": ["content": "{\"ok\":true}"]]]]
        )
        try await transport.enqueueDataResponse(
            statusCode: 200,
            jsonObject: ["choices": [["message": ["content": "{\"ok\":true}"]]]]
        )

        var configured = LLMConfiguration.ollamaDefault
        configured.reasoningEffort = " low "
        let withEffort = OpenAICompatibleProvider(configuration: configured, apiKey: nil, transport: transport)
        _ = try await withEffort.complete(LLMRequest(userPrompt: "ping", model: "m"))

        let withoutEffort = OpenAICompatibleProvider(configuration: .ollamaDefault, apiKey: nil, transport: transport)
        _ = try await withoutEffort.complete(LLMRequest(userPrompt: "ping", model: "m"))

        let recorded = await transport.requests
        #expect(recorded.count == 2)
        #expect(recorded[0].bodyString?.contains("\"reasoning_effort\":\"low\"") == true)
        #expect(recorded[1].bodyString?.contains("reasoning_effort") == false)
    }

    @Test("Providers omit whitespace reasoning_effort and sanitize non-positive maxTokens")
    func providersSanitizeReasoningEffortAndMaxTokens() async throws {
        let transport = MockHTTPTransport()
        try await transport.enqueueDataResponse(
            statusCode: 200,
            jsonObject: ["choices": [["message": ["content": "OK"]]]]
        )
        try await transport.enqueueDataResponse(
            statusCode: 200,
            jsonObject: ["content": [["type": "text", "text": "OK"]]]
        )

        var openAIConfig = LLMConfiguration.ollamaDefault
        openAIConfig.reasoningEffort = "   "
        openAIConfig.maxTokens = 0
        let openAI = OpenAICompatibleProvider(configuration: openAIConfig, apiKey: nil, transport: transport)
        _ = try await openAI.complete(LLMRequest(userPrompt: "ping", model: "m", maxTokens: 0))

        var anthropicConfig = LLMConfiguration.anthropicDefault
        anthropicConfig.maxTokens = 0
        let anthropic = AnthropicProvider(configuration: anthropicConfig, apiKey: "sk-ant-test", transport: transport)
        _ = try await anthropic.complete(LLMRequest(userPrompt: "ping", model: "claude", maxTokens: -10))

        let recorded = await transport.requests
        #expect(recorded.count == 2)
        #expect(recorded[0].bodyString?.contains("reasoning_effort") == false)
        #expect(recorded[0].bodyString?.contains("max_tokens") == false)
        #expect(recorded[1].bodyString?.contains("\"max_tokens\":4096") == true)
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
            forAccount: FileSecretStore.accountName(for: .anthropic)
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

    @Test("FileSecretStore persists secrets with 0600 permissions and handles lifecycle")
    func fileSecretStoreLifecycleAndPermissions() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("chapreel-secret-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("ChapReel/secrets.json", isDirectory: false)
        let store = FileSecretStore(fileURL: fileURL)
        let openAIAccount = FileSecretStore.accountName(for: .openAICompatible)
        let anthropicAccount = FileSecretStore.accountName(for: .anthropic)

        // Reading when file does not exist returns nil and does not create the file.
        #expect(try await store.readSecret(forAccount: openAIAccount) == nil)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        try await store.deleteSecret(forAccount: openAIAccount)

        // Saving trims whitespace, sets 0600 permissions, and preserves multiple accounts.
        try await store.saveSecret("  sk-openai-1  \n", forAccount: openAIAccount)
        try await store.saveSecret("sk-anthropic-1", forAccount: anthropicAccount)
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue
        #expect(permissions == 0o600)

        let reloadedStore = FileSecretStore(fileURL: fileURL)
        #expect(try await reloadedStore.readSecret(forAccount: openAIAccount) == "sk-openai-1")
        #expect(try await reloadedStore.readSecret(forAccount: anthropicAccount) == "sk-anthropic-1")

        // Updating one account keeps the other intact.
        try await reloadedStore.saveSecret("sk-openai-2", forAccount: openAIAccount)
        #expect(try await reloadedStore.readSecret(forAccount: openAIAccount) == "sk-openai-2")
        #expect(try await reloadedStore.readSecret(forAccount: anthropicAccount) == "sk-anthropic-1")

        // Deleting one account removes only that key.
        try await reloadedStore.deleteSecret(forAccount: openAIAccount)
        #expect(try await reloadedStore.readSecret(forAccount: openAIAccount) == nil)
        #expect(try await reloadedStore.readSecret(forAccount: anthropicAccount) == "sk-anthropic-1")
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        // Saving whitespace-only deletes the last key and removes the file.
        try await reloadedStore.saveSecret("   \n ", forAccount: anthropicAccount)
        #expect(try await reloadedStore.readSecret(forAccount: anthropicAccount) == nil)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test("FileSecretStore throws corruptedData on malformed JSON")
    func fileSecretStoreCorruptedJSON() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("chapreel-secret-store-corrupt-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let fileURL = tempDir.appendingPathComponent("secrets.json", isDirectory: false)
        try Data("{not-valid-json".utf8).write(to: fileURL)

        let store = FileSecretStore(fileURL: fileURL)
        do {
            _ = try await store.readSecret(forAccount: FileSecretStore.accountName(for: .openAICompatible))
            Issue.record("Expected SecretStoreError.corruptedData")
        } catch let error as SecretStoreError {
            if case .corruptedData = error {
                // Expected
            } else {
                Issue.record("Unexpected SecretStoreError: \(error)")
            }
        }
    }
}
