import XCTest
@testable import CrewUpCore

/// Voice match and the AI-answer check have no published error rates yet, so a
/// candidate must never be auto-rejected because of them. See DECISIONS.md.
final class UnvalidatedSignalTests: XCTestCase {
    private let bothFlags = [
        IntegrityFinding(category: .voiceMismatch, severity: .high, detail: "voice"),
        IntegrityFinding(category: .aiGeneratedAnswer, severity: .high, detail: "ai"),
    ]

    func testBothUnvalidatedSignalsGoToReview() {
        XCTAssertLessThan(IntegrityScoring.score(for: bothFlags), 0.5, "the score itself still shows both flags")
        XCTAssertEqual(InterviewEngine.recommend(knowledge: 0.9, findings: bothFlags), .review)
    }

    func testUnvalidatedSignalsCannotTipBehaviouralFindingsIntoReject() {
        let soft = [
            IntegrityFinding(category: .faceAbsent, severity: .high, detail: "a"),
            IntegrityFinding(category: .gazeDeviation, severity: .medium, detail: "b"),
        ]
        XCTAssertEqual(InterviewEngine.recommend(knowledge: 0.9, findings: bothFlags + soft), .review)
    }

    func testValidatedEvidenceStillRejectsAlongsideThem() {
        let overlay = IntegrityFinding(category: .overlayProcess, severity: .critical, detail: "Cluely")
        XCTAssertEqual(InterviewEngine.recommend(knowledge: 0.9, findings: bothFlags + [overlay]), .reject)
    }

    func testVoiceMismatchAloneBlocksAdvance() {
        XCTAssertEqual(InterviewEngine.recommend(knowledge: 0.9, findings: [bothFlags[0]]), .review)
    }

    func testCleanSessionStillAdvances() {
        XCTAssertEqual(InterviewEngine.recommend(knowledge: 0.9, findings: []), .advance)
    }

    func testFinalReportUsesTheRule() async {
        let engine = InterviewEngine(claude: ClaudeClient(apiKey: ""))
        let report = await engine.finalize(
            role: Role(title: "ML Engineer", competencies: ["SQL"]), exchanges: [], integrityFindings: bothFlags)
        XCTAssertEqual(report.recommendation, .review)
        XCTAssertEqual(report.integrityScore, 0.3, accuracy: 1e-9)
    }
}
