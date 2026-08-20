import Foundation

/// POSTs a signed report to the platform backend named by a session token's
/// `reportEndpoint`. Best-effort: the local save in `ReportStore` is always
/// the source of truth (per DECISIONS.md's offline-first stance) — a failed
/// upload is surfaced to the UI, not retried or queued, and never blocks the
/// candidate from seeing their own report.
public enum ReportUploader {
    public enum UploadError: LocalizedError {
        case noEndpoint
        case invalidEndpoint
        case server(status: Int, body: String)
        case transport(Error)

        public var errorDescription: String? {
            switch self {
            case .noEndpoint:      return "This session has no report endpoint configured."
            case .invalidEndpoint: return "The report endpoint URL is invalid."
            case .server(let status, let body):
                return "Server rejected the report (\(status)): \(body)"
            case .transport(let error):
                return "Could not reach the report server: \(error.localizedDescription)"
            }
        }
    }

    /// Request body shape matches crewup-server's `ReportUploadRequest`
    /// (app/schemas.py) exactly: the literal signed bytes, never a
    /// re-encoding, so a differently-implemented JSON writer on the server
    /// can't break verification. See ReportSigner.canonicalJSONString.
    private struct Body: Encodable {
        let canonicalReportJson: String
        let signature: String
        let publicKey: String
        let signedAt: String
    }

    public static func upload(_ report: ScreeningReport, to endpoint: String) async -> Result<Void, UploadError> {
        guard let url = URL(string: endpoint) else { return .failure(.invalidEndpoint) }

        do {
            let canonical = try ReportSigner.canonicalJSONString(for: report)
            let export = try ReportSigner.sign(report)
            let formatter = ISO8601DateFormatter()
            let body = Body(
                canonicalReportJson: canonical,
                signature: export.signature,
                publicKey: export.publicKey,
                signedAt: formatter.string(from: export.signedAt)
            )

            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)

            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .failure(.transport(URLError(.badServerResponse)))
            }
            guard (200..<300).contains(http.statusCode) else {
                return .failure(.server(status: http.statusCode, body: String(data: data, encoding: .utf8) ?? ""))
            }
            return .success(())
        } catch let error as UploadError {
            return .failure(error)
        } catch {
            return .failure(.transport(error))
        }
    }
}
