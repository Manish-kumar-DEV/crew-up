import Foundation

/// Fetches the org-updatable overlay-tool blocklist from crewup-server's
/// `GET /blocklist`, so a newly-flagged tool can reach candidates without a
/// Mac app release. Best-effort: unlike `ReportUploader`, this has no
/// candidate-visible outcome to surface — a failed fetch just means the
/// session runs on the hard-coded offline list, the same degrade-gracefully
/// posture as every other optional capability in this app.
public enum BlocklistFetcher {
    private struct Response: Decodable {
        let bundleIDs: [String]
        let processNames: [String]
    }

    /// Derives the blocklist URL from a session's `reportEndpoint`
    /// (`".../reports"`) rather than requiring a second field on
    /// `SessionToken` — crewup-server always serves both endpoints from the
    /// same host (`app/routers/sessions.py`'s `public_base_url`). A pure
    /// function so the derivation is testable without a network call.
    static func blocklistURL(from reportEndpoint: String) -> URL? {
        guard let url = URL(string: reportEndpoint) else { return nil }
        return url.deletingLastPathComponent().appendingPathComponent("blocklist")
    }

    public static func fetch(from reportEndpoint: String) async -> OverlayBlocklist? {
        guard let url = blocklistURL(from: reportEndpoint) else { return nil }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return nil
            }
            let decoded = try JSONDecoder().decode(Response.self, from: data)
            return OverlayBlocklist(
                bundleIDs: Set(decoded.bundleIDs.map { $0.lowercased() }),
                processNames: Set(decoded.processNames.map { $0.lowercased() })
            )
        } catch {
            return nil
        }
    }
}
