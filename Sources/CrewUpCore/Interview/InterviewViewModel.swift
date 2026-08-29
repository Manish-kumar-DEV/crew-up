import Foundation
import Combine

/// Drives the screening UI through its phases and ties the interview engine to
/// the live integrity monitor.
@MainActor
public final class InterviewViewModel: ObservableObject {
    public enum Phase: Equatable {
        case landing       // entry point: candidate enters session code
        case setup         // environment checks + camera
        case interviewing
        case finalizing
        case complete
    }

    @Published public private(set) var phase: Phase = .landing
    @Published public private(set) var role: Role?
    @Published public private(set) var currentQuestion: Question?
    @Published public private(set) var exchanges: [Exchange] = []
    @Published public private(set) var report: ScreeningReport?
    @Published public var draftAnswer: String = ""
    @Published public private(set) var isAwaitingEngine = false
    /// Whether adaptive questions/scoring are coming from Claude (cloud) vs the
    /// offline fallback. Set when a screening starts.
    @Published public private(set) var usesCloudAI = false
    /// Session ID from an interviewer-generated token, if the candidate joined
    /// via a session code. Carried into the final report for chain-of-custody.
    @Published public private(set) var activeSessionID: UUID?
    /// Role pre-loaded from a session token. RoleSetupView reads this on appear
    /// to pre-fill its fields; nil when the candidate skips the code step.
    @Published public private(set) var pendingRole: Role?
    @Published public private(set) var pendingSessionID: UUID?
    /// Where to POST the signed report, carried from a platform-issued
    /// session token. Nil for offline/skipToSetup sessions — upload is
    /// simply skipped, the same degrade-gracefully pattern as everything
    /// else that depends on an optional capability.
    @Published public private(set) var pendingReportEndpoint: String?
    /// Org-updatable overlay-tool names fetched from crewup-server's
    /// `GET /blocklist` once `reportEndpoint` is known. Nil until the fetch
    /// resolves (or for offline/skipToSetup sessions, permanently) — reads
    /// of this everywhere degrade to the hard-coded offline list, same as
    /// every other optional capability here.
    @Published public private(set) var serverBlocklist: OverlayBlocklist?

    public enum UploadState: Equatable {
        case idle
        case uploading
        case succeeded
        case failed(String)
    }
    @Published public private(set) var uploadState: UploadState = .idle

    public let integrity: IntegrityMonitor
    private var engine: InterviewEngine
    private var activeReportEndpoint: String?

    private var pending: [Question] = []
    private var followedUp = Set<UUID>()
    private var questionShownAt = Date()

    public nonisolated init(
        engine: InterviewEngine = InterviewEngine(),
        integrity: IntegrityMonitor = IntegrityMonitor()
    ) {
        self.engine = engine
        self.integrity = integrity
    }

    /// Live view of the session integrity score for the UI badge.
    public var integrityScore: Double { integrity.integrityScore }

    /// Called from LandingView when a valid session token is decoded.
    /// Stores the role and session ID so RoleSetupView can pre-fill its fields.
    public func prepareSession(role: Role, sessionID: UUID? = nil, reportEndpoint: String? = nil) {
        pendingRole      = role
        pendingSessionID = sessionID
        pendingReportEndpoint = reportEndpoint
        serverBlocklist  = nil
        phase            = .setup

        // Clear any blocklist a previous session on this running app fetched —
        // it must not leak into this one, offline or otherwise (mirrors
        // SpeakerEmbedder.resetBaseline()'s per-session reset, same reasoning).
        integrity.applyOverlayBlocklist(nil)

        // Fire-and-forget: pre-flight (permissions, ID upload, liveness) takes
        // far longer than one HTTP round trip, so this almost always resolves
        // before "Begin interview" is tapped. `applyOverlayBlocklist` is safe
        // to call whether or not the live monitor has started yet.
        if let reportEndpoint {
            Task {
                guard let blocklist = await BlocklistFetcher.fetch(from: reportEndpoint) else { return }
                serverBlocklist = blocklist
                integrity.applyOverlayBlocklist(blocklist)
            }
        }
    }

    /// Skips code entry — goes straight to setup with no pre-filled role.
    /// Used for dev/testing; not surfaced prominently in production UI.
    public func skipToSetup() {
        pendingRole      = nil
        pendingSessionID = nil
        pendingReportEndpoint = nil
        serverBlocklist  = nil
        integrity.applyOverlayBlocklist(nil)
        phase            = .setup
    }

    /// Returns to the landing screen. Called after the report is dismissed or
    /// when the candidate wants to start a new session.
    public func restart() {
        pendingRole      = nil
        pendingSessionID = nil
        pendingReportEndpoint = nil
        report           = nil
        exchanges        = []
        role             = nil
        uploadState      = .idle
        phase            = .landing
    }

    public func start(role: Role, sessionID: UUID? = nil) async {
        self.role = role
        activeSessionID = sessionID
        activeReportEndpoint = pendingReportEndpoint
        exchanges = []
        followedUp = []
        report = nil
        phase = .interviewing

        // Rebuild the engine so a key set via Settings after launch is honored,
        // and surface which AI is actually in play.
        let claude = ClaudeClient()
        usesCloudAI = claude.isConfigured
        engine = InterviewEngine(claude: claude)

        integrity.start()

        isAwaitingEngine = true
        pending = await engine.openingQuestions(for: role)
        isAwaitingEngine = false
        advance()
    }

    /// Submit the current draft answer, score it, optionally insert a follow-up,
    /// and move on.
    public func submitAnswer() async {
        guard let role, let question = currentQuestion else { return }
        let text = draftAnswer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        let latency = Date().timeIntervalSince(questionShownAt)
        flagSuspiciouslyFastAnswer(latency: latency, answerLength: text.count)

        isAwaitingEngine = true
        let answer = await engine.score(
            answerText: text,
            competency: question.competency,
            latency: latency,
            questionID: question.id
        )
        exchanges.append(Exchange(question: question, answer: answer))
        draftAnswer = ""

        let shouldFollowUp = question.kind == .opener
            && !followedUp.contains(question.id)
            && followedUp.count < exchanges.count
        if shouldFollowUp { followedUp.insert(question.id) }

        // Start the authenticity check immediately so it runs concurrently with
        // follow-up generation — both are Claude calls and can overlap.
        async let authenticityTask = engine.checkAnswerAuthenticity(
            answerText: text,
            competency: question.competency,
            questionText: question.text
        )

        if shouldFollowUp,
           let followUp = await engine.followUp(role: role, previousQuestion: question, previousAnswer: answer) {
            pending.insert(followUp, at: 0)
        }

        if let finding = await authenticityTask { integrity.record(finding) }

        isAwaitingEngine = false
        advance()
    }

    public func finish() async {
        guard let role else { return }
        phase = .finalizing
        integrity.stop()
        isAwaitingEngine = true
        report = await engine.finalize(role: role, exchanges: exchanges, integrityFindings: integrity.findings)
        report?.sessionID = activeSessionID
        isAwaitingEngine = false
        // Local save is always the source of truth (offline-first) — it
        // happens before, and independently of, any upload attempt below.
        if let r = report { try? ReportStore.shared.save(r) }
        phase = .complete

        if let r = report, let endpoint = activeReportEndpoint {
            uploadState = .uploading
            switch await ReportUploader.upload(r, to: endpoint) {
            case .success:
                uploadState = .succeeded
            case .failure(let error):
                uploadState = .failed(error.localizedDescription)
            }
        }
    }

    private func advance() {
        if pending.isEmpty {
            currentQuestion = nil
            Task { await finish() }
            return
        }
        currentQuestion = pending.removeFirst()
        questionShownAt = Date()
    }

    private func flagSuspiciouslyFastAnswer(latency: TimeInterval, answerLength: Int) {
        // A long, polished answer delivered almost instantly is a soft signal
        // that it was staged/pasted rather than reasoned out loud.
        guard latency < 4.0, answerLength > 240 else { return }
        integrity.record(IntegrityFinding(
            category: .clipboardActivity,
            severity: .low,
            detail: "Long answer (\(answerLength) chars) submitted in \(String(format: "%.1f", latency))s"
        ))
    }
}
