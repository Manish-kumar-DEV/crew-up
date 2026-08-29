import XCTest
@testable import CrewUpCore

/// Exercises the *real* Swift ↔ crewup-server contract end-to-end: decode a
/// live server-issued session code with the actual `SessionToken.decode`,
/// sign a report with the actual `ReportSigner` (real Curve25519/Ed25519,
/// real Keychain-backed key), and upload it with the actual `ReportUploader`.
///
/// Not part of the hermetic suite — skips itself when no server answers on
/// `CREWUP_TEST_SERVER` (default http://127.0.0.1:8199), so `swift test`
/// stays green with nothing running. To exercise it for real:
///   cd ../crewup-server && uv run python -m app.seed --org-name Acme \
///     --admin-email admin@acme.example --admin-password supersecret123
///   PUBLIC_BASE_URL=http://127.0.0.1:8199 uv run uvicorn app.main:app --port 8199
///   curl -X POST http://127.0.0.1:8199/auth/login ... → sessionCode
///   CREWUP_TEST_SESSION_CODE=<code> swift test --filter PlatformIntegrationTests
final class PlatformIntegrationTests: XCTestCase {
    private var baseURL: URL { URL(string: ProcessInfo.processInfo.environment["CREWUP_TEST_SERVER"] ?? "http://127.0.0.1:8199")! }

    private func skipUnlessServerReachable() throws {
        let expectation = expectation(description: "health check")
        var reachable = false
        URLSession.shared.dataTask(with: baseURL.appendingPathComponent("health")) { _, response, _ in
            reachable = (response as? HTTPURLResponse)?.statusCode == 200
            expectation.fulfill()
        }.resume()
        wait(for: [expectation], timeout: 2.0)
        try XCTSkipUnless(reachable, "crewup-server not reachable at \(baseURL) — see file header to run this locally")
    }

    func testLiveSessionCodeDecodesAndReportUploadsAndVerifies() async throws {
        try skipUnlessServerReachable()
        guard let code = ProcessInfo.processInfo.environment["CREWUP_TEST_SESSION_CODE"] else {
            throw XCTSkip("Set CREWUP_TEST_SESSION_CODE to a code from POST /sessions — see file header")
        }

        // 1. Real SessionToken.decode against a real server-issued code.
        let token = try SessionToken.decode(code)
        XCTAssertNotNil(token.reportEndpoint)
        XCTAssertNotNil(token.orgID)

        // 2. Build a minimal but realistic report for this session and sign
        //    + upload it with the real ReportUploader (real ReportSigner
        //    underneath — Keychain-backed Curve25519 key, canonical JSON).
        let question = Question(kind: .opener, text: "Design a rate limiter.", competency: "System Design")
        let answer = Answer(questionID: question.id, transcript: "Token bucket, Redis-backed.",
                             localScore: 0.8, responseLatency: 12.0)
        let report = ScreeningReport(
            role: token.role,
            exchanges: [Exchange(question: question, answer: answer)],
            knowledgeScore: 0.8,
            integrityScore: 0.95,
            integrityFindings: [],
            recommendation: .advance,
            summary: "Solid system-design answer, clean session.",
            sessionID: token.sessionID
        )

        let result = await ReportUploader.upload(report, to: token.reportEndpoint!)
        switch result {
        case .success:
            break
        case .failure(let error):
            XCTFail("upload failed: \(error.localizedDescription)")
        }
    }

    /// Real fetch against a live crewup-server's GET /blocklist, decoding the
    /// actual JSON shape it serves (app/routers/blocklist.py) — the same
    /// "verify the interop, don't assume it" standard this file already
    /// holds for SessionToken/ReportUploader.
    func testLiveBlocklistFetchDecodesRealServerResponse() async throws {
        try skipUnlessServerReachable()
        guard let code = ProcessInfo.processInfo.environment["CREWUP_TEST_SESSION_CODE"] else {
            throw XCTSkip("Set CREWUP_TEST_SESSION_CODE to a code from POST /sessions — see file header")
        }
        let token = try SessionToken.decode(code)
        let endpoint = try XCTUnwrap(token.reportEndpoint)
        let blocklist = await BlocklistFetcher.fetch(from: endpoint)
        XCTAssertNotNil(blocklist, "expected a decodable blocklist from a live server")
        XCTAssertTrue(blocklist?.bundleIDs.contains("com.cluely.app") ?? false)
    }

    /// Exercises the real wiring, not just BlocklistFetcher in isolation:
    /// InterviewViewModel.prepareSession fires the fetch and lands the
    /// result on `serverBlocklist` against a live server. This is the same
    /// path RoleSetupView and IntegrityMonitor read from.
    @MainActor
    func testPrepareSessionPopulatesServerBlocklistFromLiveServer() async throws {
        try skipUnlessServerReachable()
        guard let code = ProcessInfo.processInfo.environment["CREWUP_TEST_SESSION_CODE"] else {
            throw XCTSkip("Set CREWUP_TEST_SESSION_CODE to a code from POST /sessions — see file header")
        }
        let token = try SessionToken.decode(code)
        let vm = InterviewViewModel()
        vm.prepareSession(role: token.role, sessionID: token.sessionID, reportEndpoint: token.reportEndpoint)

        // prepareSession's fetch is fire-and-forget; poll briefly for it to land.
        for _ in 0..<50 where vm.serverBlocklist == nil {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let blocklist = try XCTUnwrap(vm.serverBlocklist, "blocklist never landed on the view model")
        XCTAssertTrue(blocklist.bundleIDs.contains("com.cluely.app"))
    }
}
