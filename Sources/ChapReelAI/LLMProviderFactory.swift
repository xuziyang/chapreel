import ChapReelCore
import Foundation

/// Builds a concrete `LLMProvider` from `LLMConfiguration` and a `SecretStore`.
public enum LLMProviderFactory {
    public static func makeProvider(
        configuration: LLMConfiguration,
        secretStore: any SecretStore,
        transport: any HTTPTransport = URLSessionHTTPTransport()
    ) async throws -> any LLMProvider {
        let account = FileSecretStore.accountName(for: configuration.kind)
        let apiKey = try await secretStore.readSecret(forAccount: account)
        return makeProvider(
            configuration: configuration,
            apiKey: apiKey,
            transport: transport
        )
    }

    public static func makeProvider(
        configuration: LLMConfiguration,
        apiKey: String?,
        transport: any HTTPTransport = URLSessionHTTPTransport()
    ) -> any LLMProvider {
        // Non-streaming completions stay silent until the whole response is generated,
        // so the idle timeout needs generous headroom — more so for slow local inference.
        let timeoutInterval = HTTPProviderSupport.defaultTimeoutInterval(isLocalEndpoint: configuration.isLocalEndpoint)
        switch configuration.kind {
        case .openAICompatible, .ollama:
            return OpenAICompatibleProvider(
                configuration: configuration,
                apiKey: apiKey,
                transport: transport,
                timeoutInterval: timeoutInterval
            )
        case .anthropic:
            return AnthropicProvider(
                configuration: configuration,
                apiKey: apiKey,
                transport: transport,
                timeoutInterval: timeoutInterval
            )
        }
    }
}
