import ChapReelCore
import Foundation

enum HTTPProviderSupport {
    private static let sharedDecoder = JSONDecoder()

    /// Idle timeout per LLM request, tuned by endpoint class: local inference (Ollama etc.)
    /// is slower per token and gets 600s; cloud endpoints get 300s.
    static func defaultTimeoutInterval(isLocalEndpoint: Bool) -> TimeInterval {
        isLocalEndpoint ? 600 : 300
    }

    struct ErrorEnvelope: Decodable {
        struct Detail: Decodable { let message: String? }
        let error: Detail?
    }

    static func endpointURL(from baseURL: URL, defaultPath: String, suffix: String) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            throw LLMError.invalidBaseURL(baseURL.absoluteString)
        }

        let trimmedPath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmedPath.isEmpty {
            components.path = defaultPath
        } else if trimmedPath.hasSuffix(suffix) {
            components.path = "/" + trimmedPath
        } else {
            components.path = "/" + trimmedPath + "/" + suffix
        }

        guard let url = components.url else {
            throw LLMError.invalidBaseURL(baseURL.absoluteString)
        }
        return url
    }

    static func extractErrorMessage(from data: Data, fallback: String) -> String {
        if let envelope = try? sharedDecoder.decode(ErrorEnvelope.self, from: data),
           let msg = envelope.error?.message, !msg.isEmpty {
            return msg
        }
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? fallback : String(text.prefix(400))
    }

    static func endpointLabel(for url: URL?) -> String {
        guard let url else { return "unknown" }
        let host = url.host ?? "unknown"
        let path = url.path.isEmpty ? "/" : url.path
        return "\(host)\(path)"
    }

    static func performJSONRequest<Response: Decodable>(
        _ responseType: Response.Type,
        urlRequest: URLRequest,
        transport: any HTTPTransport,
        errorFallback: String,
        includeBodyOnDecodeError: Bool = false
    ) async throws -> Response {
        let endpoint = endpointLabel(for: urlRequest.url)
        let method = urlRequest.httpMethod ?? "POST"
        let start = ContinuousClock.now
        AppLog.ai.debug("LLM HTTP \(method) \(endpoint) bytes=\(urlRequest.httpBody?.count ?? 0)")

        let response: HTTPResponseData
        do {
            response = try await transport.data(for: urlRequest)
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                AppLog.ai.debug("LLM HTTP \(method) \(endpoint) cancelled after \(AppLog.elapsedMs(since: start))ms")
            } else {
                AppLog.ai.error("LLM HTTP \(method) \(endpoint) transport failed after \(AppLog.elapsedMs(since: start))ms: \(AppLog.truncate(error.localizedDescription))")
            }
            throw error
        }

        let elapsedMs = AppLog.elapsedMs(since: start)
        guard (200..<300).contains(response.statusCode) else {
            let msg = extractErrorMessage(from: response.data, fallback: errorFallback)
            AppLog.ai.error("LLM HTTP \(method) \(endpoint) status=\(response.statusCode) elapsedMs=\(elapsedMs) error=\(AppLog.truncate(msg))")
            throw LLMError.httpError(
                statusCode: response.statusCode,
                message: msg
            )
        }
        do {
            let decoded = try sharedDecoder.decode(responseType, from: response.data)
            AppLog.ai.debug("LLM HTTP \(method) \(endpoint) status=\(response.statusCode) responseBytes=\(response.data.count) elapsedMs=\(elapsedMs)")
            return decoded
        } catch {
            AppLog.ai.error("LLM HTTP \(method) \(endpoint) decode failed: \(AppLog.truncate(error.localizedDescription))")
            if includeBodyOnDecodeError {
                let body = String(decoding: response.data.prefix(400), as: UTF8.self)
                throw LLMError.decodingFailed("\(error.localizedDescription) (body: \(body))")
            }
            throw LLMError.decodingFailed(error.localizedDescription)
        }
    }

    static func streamSSE(
        buildRequest: @escaping @Sendable () throws -> URLRequest,
        transport: any HTTPTransport,
        errorFallback: String,
        handlePayload: @escaping @Sendable (String, JSONDecoder, AsyncThrowingStream<String, Error>.Continuation) -> Bool
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let start = ContinuousClock.now
                var endpoint = "unknown"
                do {
                    let urlRequest = try buildRequest()
                    endpoint = endpointLabel(for: urlRequest.url)
                    let (statusCode, lines) = try await transport.lineStream(for: urlRequest)
                    if !(200..<300).contains(statusCode) {
                        var errorLines: [String] = []
                        for try await line in lines {
                            errorLines.append(line)
                            if errorLines.count >= 16 { break }
                        }
                        let rawBody = errorLines.joined(separator: "\n")
                        let msg = extractErrorMessage(from: Data(rawBody.utf8), fallback: errorFallback)
                        AppLog.ai.error("LLM SSE \(endpoint) status=\(statusCode) elapsedMs=\(AppLog.elapsedMs(since: start)) error=\(AppLog.truncate(msg))")
                        throw LLMError.httpError(
                            statusCode: statusCode,
                            message: msg
                        )
                    }

                    AppLog.ai.debug("LLM SSE \(endpoint) opened status=\(statusCode)")
                    let decoder = JSONDecoder()
                    for try await rawLine in lines {
                        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard line.hasPrefix("data:") else { continue }
                        let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                        if handlePayload(payload, decoder, continuation) { break }
                    }
                    AppLog.ai.debug("LLM SSE \(endpoint) finished elapsedMs=\(AppLog.elapsedMs(since: start))")
                    continuation.finish()
                } catch {
                    if error is CancellationError || (error as? URLError)?.code == .cancelled {
                        AppLog.ai.debug("LLM SSE \(endpoint) cancelled after \(AppLog.elapsedMs(since: start))ms")
                    } else if case LLMError.httpError = error {
                        // Already logged above with status code and message.
                    } else {
                        AppLog.ai.error("LLM SSE \(endpoint) failed after \(AppLog.elapsedMs(since: start))ms: \(AppLog.truncate(error.localizedDescription))")
                    }
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
