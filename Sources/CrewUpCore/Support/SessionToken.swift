import Foundation

/// A self-contained, URL-safe token the interviewer generates and shares with
/// the candidate. All session data is encoded directly in the token — no server
/// lookup is needed. The candidate's app decodes it offline and pre-populates
/// the role configuration.
///
/// Encoding: JSON → base64url (no padding), roughly 300–500 characters for a
/// typical role definition. Safe to copy-paste or send via email/Slack.
public struct SessionToken: Codable, Sendable {
    public let sessionID:  UUID
    public let role:       Role
    public let createdAt:  Date
    /// Where to POST the signed report when the interview finishes. Optional
    /// and additive — a token without it (every token issued before the
    /// platform backend existed, or one generated offline via `skipToSetup`)
    /// still decodes fine; the app just stays fully offline for that session.
    public var reportEndpoint: String?
    /// The issuing organisation, when the token came from the platform
    /// backend. Same additive-optional treatment as `reportEndpoint`.
    public var orgID: UUID?

    public init(role: Role, reportEndpoint: String? = nil, orgID: UUID? = nil) {
        self.sessionID = UUID()
        self.role      = role
        self.createdAt = Date()
        self.reportEndpoint = reportEndpoint
        self.orgID = orgID
    }

    // MARK: - Encode / decode

    public func encode() throws -> String {
        let data = try Self.encoder.encode(self)
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decode(_ string: String) throws -> SessionToken {
        var b64 = string
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem != 0 { b64 += String(repeating: "=", count: 4 - rem) }
        guard let data = Data(base64Encoded: b64) else { throw DecodeError.invalidBase64 }
        do {
            return try decoder.decode(SessionToken.self, from: data)
        } catch {
            throw DecodeError.invalidJSON
        }
    }

    public enum DecodeError: LocalizedError {
        case invalidBase64
        case invalidJSON

        public var errorDescription: String? {
            switch self {
            case .invalidBase64:
                return "The session code is not valid — check that you copied it in full."
            case .invalidJSON:
                return "The session code is corrupt or was created by a different version of the app."
            }
        }
    }

    // MARK: - Private

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting    = .sortedKeys
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}
