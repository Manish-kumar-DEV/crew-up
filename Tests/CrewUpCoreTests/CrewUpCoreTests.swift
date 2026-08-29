import XCTest
@testable import CrewUpCore

final class IntegrityScoringTests: XCTestCase {
    func testCleanSessionScoresOne() {
        XCTAssertEqual(IntegrityScoring.score(for: []), 1.0)
    }

    func testSeverityDeducts() {
        let f = IntegrityFinding(category: .secondaryDisplay, severity: .high, detail: "x")
        XCTAssertEqual(IntegrityScoring.score(for: [f]), 1.0 - Severity.high.penalty, accuracy: 1e-9)
    }

    func testPenaltiesDeduplicateByCategory() {
        // Three secondary-display pings should count once, at the worst severity.
        let findings = [
            IntegrityFinding(category: .secondaryDisplay, severity: .low, detail: "a"),
            IntegrityFinding(category: .secondaryDisplay, severity: .high, detail: "b"),
            IntegrityFinding(category: .secondaryDisplay, severity: .medium, detail: "c"),
        ]
        XCTAssertEqual(IntegrityScoring.score(for: findings), 1.0 - Severity.high.penalty, accuracy: 1e-9)
    }

    func testDistinctCategoriesStack() {
        let findings = [
            IntegrityFinding(category: .secondaryDisplay, severity: .high, detail: "a"),
            IntegrityFinding(category: .overlayProcess, severity: .critical, detail: "b"),
        ]
        let expected = max(0.0, 1.0 - Severity.high.penalty - Severity.critical.penalty)
        XCTAssertEqual(IntegrityScoring.score(for: findings), expected, accuracy: 1e-9)
    }

    func testScoreFloorsAtZero() {
        let findings = (0..<4).map {
            IntegrityFinding(category: [.overlayProcess, .screenSharing, .secondaryDisplay, .virtualMachine][$0],
                             severity: .critical, detail: "\($0)")
        }
        XCTAssertEqual(IntegrityScoring.score(for: findings), 0.0)
    }

    func testSoftFindingsAloneCannotAutoReject() {
        // The nervous-but-honest worst case: every behavioural category fires
        // at its usual severity. Must land in the review zone, never below the
        // auto-reject line (0.5).
        let findings: [IntegrityFinding] = [
            IntegrityFinding(category: .gazeDeviation,     severity: .medium, detail: "a"),
            IntegrityFinding(category: .windowFocusLoss,   severity: .medium, detail: "b"),
            IntegrityFinding(category: .clipboardActivity, severity: .low,    detail: "c"),
            IntegrityFinding(category: .backgroundAudio,   severity: .medium, detail: "d"),
            IntegrityFinding(category: .faceAbsent,        severity: .high,   detail: "e"),
            IntegrityFinding(category: .livenessAnomaly,   severity: .medium, detail: "f"),
        ]
        XCTAssertGreaterThanOrEqual(IntegrityScoring.score(for: findings), 0.5)
        XCTAssertEqual(IntegrityScoring.score(for: findings),
                       1.0 - IntegrityScoring.softPenaltyCap, accuracy: 1e-9)
    }

    func testHardFindingsAreNotCapped() {
        // Hard technical evidence must keep its full weight.
        let findings: [IntegrityFinding] = [
            IntegrityFinding(category: .virtualCamera,    severity: .critical, detail: "a"),
            IntegrityFinding(category: .identityMismatch, severity: .high,     detail: "b"),
        ]
        let expected = 1.0 - Severity.critical.penalty - Severity.high.penalty
        XCTAssertEqual(IntegrityScoring.score(for: findings), max(0, expected), accuracy: 1e-9)
    }

    func testSoftCapStacksWithHardPenalties() {
        let findings: [IntegrityFinding] = [
            IntegrityFinding(category: .secondVoice,     severity: .high,   detail: "hard"),
            IntegrityFinding(category: .gazeDeviation,   severity: .medium, detail: "s1"),
            IntegrityFinding(category: .faceAbsent,      severity: .high,   detail: "s2"),
            IntegrityFinding(category: .windowFocusLoss, severity: .medium, detail: "s3"),
        ]
        // soft sum = 0.15 + 0.35 + 0.15 = 0.65 → capped at 0.45; hard = 0.35.
        XCTAssertEqual(IntegrityScoring.score(for: findings),
                       1.0 - Severity.high.penalty - IntegrityScoring.softPenaltyCap,
                       accuracy: 1e-9)
    }
}

final class RecommendationTests: XCTestCase {
    func testRejectsOnLowIntegrity() {
        XCTAssertEqual(InterviewEngine.recommend(knowledge: 0.9, integrity: 0.4), .reject)
    }
    func testAdvancesOnStrongClean() {
        XCTAssertEqual(InterviewEngine.recommend(knowledge: 0.7, integrity: 0.9), .advance)
    }
    func testReviewsInBetween() {
        XCTAssertEqual(InterviewEngine.recommend(knowledge: 0.5, integrity: 0.9), .review)
    }
}

final class ScoreParsingTests: XCTestCase {
    func testParsesPlainInteger() {
        XCTAssertEqual(InterviewEngine.firstInteger(in: "82"), 82)
    }
    func testParsesIntegerWithWhitespaceAndPercent() {
        XCTAssertEqual(InterviewEngine.firstInteger(in: "  73%\n"), 73)
    }
    func testParsesFirstRunOnly() {
        XCTAssertEqual(InterviewEngine.firstInteger(in: "Score: 64 / 100"), 64)
    }
    func testReturnsNilWhenNoDigits() {
        XCTAssertNil(InterviewEngine.firstInteger(in: "no number here"))
    }
}

@MainActor
final class IntegrityMonitorSessionTests: XCTestCase {
    func testStartClearsPreviousSessionFindings() {
        // Empty detector list so the immediate first scan can't pick up real
        // machine state (a second monitor on the test host, etc.).
        let monitor = IntegrityMonitor(detectors: [])
        monitor.start()
        monitor.record(IntegrityFinding(category: .clipboardActivity, severity: .high, detail: "x"))
        XCTAssertEqual(monitor.findings.count, 1)
        XCTAssertLessThan(monitor.integrityScore, 1.0)
        monitor.stop()

        // A second interview in the same app launch must start clean.
        monitor.start()
        XCTAssertTrue(monitor.findings.isEmpty)
        XCTAssertEqual(monitor.integrityScore, 1.0)
        // The de-dupe set must reset too: a repeat of an old finding is a new event.
        monitor.record(IntegrityFinding(category: .clipboardActivity, severity: .high, detail: "x"))
        XCTAssertEqual(monitor.findings.count, 1)
        monitor.stop()
    }
}

final class ClipboardDetailTests: XCTestCase {
    func testEachEventGetsUniqueDetail() {
        // Unique details are what defeat IntegrityMonitor's category|detail
        // de-dupe, so repeated clipboard events are all recorded.
        let details = (1...3).map { ClipboardActivityDetector.detail(forEvent: $0) }
        XCTAssertEqual(Set(details).count, details.count)
    }
}

final class ProcessListerTests: XCTestCase {
    func testSeesOwnProcess() {
        let names = ProcessLister.allProcessNames()
        XCTAssertFalse(names.isEmpty)
        let me = ProcessInfo.processInfo.processName.lowercased()
        XCTAssertTrue(names.contains(where: { $0.contains(me) }),
                      "expected \(me) in enumerated process names")
    }
}

@MainActor
final class AudioAnomalyMonitorTests: XCTestCase {
    private func makeMonitor() -> (AudioAnomalyMonitor, () -> [IntegrityFinding]) {
        let monitor = AudioAnomalyMonitor()
        var fired: [IntegrityFinding] = []
        monitor.onFinding = { fired.append($0) }
        return (monitor, { fired })
    }

    func testSustainedAudioFiresOnce() {
        let (monitor, fired) = makeMonitor()
        let t0 = Date()
        monitor.handle(rms: 0.03, at: t0)
        monitor.handle(rms: 0.03, at: t0.addingTimeInterval(2))
        XCTAssertTrue(fired().isEmpty, "must not fire before the 5 s sustain window")
        monitor.handle(rms: 0.03, at: t0.addingTimeInterval(5.5))
        XCTAssertEqual(fired().count, 1)
        // Within the 30 s refractory window: no re-fire.
        monitor.handle(rms: 0.03, at: t0.addingTimeInterval(6))
        monitor.handle(rms: 0.03, at: t0.addingTimeInterval(12))
        XCTAssertEqual(fired().count, 1)
    }

    func testQuietAudioNeverFires() {
        let (monitor, fired) = makeMonitor()
        let t0 = Date()
        monitor.handle(rms: 0.005, at: t0)                          // ambient
        monitor.handle(rms: 0.005, at: t0.addingTimeInterval(10))
        XCTAssertTrue(fired().isEmpty)
    }

    func testGatedWhileCandidateIsSpeaking() {
        let (monitor, fired) = makeMonitor()
        monitor.isCandidateSpeechExpected = true
        let t0 = Date()
        monitor.handle(rms: 0.15, at: t0)                           // own voice
        monitor.handle(rms: 0.15, at: t0.addingTimeInterval(10))
        XCTAssertTrue(fired().isEmpty, "candidate's own dictation must not fire")

        // Recording stops → sustained audio counts again, from a fresh window.
        monitor.isCandidateSpeechExpected = false
        monitor.handle(rms: 0.03, at: t0.addingTimeInterval(11))
        monitor.handle(rms: 0.03, at: t0.addingTimeInterval(13))
        XCTAssertTrue(fired().isEmpty, "sustain window must restart after the gate lifts")
        monitor.handle(rms: 0.03, at: t0.addingTimeInterval(16.5))
        XCTAssertEqual(fired().count, 1)
    }

    func testEpisodesGetUniqueDetails() {
        let (monitor, fired) = makeMonitor()
        let t0 = Date()
        monitor.handle(rms: 0.03, at: t0)
        monitor.handle(rms: 0.03, at: t0.addingTimeInterval(5.5))   // episode 1
        monitor.handle(rms: 0.03, at: t0.addingTimeInterval(40))    // past refractory
        monitor.handle(rms: 0.03, at: t0.addingTimeInterval(46))    // episode 2
        XCTAssertEqual(fired().count, 2)
        XCTAssertNotEqual(fired()[0].detail, fired()[1].detail)
    }
}

@MainActor
final class SecondVoiceTests: XCTestCase {
    private func makeMonitor(mouthMoving: @escaping () -> Bool?) -> (AudioAnomalyMonitor, () -> [IntegrityFinding]) {
        let monitor = AudioAnomalyMonitor()
        monitor.mouthActivityProvider = { mouthMoving() }
        var fired: [IntegrityFinding] = []
        monitor.onFinding = { fired.append($0) }
        return (monitor, { fired })
    }

    func testVoiceWithStillMouthFiresSecondVoiceEvenDuringDictation() {
        let (monitor, fired) = makeMonitor(mouthMoving: { false })
        monitor.isCandidateSpeechExpected = true   // dictation gate must NOT hide this
        let t0 = Date()
        monitor.handle(rms: 0.05, at: t0)
        monitor.handle(rms: 0.05, at: t0.addingTimeInterval(1))
        XCTAssertTrue(fired().isEmpty, "must not fire before the 3 s sustain window")
        monitor.handle(rms: 0.05, at: t0.addingTimeInterval(3.5))
        XCTAssertEqual(fired().count, 1)
        XCTAssertEqual(fired().first?.category, .secondVoice)
        XCTAssertEqual(fired().first?.severity, .high)
    }

    func testVoiceWithMovingMouthIsTheCandidateAndNeverFlagged() {
        let (monitor, fired) = makeMonitor(mouthMoving: { true })
        let t0 = Date()
        // Not dictating, but the mouth is visibly moving — reading the question
        // aloud is the candidate's own voice, not background coaching.
        monitor.handle(rms: 0.05, at: t0)
        monitor.handle(rms: 0.05, at: t0.addingTimeInterval(6))
        monitor.handle(rms: 0.05, at: t0.addingTimeInterval(12))
        XCTAssertTrue(fired().isEmpty)
    }

    func testUnknownMouthStateFallsBackToBackgroundAudioOnly() {
        let (monitor, fired) = makeMonitor(mouthMoving: { nil })
        let t0 = Date()
        monitor.handle(rms: 0.05, at: t0)
        monitor.handle(rms: 0.05, at: t0.addingTimeInterval(5.5))
        // No face on camera → cannot claim "second voice"; the conservative
        // background-audio finding still fires.
        XCTAssertEqual(fired().count, 1)
        XCTAssertEqual(fired().first?.category, .backgroundAudio)
    }
}

// MARK: - Voice-mismatch state machine
//
// Exercises `handleVoiceSimilarity` directly with a synthetic similarity
// stream — no CoreML involved — so the sustain/refractory logic is testable
// without a bundled model or a live microphone, mirroring the rms-based
// tests above.
@MainActor
final class VoiceMismatchStateMachineTests: XCTestCase {
    private func makeMonitor() -> (AudioAnomalyMonitor, () -> [IntegrityFinding]) {
        let monitor = AudioAnomalyMonitor()
        var fired: [IntegrityFinding] = []
        monitor.onFinding = { fired.append($0) }
        return (monitor, { fired })
    }

    func testSingleLowWindowDoesNotFire() {
        let (monitor, fired) = makeMonitor()
        monitor.handleVoiceSimilarity(0.1, at: Date())
        XCTAssertTrue(fired().isEmpty, "one mismatched window alone must not fire")
    }

    func testTwoConsecutiveLowWindowsFireVoiceMismatch() {
        let (monitor, fired) = makeMonitor()
        let t0 = Date()
        monitor.handleVoiceSimilarity(0.1, at: t0)
        monitor.handleVoiceSimilarity(0.1, at: t0.addingTimeInterval(3))
        XCTAssertEqual(fired().count, 1)
        XCTAssertEqual(fired().first?.category, .voiceMismatch)
        XCTAssertEqual(fired().first?.severity, .high)
    }

    func testHighSimilarityWindowResetsTheStreak() {
        let (monitor, fired) = makeMonitor()
        let t0 = Date()
        monitor.handleVoiceSimilarity(0.1, at: t0)
        monitor.handleVoiceSimilarity(0.9, at: t0.addingTimeInterval(3))   // matches baseline — resets
        monitor.handleVoiceSimilarity(0.1, at: t0.addingTimeInterval(6))
        XCTAssertTrue(fired().isEmpty, "a matching window in between must reset the streak")
    }

    func testRefractoryPreventsImmediateReFire() {
        let (monitor, fired) = makeMonitor()
        let t0 = Date()
        monitor.handleVoiceSimilarity(0.1, at: t0)
        monitor.handleVoiceSimilarity(0.1, at: t0.addingTimeInterval(3))
        XCTAssertEqual(fired().count, 1)
        monitor.handleVoiceSimilarity(0.1, at: t0.addingTimeInterval(4))
        monitor.handleVoiceSimilarity(0.1, at: t0.addingTimeInterval(7))
        XCTAssertEqual(fired().count, 1, "within the 30 s refractory window: no re-fire")
    }

    func testVoiceMismatchIsHardEvidenceNotSoftBehaviour() {
        XCTAssertFalse(IntegrityScoring.softCategories.contains(.voiceMismatch))
        let score = IntegrityScoring.score(for: [
            IntegrityFinding(category: .voiceMismatch, severity: .high, detail: "x")
        ])
        XCTAssertEqual(score, 1.0 - Severity.high.penalty, accuracy: 1e-9)
    }
}

@MainActor
final class MouthActivityTests: XCTestCase {
    func testStillMouthReadsInactiveAndSpeechReadsActive() {
        let proctor = VisionProctor()
        let t0 = Date()
        // Still face: lip separation barely moves.
        for i in 0..<6 {
            proctor.updateMouthActivity(0.02 + Double(i % 2) * 0.005,
                                        at: t0.addingTimeInterval(Double(i) * 0.33))
        }
        XCTAssertEqual(proctor.isMouthActive, false)

        // Speech: separation swings well past the threshold.
        for i in 0..<6 {
            proctor.updateMouthActivity(i % 2 == 0 ? 0.05 : 0.25,
                                        at: t0.addingTimeInterval(2.0 + Double(i) * 0.33))
        }
        XCTAssertEqual(proctor.isMouthActive, true)
    }

    func testSignalResetsWhenFaceIsLost() {
        let proctor = VisionProctor()
        let t0 = Date()
        for i in 0..<6 {
            proctor.updateMouthActivity(0.02, at: t0.addingTimeInterval(Double(i) * 0.33))
        }
        XCTAssertNotNil(proctor.isMouthActive)
        proctor.suspendFaceSignals()
        XCTAssertNil(proctor.isMouthActive, "stale mouth state must not outlive the face")
    }
}

@MainActor
final class BlinkLivenessTests: XCTestCase {
    private func makeProctor() -> (VisionProctor, () -> [IntegrityFinding]) {
        let proctor = VisionProctor()
        var fired: [IntegrityFinding] = []
        proctor.onFinding = { fired.append($0) }
        return (proctor, { fired })
    }

    func testNoBlinkForSixtySecondsFiresLivenessAnomaly() {
        let (proctor, fired) = makeProctor()
        let t0 = Date()
        // A photo: constant EAR, never a blink, for 70 s at ~3 fps.
        for i in 0..<210 {
            proctor.updateBlinkLiveness(ear: 0.30, at: t0.addingTimeInterval(Double(i) * 0.33))
        }
        XCTAssertEqual(fired().count, 1)
        XCTAssertEqual(fired().first?.category, .livenessAnomaly)
    }

    func testRegularBlinkingNeverFires() {
        let (proctor, fired) = makeProctor()
        let t0 = Date()
        // A live face: EAR collapses briefly every ~5 s (blink at 60% below baseline).
        for i in 0..<210 {
            let blinkFrame = i % 15 == 0 && i > 0
            proctor.updateBlinkLiveness(ear: blinkFrame ? 0.10 : 0.30,
                                        at: t0.addingTimeInterval(Double(i) * 0.33))
        }
        XCTAssertTrue(fired().isEmpty)
        XCTAssertGreaterThan(proctor.blinkCount, 5)
    }

    func testGazeOffsetRatioTracksPupilPosition() {
        let eye: [CGPoint] = [
            CGPoint(x: 0.40, y: 0.50), CGPoint(x: 0.45, y: 0.52),
            CGPoint(x: 0.50, y: 0.50), CGPoint(x: 0.45, y: 0.48),
        ]
        // Pupil dead-centre → ~0. At the outer corner → ~±0.5.
        let centered = VisionProctor.gazeOffsetRatio(eyePoints: eye, pupil: CGPoint(x: 0.45, y: 0.50))!
        let hardRight = VisionProctor.gazeOffsetRatio(eyePoints: eye, pupil: CGPoint(x: 0.50, y: 0.50))!
        let hardLeft = VisionProctor.gazeOffsetRatio(eyePoints: eye, pupil: CGPoint(x: 0.40, y: 0.50))!
        XCTAssertEqual(centered, 0.0, accuracy: 1e-9)
        XCTAssertEqual(hardRight, 0.5, accuracy: 1e-9)
        XCTAssertEqual(hardLeft, -0.5, accuracy: 1e-9)
    }

    func testAspectRatioCollapsesOnBlink() {
        let open: [CGPoint] = [
            CGPoint(x: 0.0, y: 0.05), CGPoint(x: 0.5, y: 0.10),
            CGPoint(x: 1.0, y: 0.05), CGPoint(x: 0.5, y: 0.00),
        ]
        let closed: [CGPoint] = [
            CGPoint(x: 0.0, y: 0.05), CGPoint(x: 0.5, y: 0.06),
            CGPoint(x: 1.0, y: 0.05), CGPoint(x: 0.5, y: 0.04),
        ]
        let openEAR = VisionProctor.aspectRatio(of: open)!
        let closedEAR = VisionProctor.aspectRatio(of: closed)!
        XCTAssertLessThan(closedEAR, openEAR * 0.6)
    }
}

@MainActor
final class LivenessChallengeTests: XCTestCase {
    /// Yaw that satisfies the current prompt (sign follows the yaw>0 = right convention).
    private func compliantYaw(for state: VisionProctor.LivenessChallengeState) -> Double? {
        guard case .prompting(let turn, _, _) = state else { return nil }
        return turn == .right ? 0.5 : -0.5
    }

    func testFollowingBothPromptsPasses() {
        let proctor = VisionProctor()
        let t0 = Date()
        proctor.beginLivenessChallenge(at: t0)
        guard case .prompting(_, 1, 2) = proctor.challengeState else {
            return XCTFail("expected first prompt, got \(proctor.challengeState)")
        }
        proctor.updateLivenessChallenge(yaw: compliantYaw(for: proctor.challengeState)!,
                                        faceCount: 1, at: t0.addingTimeInterval(2))
        guard case .prompting(_, 2, 2) = proctor.challengeState else {
            return XCTFail("expected second prompt, got \(proctor.challengeState)")
        }
        proctor.updateLivenessChallenge(yaw: compliantYaw(for: proctor.challengeState)!,
                                        faceCount: 1, at: t0.addingTimeInterval(4))
        XCTAssertEqual(proctor.challengeState, .passed)
    }

    func testWrongDirectionDoesNotAdvance() {
        let proctor = VisionProctor()
        let t0 = Date()
        proctor.beginLivenessChallenge(at: t0)
        let wrongYaw = -compliantYaw(for: proctor.challengeState)!
        proctor.updateLivenessChallenge(yaw: wrongYaw, faceCount: 1, at: t0.addingTimeInterval(2))
        guard case .prompting(_, 1, _) = proctor.challengeState else {
            return XCTFail("wrong-direction turn must not advance the challenge")
        }
    }

    func testTimeoutFailsAndFiresFinding() {
        let proctor = VisionProctor()
        var fired: [IntegrityFinding] = []
        proctor.onFinding = { fired.append($0) }
        let t0 = Date()
        proctor.beginLivenessChallenge(at: t0)
        // Frontal face the whole time — prompt never satisfied, deadline passes.
        proctor.updateLivenessChallenge(yaw: 0.0, faceCount: 1, at: t0.addingTimeInterval(11))
        guard case .failed = proctor.challengeState else {
            return XCTFail("expected failure after timeout, got \(proctor.challengeState)")
        }
        XCTAssertEqual(fired.count, 1)
        XCTAssertEqual(fired.first?.category, .livenessAnomaly)
    }

    func testLostFaceDoesNotSatisfyPrompt() {
        let proctor = VisionProctor()
        let t0 = Date()
        proctor.beginLivenessChallenge(at: t0)
        // Compliant yaw but no face tracked (e.g. photo pulled away) — no credit.
        proctor.updateLivenessChallenge(yaw: compliantYaw(for: proctor.challengeState)!,
                                        faceCount: 0, at: t0.addingTimeInterval(2))
        guard case .prompting(_, 1, _) = proctor.challengeState else {
            return XCTFail("a frame without a tracked face must not advance the challenge")
        }
    }
}

final class VirtualAudioDeviceTests: XCTestCase {
    func testScanRunsAndDeviceEnumerationWorks() {
        // Machine-dependent, so only invariants: enumeration sees at least one
        // audio device on any Mac, and scan() completes without crashing.
        XCTAssertFalse(VirtualAudioDeviceDetector.allDeviceIDs().isEmpty)
        _ = VirtualAudioDeviceDetector().scan()
    }

    func testKnownVirtualNamesMatchRealProductNames() {
        XCTAssertTrue(VirtualAudioDeviceDetector.isKnownVirtualName("Camo Microphone"))
        XCTAssertTrue(VirtualAudioDeviceDetector.isKnownVirtualName("BlackHole 2ch"))
        XCTAssertFalse(VirtualAudioDeviceDetector.isKnownVirtualName("MacBook Pro Microphone"))
    }
}

final class VirtualCameraNameTests: XCTestCase {
    func testKnownVirtualNamesMatchRealProductNames() {
        XCTAssertTrue(VirtualCameraDetector.isKnownVirtualName("Camo Camera"))
        XCTAssertTrue(VirtualCameraDetector.isKnownVirtualName("OBS Virtual Camera"))
        XCTAssertFalse(VirtualCameraDetector.isKnownVirtualName("FaceTime HD Camera"))
    }
}

final class OverlayProcessInjectedBlocklistTests: XCTestCase {
    func testDefaultInitStillOnlyKnowsHardCodedNames() {
        // Backward compatibility: every existing call site (defaultDetectors(),
        // PreflightEvaluator, other tests) constructs OverlayProcessDetector()
        // with no arguments and must keep working unchanged.
        let detector = OverlayProcessDetector()
        _ = detector.scan()   // must not crash; real result is machine-dependent
    }

    func testScanRunsWithInjectedBlocklist() {
        // The injected names are machine-dependent to actually trigger (no
        // "evilcorp-overlay" process is running here), so this only proves
        // the merged-set scan path executes without crashing — the real
        // assertion is in `runEnvironmentDetectors`/PreflightEvaluator's
        // finding-driven tests, which don't touch live process enumeration.
        let detector = OverlayProcessDetector(
            extraBundleIDs: ["com.evilcorp.overlay"],
            extraProcessNames: ["evilcorp-overlay"]
        )
        _ = detector.scan()
    }
}

// MARK: - SpeakerEmbedder golden-vector validation
//
// The mel-filterbank frontend + ECAPA-TDNN are entirely inside the traced
// CoreML graph (see scripts/convert_speaker_model.py), so there is no
// hand-rolled Swift DSP to unit-test in isolation — the risk is instead
// "does the model actually run correctly under Swift's CoreML runtime,
// loaded the way SpeakerEmbedder loads it." These tests answer that
// directly against fixtures exported from the same Python conversion run
// (Tests/CrewUpCoreTests/Fixtures/speaker_golden.json + EcapaTDNN.mlpackage).

private struct SpeakerGolden: Decodable {
    struct Voice: Decodable { let waveform: [Float]; let embedding: [Float] }
    let sampleRate: Int
    let windowSamples: Int
    let embeddingDim: Int
    let voices: [String: Voice]
    let sameVoiceCosine: Float
    let differentVoiceCosine: Float
}

final class SpeakerEmbedderTests: XCTestCase {
    private static let golden: SpeakerGolden? = {
        guard let url = Bundle.module.url(
            forResource: "speaker_golden", withExtension: "json", subdirectory: "Fixtures")
            ?? Bundle.module.url(forResource: "speaker_golden", withExtension: "json"),
            let data = try? Data(contentsOf: url)
        else { return nil }
        return try? JSONDecoder().decode(SpeakerGolden.self, from: data)
    }()

    override func setUp() {
        super.setUp()
        guard SpeakerEmbedder.shared.modelURL == nil, !SpeakerEmbedder.shared.isAvailable else { return }
        SpeakerEmbedder.shared.modelURL = Bundle.module.url(
            forResource: "EcapaTDNN", withExtension: "mlpackage", subdirectory: "Fixtures")
            ?? Bundle.module.url(forResource: "EcapaTDNN", withExtension: "mlpackage")
        SpeakerEmbedder.shared.load()
    }

    func testFixtureShapeMatchesModelContract() throws {
        let golden = try XCTUnwrap(Self.golden, "speaker_golden.json fixture missing or malformed")
        XCTAssertEqual(golden.sampleRate, 16_000)
        XCTAssertEqual(golden.windowSamples, SpeakerEmbedder.windowSamples)
        XCTAssertEqual(golden.embeddingDim, 192)
        for voice in ["a", "a2", "b"] {
            XCTAssertEqual(golden.voices[voice]?.waveform.count, SpeakerEmbedder.windowSamples)
            XCTAssertEqual(golden.voices[voice]?.embedding.count, golden.embeddingDim)
        }
    }

    func testSwiftEmbeddingMatchesPythonGoldenEmbedding() throws {
        try XCTSkipUnless(SpeakerEmbedder.shared.isAvailable, "EcapaTDNN.mlpackage not bundled/loadable")
        let golden = try XCTUnwrap(Self.golden)
        for voice in ["a", "a2", "b"] {
            let fixture = try XCTUnwrap(golden.voices[voice])
            let embedding = try XCTUnwrap(
                SpeakerEmbedder.shared.embedding(waveform: fixture.waveform),
                "embedding() returned nil for voice \(voice)")
            let agreement = SpeakerEmbedder.cosineSimilarity(embedding, fixture.embedding)
            XCTAssertGreaterThan(agreement, 0.999,
                "voice \(voice): Swift-computed embedding diverges from the golden CoreML embedding (cos=\(agreement))")
        }
    }

    func testGoldenEmbeddingsSeparateSameVoiceFromDifferentVoice() throws {
        let golden = try XCTUnwrap(Self.golden)
        let a  = try XCTUnwrap(golden.voices["a"]).embedding
        let a2 = try XCTUnwrap(golden.voices["a2"]).embedding
        let b  = try XCTUnwrap(golden.voices["b"]).embedding

        let simSame = SpeakerEmbedder.cosineSimilarity(a, a2)
        let simDiff = SpeakerEmbedder.cosineSimilarity(a, b)
        XCTAssertEqual(simSame, golden.sameVoiceCosine, accuracy: 1e-3)
        XCTAssertEqual(simDiff, golden.differentVoiceCosine, accuracy: 1e-3)
        XCTAssertGreaterThan(simSame, simDiff)
    }

    func testEnrollmentAndBaselineComparison() throws {
        try XCTSkipUnless(SpeakerEmbedder.shared.isAvailable, "EcapaTDNN.mlpackage not bundled/loadable")
        let golden = try XCTUnwrap(Self.golden)
        SpeakerEmbedder.shared.resetBaseline()
        defer { SpeakerEmbedder.shared.resetBaseline() }

        let a  = try XCTUnwrap(golden.voices["a"])
        let a2 = try XCTUnwrap(golden.voices["a2"])
        let b  = try XCTUnwrap(golden.voices["b"])

        XCTAssertTrue(SpeakerEmbedder.shared.enroll(waveform: a.waveform))
        XCTAssertTrue(SpeakerEmbedder.shared.isEnrolled)

        let sameSpeakerSim = try XCTUnwrap(SpeakerEmbedder.shared.compareToBaseline(waveform: a2.waveform))
        let diffSpeakerSim = try XCTUnwrap(SpeakerEmbedder.shared.compareToBaseline(waveform: b.waveform))
        XCTAssertGreaterThan(sameSpeakerSim, SpeakerEmbedder.shared.similarityThreshold)
        XCTAssertLessThan(diffSpeakerSim, sameSpeakerSim)
    }

    func testWrongLengthWaveformReturnsNil() {
        XCTAssertNil(SpeakerEmbedder.shared.embedding(waveform: [Float](repeating: 0, count: 100)))
    }
}

final class BluetoothDeviceTests: XCTestCase {
    func testConnectedDeviceIsFlagged() {
        let detector = BluetoothDeviceDetector(connectedDeviceNames: { ["WH-XB900N"] })
        let findings = detector.scan()
        XCTAssertEqual(findings.count, 1)
        XCTAssertEqual(findings.first?.category, .bluetoothDevice)
        XCTAssertEqual(findings.first?.severity, .medium)
        XCTAssertTrue(findings.first?.detail.contains("WH-XB900N") == true)
    }

    func testNoConnectedDevicesProducesNoFindings() {
        XCTAssertTrue(BluetoothDeviceDetector(connectedDeviceNames: { [] }).scan().isEmpty)
    }

    func testRealSystemEnumerationDoesNotCrash() {
        // Machine-dependent (may or may not have a connected device), so the only
        // invariant is that the real IOBluetooth path runs without crashing.
        _ = BluetoothDeviceDetector.systemConnectedDeviceNames()
        _ = BluetoothDeviceDetector().scan()
    }

    func testBluetoothIsHardEvidenceNotSoftBehaviour() {
        // A device/tooling signal, not ambiguous behaviour: it must sit outside
        // the soft cap so it keeps full weight and can contribute to auto-reject.
        XCTAssertFalse(IntegrityScoring.softCategories.contains(.bluetoothDevice))
        let score = IntegrityScoring.score(for: [
            IntegrityFinding(category: .bluetoothDevice, severity: .medium, detail: "x")
        ])
        XCTAssertEqual(score, 1.0 - Severity.medium.penalty, accuracy: 1e-9)
    }
}

final class PreflightEvaluatorTests: XCTestCase {
    private func check(_ checks: [PreflightCheck], _ id: String) -> PreflightCheck {
        checks.first { $0.id == id }!
    }

    func testCleanEnvironmentPassesEveryCheck() {
        let checks = PreflightEvaluator.evaluate(findings: [])
        XCTAssertTrue(checks.allSatisfy { $0.status == .pass })
        XCTAssertTrue(PreflightEvaluator.canProceed(checks))
    }

    func testHighSeverityFindingBlocksItsCheckAndTheGate() {
        let checks = PreflightEvaluator.evaluate(findings: [
            IntegrityFinding(category: .virtualMachine, severity: .high, detail: "VM")
        ])
        XCTAssertEqual(check(checks, "vm").status, .blocked)
        XCTAssertFalse(PreflightEvaluator.canProceed(checks))
    }

    func testMediumBluetoothWarnsButDoesNotBlockTheGate() {
        let checks = PreflightEvaluator.evaluate(findings: [
            IntegrityFinding(category: .bluetoothDevice, severity: .medium, detail: "WH-XB900N")
        ])
        let bt = check(checks, "bluetooth")
        XCTAssertEqual(bt.status, .warn)
        XCTAssertEqual(bt.detail, "WH-XB900N")
        XCTAssertTrue(PreflightEvaluator.canProceed(checks))
    }

    func testWorstSeverityPerCheckWins() {
        let checks = PreflightEvaluator.evaluate(findings: [
            IntegrityFinding(category: .screenSharing, severity: .medium, detail: "zoom on screen"),
            IntegrityFinding(category: .screenSharing, severity: .high,   detail: "screencaptured running"),
        ])
        XCTAssertEqual(check(checks, "screenshare").status, .blocked)
    }

    func testRealEnvironmentScanProducesOneCheckPerSpec() {
        // Machine-dependent statuses, so the invariant is only shape: every spec
        // resolves to exactly one check and the scan does not crash.
        let checks = PreflightEvaluator.evaluateEnvironment()
        XCTAssertEqual(checks.count, PreflightEvaluator.specs.count)
    }
}

// MARK: - SessionToken / crewup-server wire-format interop
//
// This exact base64url string was generated by Python (json.dumps with
// sort_keys + separators=(',',':'), base64.urlsafe_b64encode, '=' stripped;
// see crewup-server's session-issuance code) — not reproduced from Swift.
// It pins the cross-language contract: date format (no fractional seconds,
// literal "Z"), lowercase UUIDs, and the additive reportEndpoint/orgID
// fields a platform-issued token carries that an offline token doesn't.
final class SessionTokenInteropTests: XCTestCase {
    static let pythonGeneratedToken =
        "eyJjcmVhdGVkQXQiOiIyMDI2LTA3LTIwVDE2OjQ4OjQ0WiIsIm9yZ0lEIjoiZjI5YTU1MjctZDU2MS00ZGE5LTg0M2YtMjBjOGI0YjNiZDY0IiwicmVwb3J0RW5kcG9pbnQiOiJodHRwczovL2FwaS5jcmV3dXAuZXhhbXBsZS92MS9yZXBvcnRzIiwicm9sZSI6eyJjb21wZXRlbmNpZXMiOlsiU1FMIiwiU3lzdGVtIERlc2lnbiJdLCJjb250ZXh0IjoiU2VyaWVzIEIgZmludGVjaCIsImlkIjoiMGE2NjA0MTMtZDFlNi00MTViLTlmYmQtNWI3M2I2NDU0MzE5Iiwic2VuaW9yaXR5IjoiU2VuaW9yIFx1MDBiNyBMNSIsInRpdGxlIjoiQmFja2VuZCBFbmdpbmVlciJ9LCJzZXNzaW9uSUQiOiIyY2IwZGJmZC1jOGVhLTRlZGEtOTkyMi02NTU5ZWM5ZWE2YWEifQ"

    func testDecodesAPythonIssuedToken() throws {
        let token = try SessionToken.decode(Self.pythonGeneratedToken)
        XCTAssertEqual(token.sessionID.uuidString.lowercased(), "2cb0dbfd-c8ea-4eda-9922-6559ec9ea6aa")
        XCTAssertEqual(token.orgID?.uuidString.lowercased(), "f29a5527-d561-4da9-843f-20c8b4b3bd64")
        XCTAssertEqual(token.reportEndpoint, "https://api.crewup.example/v1/reports")
        XCTAssertEqual(token.role.title, "Backend Engineer")
        XCTAssertEqual(token.role.seniority, "Senior · L5")
        XCTAssertEqual(token.role.competencies, ["SQL", "System Design"])
        XCTAssertEqual(token.role.context, "Series B fintech")
    }

    func testOfflineTokenWithoutPlatformFieldsStillDecodes() throws {
        // Pre-platform tokens (skipToSetup / an older app) have no
        // reportEndpoint or orgID at all — the additive fields must default
        // to nil, not fail decoding.
        let role = Role(title: "iOS Engineer", competencies: ["Swift", "UIKit"])
        let offline = SessionToken(role: role)
        let encoded = try offline.encode()
        let decoded = try SessionToken.decode(encoded)
        XCTAssertNil(decoded.reportEndpoint)
        XCTAssertNil(decoded.orgID)
        XCTAssertEqual(decoded.role.title, "iOS Engineer")
    }
}

final class LocalScoringTests: XCTestCase {
    func testEmptyAnswerScoresZero() async throws {
        let s = StubLocalInferenceService()
        let score = try await s.scoreAnswer("", competency: "SQL")
        XCTAssertEqual(score, 0.0)
    }

    func testRelevantAnswerScoresHigherThanIrrelevant() async throws {
        let s = StubLocalInferenceService()
        let onTopic = try await s.scoreAnswer(
            "I designed SQL schemas with indexes and used joins and transactions for consistency across tables.",
            competency: "SQL")
        let offTopic = try await s.scoreAnswer("I like pizza and walks.", competency: "SQL")
        XCTAssertGreaterThan(onTopic, offTopic)
    }
}

// MARK: - Live overlay blocklist wiring

final class BlocklistFetcherTests: XCTestCase {
    func testDerivesBlocklistURLFromReportsEndpoint() {
        let url = BlocklistFetcher.blocklistURL(from: "http://127.0.0.1:8199/reports")
        XCTAssertEqual(url?.absoluteString, "http://127.0.0.1:8199/blocklist")
    }

    func testDerivesBlocklistURLFromHTTPSEndpointWithPath() {
        let url = BlocklistFetcher.blocklistURL(from: "https://crewup.example.com/api/reports")
        XCTAssertEqual(url?.absoluteString, "https://crewup.example.com/api/blocklist")
    }

    func testMalformedEndpointReturnsNil() {
        XCTAssertNil(BlocklistFetcher.blocklistURL(from: ""))
    }

    func testFetchFromUnreachableHostReturnsNilRatherThanThrowing() async {
        // No server listening on this port — proves the best-effort contract:
        // a failed fetch degrades to nil, never surfaced as an error, matching
        // every other optional capability in this app.
        let result = await BlocklistFetcher.fetch(from: "http://127.0.0.1:1/reports")
        XCTAssertNil(result)
    }
}

final class IntegrityMonitorOverlayBlocklistTests: XCTestCase {
    @MainActor
    func testApplyOverlayBlocklistDoesNotCrashBeforeStart() {
        let monitor = IntegrityMonitor()
        monitor.applyOverlayBlocklist(OverlayBlocklist(bundleIDs: ["com.evilcorp.overlay"], processNames: ["evilcorp-overlay"]))
        // Real detection is machine-dependent (no such process is actually
        // running here) — same limitation OverlayProcessInjectedBlocklistTests
        // already documents. This proves the swap itself is safe.
    }

    @MainActor
    func testApplyNilClearsBackToOfflineDefaults() {
        let monitor = IntegrityMonitor()
        monitor.applyOverlayBlocklist(OverlayBlocklist(bundleIDs: ["com.evilcorp.overlay"], processNames: []))
        monitor.applyOverlayBlocklist(nil)
        // Must not crash, and must leave the overlay detector in place —
        // covers the per-session reset path (prepareSession/skipToSetup).
    }
}

final class PreflightEvaluatorServerBlocklistTests: XCTestCase {
    func testDefaultParameterStillMatchesNoBlocklistBehavior() {
        // Backward compatibility: every pre-existing call site
        // (RoleSetupView before this change, other tests) calls
        // evaluateEnvironment() with no arguments and must keep working.
        _ = PreflightEvaluator.evaluateEnvironment()
    }

    func testEvaluateEnvironmentAcceptsAServerBlocklistWithoutCrashing() {
        let blocklist = OverlayBlocklist(bundleIDs: ["com.evilcorp.overlay"], processNames: ["evilcorp-overlay"])
        let checks = PreflightEvaluator.evaluateEnvironment(serverBlocklist: blocklist)
        XCTAssertNotNil(checks.first { $0.id == "apps" })
    }
}
