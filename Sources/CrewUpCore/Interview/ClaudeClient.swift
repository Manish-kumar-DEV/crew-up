import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Minimal client for the Claude Messages API over raw HTTP. Swift has no
/// official Anthropic SDK, so we hit `POST /v1/messages` directly with
/// `URLSession` — the supported raw-HTTP path.
///
/// Defaults: model `claude-sonnet-4-6`, adaptive thinking, `anthropic-version:
/// 2023-06-01`. Slice 1 uses non-streaming requests because question generation
/// is short; switch to the SSE endpoint if you start streaming long output.
public struct ClaudeClient: Sendable {
    public enum ClaudeError: Error, LocalizedError {
        case missingAPIKey
        case http(status: Int, body: String)
        case refusal(category: String?)
        case emptyResponse

        public var errorDescription: String? {
            switch self {
            case .missingAPIKey:
                return "Set ANTHROPIC_API_KEY to enable adaptive interview questions."
            case let .http(status, body):
                return "Claude API error \(status): \(body)"
            case let .refusal(category):
                return "Request was declined by safety classifiers (\(category ?? "unspecified"))."
            case .emptyResponse:
                return "Claude returned no text content."
            }
        }
    }

    public var apiKey: String
    public var model: String
    public var session: URLSession
    private let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!

    public init(
        apiKey: String? = AppConfig.apiKey,
        model: String = "claude-sonnet-4-6",
        session: URLSession = .shared
    ) {
        self.apiKey = apiKey ?? ""
        self.model = model
        self.session = session
    }

    public var isConfigured: Bool { !apiKey.isEmpty }

    /// One-shot completion. `messages` is the running conversation; `system` is
    /// the screening persona. Returns the concatenated text content.
    public func complete(
        system: String,
        messages: [Message],
        maxTokens: Int = 4096
    ) async throws -> String {
        guard isConfigured else { throw ClaudeError.missingAPIKey }

        let body = Request(
            model: model,
            maxTokens: maxTokens,
            system: system,
            thinking: .init(type: "adaptive"),
            messages: messages
        )

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ClaudeError.http(status: -1, body: "No HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw ClaudeError.http(status: http.statusCode, body: String(data: data, encoding: .utf8) ?? "")
        }

        let decoded = try JSONDecoder().decode(Response.self, from: data)
        // Always check stop_reason before reading content (refusals carry empty content).
        if decoded.stopReason == "refusal" {
            throw ClaudeError.refusal(category: decoded.stopDetails?.category)
        }
        let text = decoded.content
            .filter { $0.type == "text" }
            .compactMap { $0.text }
            .joined()
        guard !text.isEmpty else { throw ClaudeError.emptyResponse }
        return text
    }

    // MARK: - Wire types

    public struct Message: Codable, Sendable {
        public var role: String   // "user" | "assistant"
        public var content: String
        public init(role: String, content: String) {
            self.role = role
            self.content = content
        }
        public static func user(_ text: String) -> Message { .init(role: "user", content: text) }
        public static func assistant(_ text: String) -> Message { .init(role: "assistant", content: text) }
    }

    private struct Request: Encodable {
        struct Thinking: Encodable { let type: String }
        let model: String
        let maxTokens: Int
        let system: String
        let thinking: Thinking
        let messages: [Message]

        enum CodingKeys: String, CodingKey {
            case model, system, thinking, messages
            case maxTokens = "max_tokens"
        }
    }

    private struct Response: Decodable {
        struct Block: Decodable {
            let type: String
            let text: String?
        }
        struct StopDetails: Decodable {
            let category: String?
        }
        let content: [Block]
        let stopReason: String?
        let stopDetails: StopDetails?

        enum CodingKeys: String, CodingKey {
            case content
            case stopReason = "stop_reason"
            case stopDetails = "stop_details"
        }
    }
}
