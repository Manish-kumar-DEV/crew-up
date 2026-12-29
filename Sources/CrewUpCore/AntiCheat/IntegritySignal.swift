import Foundation

/// Severity of an integrity finding. Drives how much a finding deducts from the
/// session integrity score.
public enum Severity: String, Codable, Sendable, CaseIterable, Comparable {
    case info       // contextual, no deduction on its own
    case low
    case medium
    case high
    case critical

    /// Weight removed from a perfect (1.0) integrity score per active finding.
    public var penalty: Double {
        switch self {
        case .info:     return 0.0
        case .low:      return 0.05
        case .medium:   return 0.15
        case .high:     return 0.35
        case .critical: return 0.70
        }
    }

    private var rank: Int { Severity.allCases.firstIndex(of: self)! }
    public static func < (lhs: Severity, rhs: Severity) -> Bool { lhs.rank < rhs.rank }
}

/// Category of integrity signal — mirrors the detector that produced it.
public enum IntegrityCategory: String, Codable, Sendable {
    case overlayProcess       // known overlay/cheat tool running (Cluely, Interview Coder, …)
    case screenSharing        // screen-recording / sharing session active
    case secondaryDisplay     // extra monitor attached
    case clipboardActivity    // paste during an answer
    case virtualMachine       // session running under a hypervisor
    case windowFocusLoss      // app lost focus mid-answer
    case faceAbsent           // candidate not visible in camera
    case multipleFaces        // additional person visible in frame
    case gazeDeviation        // sustained off-axis head pose (second screen / notes)
    case aiGeneratedAnswer    // transcript shows AI-generated or scripted response patterns
    case backgroundAudio      // sustained audio detected when candidate should be silent
    case identityMismatch     // face geometry diverged from the reference captured at session start
    case virtualCamera        // virtual/synthetic camera device present — feed can be pre-recorded
    case secondVoice          // speech while the candidate's mouth was still — another person speaking
    case livenessAnomaly      // no natural blinking — possible photo or replayed video feed
    case virtualAudio         // virtual/aggregate audio device — audio can be rerouted or synthetic
    case bluetoothDevice      // connected Bluetooth peripheral — a possible audio coaching channel
    case voiceMismatch        // live voice embedding diverged from the enrolled baseline — another speaker
}

/// A single observation made by the integrity layer during a session.
public struct IntegrityFinding: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public var category: IntegrityCategory
    public var severity: Severity
    public var detail: String
    public var observedAt: Date

    public init(
        id: UUID = UUID(),
        category: IntegrityCategory,
        severity: Severity,
        detail: String,
        observedAt: Date = Date()
    ) {
        self.id = id
        self.category = category
        self.severity = severity
        self.detail = detail
        self.observedAt = observedAt
    }
}

public enum IntegrityScoring {
    /// Categories that reflect ambiguous candidate *behaviour* — things an
    /// honest but nervous candidate plausibly produces (glancing away, a brief
    /// alt-tab, stretching out of frame) — as opposed to hard technical
    /// evidence of cheating tooling or deception.
    public static let softCategories: Set<IntegrityCategory> = [
        .gazeDeviation, .windowFocusLoss, .clipboardActivity,
        .backgroundAudio, .faceAbsent, .livenessAnomaly,
    ]

    /// Signals with no measured error rate on real candidates. They count fully
    /// towards the score, but `InterviewEngine.recommend` never auto-rejects
    /// because of them. Remove one only once its error rates are published in
    /// `eval/` and its cutoff was chosen from them.
    public static let unvalidatedCategories: Set<IntegrityCategory> = [
        .voiceMismatch, .aiGeneratedAnswer,
    ]

    /// Cap on the combined penalty from soft categories. Behavioural signals
    /// alone route the candidate to human review (score ≥ 0.55) but can never
    /// cross the auto-reject line (0.5) — only hard evidence (overlay tools,
    /// VM, virtual camera/audio, identity mismatch, second voice, …) can.
    public static let softPenaltyCap: Double = 0.45

    /// Collapse a set of findings into a 0.0–1.0 score (1.0 = clean).
    ///
    /// Penalties are de-duplicated by category — ten "secondary display" pings
    /// during one session is one problem, not ten — and we take the worst
    /// severity seen per category so a single momentary blip doesn't dominate.
    /// Soft (behavioural) categories are additionally capped as a group.
    public static func score(for findings: [IntegrityFinding]) -> Double {
        let worstByCategory = Dictionary(grouping: findings, by: \.category)
            .compactMapValues { $0.map(\.severity).max() }
        var hardPenalty = 0.0
        var softPenalty = 0.0
        for (category, severity) in worstByCategory {
            if softCategories.contains(category) {
                softPenalty += severity.penalty
            } else {
                hardPenalty += severity.penalty
            }
        }
        let totalPenalty = hardPenalty + min(softPenalty, softPenaltyCap)
        return max(0.0, min(1.0, 1.0 - totalPenalty))
    }
}
