import Foundation

/// A role a candidate is screening for. The interview engine uses `competencies`
/// to seed opening questions and to judge whether answers clear the basic bar.
public struct Role: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public var title: String
    public var seniority: String
    /// Plain-language skills/areas the screen should probe, e.g. ["REST APIs", "SQL", "system design"].
    public var competencies: [String]
    /// Optional free-text context from the company (team, stack, must-haves).
    public var context: String

    public init(
        id: UUID = UUID(),
        title: String,
        seniority: String = "mid-level",
        competencies: [String],
        context: String = ""
    ) {
        self.id = id
        self.title = title
        self.seniority = seniority
        self.competencies = competencies
        self.context = context
    }
}

/// A single question put to the candidate. `kind` distinguishes a planned opener
/// from a live follow-up generated off the candidate's own last answer — the
/// follow-up is the anti-overlay weapon (an overlay can answer the opener; it
/// cannot carry a follow-up on what was just said).
public struct Question: Identifiable, Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case opener
        case followUp
    }

    public let id: UUID
    public var kind: Kind
    public var text: String
    /// Which competency this question targets, if any.
    public var competency: String?

    public init(id: UUID = UUID(), kind: Kind, text: String, competency: String? = nil) {
        self.id = id
        self.kind = kind
        self.text = text
        self.competency = competency
    }
}

/// The candidate's response to a question, plus the on-device assessment of it.
public struct Answer: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public var questionID: UUID
    public var transcript: String
    /// 0.0–1.0 local relevance/depth estimate from the on-device model.
    public var localScore: Double
    /// Seconds from question shown to answer submitted — abnormally fast,
    /// polished answers are a soft cheating signal.
    public var responseLatency: TimeInterval

    public init(
        id: UUID = UUID(),
        questionID: UUID,
        transcript: String,
        localScore: Double,
        responseLatency: TimeInterval
    ) {
        self.id = id
        self.questionID = questionID
        self.transcript = transcript
        self.localScore = localScore
        self.responseLatency = responseLatency
    }
}

/// One exchange in the interview transcript.
public struct Exchange: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public var question: Question
    public var answer: Answer?

    public init(id: UUID = UUID(), question: Question, answer: Answer? = nil) {
        self.id = id
        self.question = question
        self.answer = answer
    }
}

/// The output of a completed screen: did the candidate clear basic role
/// knowledge, plus the integrity signal gathered during the session.
public struct ScreeningReport: Identifiable, Codable, Sendable {
    public enum Recommendation: String, Codable, Sendable {
        case advance
        case review
        case reject
    }

    public let id: UUID
    public var role: Role
    public var exchanges: [Exchange]
    public var knowledgeScore: Double      // 0.0–1.0, aggregate competency coverage
    public var integrityScore: Double      // 0.0–1.0, 1.0 = clean
    public var integrityFindings: [IntegrityFinding]
    public var recommendation: Recommendation
    public var summary: String
    public var createdAt: Date
    /// Set when the candidate started with an interviewer-generated session token.
    /// Lets the interviewer match this report to a specific session they created.
    public var sessionID: UUID?

    public init(
        id: UUID = UUID(),
        role: Role,
        exchanges: [Exchange],
        knowledgeScore: Double,
        integrityScore: Double,
        integrityFindings: [IntegrityFinding],
        recommendation: Recommendation,
        summary: String,
        createdAt: Date = Date(),
        sessionID: UUID? = nil
    ) {
        self.id = id
        self.role = role
        self.exchanges = exchanges
        self.knowledgeScore = knowledgeScore
        self.integrityScore = integrityScore
        self.integrityFindings = integrityFindings
        self.recommendation = recommendation
        self.summary = summary
        self.createdAt = createdAt
        self.sessionID = sessionID
    }
}
