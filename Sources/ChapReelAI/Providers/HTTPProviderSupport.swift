import ChapReelCore
import Foundation

enum HTTPProviderSupport {
    private static let sharedDecoder = JSONDecoder()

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

    static func performJSONRequest<Response: Decodable>(
        _ responseType: Response.Type,
        urlRequest: URLRequest,
        transport: any HTTPTransport,
        errorFallback: String,
        includeBodyOnDecodeError: Bool = false
    ) async throws -> Response {
        let response = try await transport.data(for: urlRequest)
        guard (200..<300).contains(response.statusCode) else {
            throw LLMError.httpError(
                statusCode: response.statusCode,
                message: extractErrorMessage(from: response.data, fallback: errorFallback)
            )
        }
        do {
            return try sharedDecoder.decode(responseType, from: response.data)
        } catch {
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
                do {
                    let urlRequest = try buildRequest()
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
                            message: extractErrorMessage(from: Data(rawBody.utf8), fallback: errorFallback)
                        )
                    }

                    let decoder = JSONDecoder()
                    for try await rawLine in lines {
                        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard line.hasPrefix("data:") else { continue }
                        let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                        if handlePayload(payload, decoder, continuation) { break }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
