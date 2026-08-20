import CryptoKit
import Foundation
import Security

/// Signs and verifies ScreeningReport exports using Curve25519 (Ed25519-equivalent).
///
/// Trust model:
///   • A signing key pair is generated once at first use and stored in the
///     macOS Keychain under kSecAttrAccessibleWhenUnlockedThisDeviceOnly.
///     The candidate cannot read Keychain items without their login password,
///     which makes forging a signature non-trivial without OS-level compromise.
///   • The public key travels inside every exported file. An interviewer verifies
///     by re-running the signature check — any edit to the report body breaks it.
///   • For a stronger guarantee (cross-device, server-anchored key), replace
///     the Keychain path with a server-issued signing key in Phase 2.
public enum ReportSigner {

    // MARK: - Exported type

    public struct SignedExport: Codable, Sendable {
        public let report:    ScreeningReport
        /// Base64 Ed25519 signature over the canonical JSON of `report`.
        public let signature: String
        /// Base64 Curve25519 public key — used to verify this specific export.
        public let publicKey: String
        public let signedAt:  Date
    }

    // MARK: - Public API

    /// The exact UTF-8 JSON text `sign(_:)` feeds into Ed25519 signing. A
    /// server verifying an upload must check the signature against these
    /// literal bytes — never against its own re-encoding of `report` — so
    /// cross-language float/key-order differences between Swift's
    /// JSONEncoder and another runtime's JSON writer can't break the
    /// signature. See crewup-server's app/crypto.py for the verifying side.
    public static func canonicalJSONString(for report: ScreeningReport) throws -> String {
        let data = try canonicalJSON(for: report)
        guard let string = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return string
    }

    public static func sign(_ report: ScreeningReport) throws -> SignedExport {
        let key       = try signingKey()
        let canonical = try canonicalJSON(for: report)
        let sig       = try key.signature(for: canonical)
        return SignedExport(
            report:    report,
            signature: sig.base64EncodedString(),
            publicKey: key.publicKey.rawRepresentation.base64EncodedString(),
            signedAt:  Date()
        )
    }

    /// Returns true when the export's report body matches its embedded signature.
    public static func verify(_ export: SignedExport) throws -> Bool {
        guard let pubKeyData = Data(base64Encoded: export.publicKey),
              let sigData    = Data(base64Encoded: export.signature)
        else { return false }
        let pubKey    = try Curve25519.Signing.PublicKey(rawRepresentation: pubKeyData)
        let canonical = try canonicalJSON(for: export.report)
        return pubKey.isValidSignature(sigData, for: canonical)
    }

    // MARK: - Key management

    private static let service = "com.crewup.report-signing"
    private static let account = "ed25519-private-key"

    private static func signingKey() throws -> Curve25519.Signing.PrivateKey {
        let query: [String: Any] = [
            kSecClass       as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData  as String: true,
        ]
        var item: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data {
            return try Curve25519.Signing.PrivateKey(rawRepresentation: data)
        }

        let key = Curve25519.Signing.PrivateKey()
        let add: [String: Any] = [
            kSecClass            as String: kSecClassGenericPassword,
            kSecAttrService      as String: service,
            kSecAttrAccount      as String: account,
            kSecValueData        as String: key.rawRepresentation,
            kSecAttrAccessible   as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        SecItemAdd(add as CFDictionary, nil)
        return key
    }

    // MARK: - Canonical JSON

    private static func canonicalJSON(for report: ScreeningReport) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting    = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(report)
    }
}
