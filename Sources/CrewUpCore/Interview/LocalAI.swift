import Foundation

/// On-device inference surface. Decided direction (2026-06-13): **Apple's Speech
/// framework** handles transcription on device (native mic + speech-recognition
/// permission prompts, no model downloads), and **Claude** handles answer scoring
/// and adaptive question generation (see `ClaudeClient` / `InterviewEngine`). The
/// `scoreAnswer` heuristic below remains as the offline fallback when no API key
/// is present.
///
/// ## Next: Apple Speech transcription
/// Implement `AppleSpeechInferenceService` conforming to this protocol:
///   - `transcribe`: use `SpeechTranscriber` / `SpeechAnalyzer` (macOS 26+) — or
///     `SFSpeechRecognizer` as a fallback — with `requiresOnDeviceRecognition`.
///     This requires a bundled `.app` carrying `NSSpeechRecognitionUsageDescription`
///     and `NSMicrophoneUsageDescription` so TCC can prompt.
///   - `scoreAnswer`: keep the heuristic (offline fallback) or delegate to Claude.
/// Inject it wherever `StubLocalInferenceService()` is constructed.
///
/// MLX is deliberately NOT a dependency: it's Apple-Silicon-only and adds model
/// management for no slice-1 benefit. Revisit only if fully-offline custom-model
/// scoring becomes a hard requirement — the protocol makes that a one-file swap.
public protocol LocalInferenceService: Sendable {
    /// Transcribe captured interview audio to text, entirely on device.
    func transcribe(audio: Data) async throws -> String

    /// Estimate, on device, how well an answer addresses a competency.
    /// Returns 0.0–1.0. Used for the live signal and as input to the report.
    func scoreAnswer(_ transcript: String, competency: String?) async throws -> Double
}

/// Heuristic, dependency-free implementation so the app runs end-to-end before
/// MLX is wired in. The scoring is deliberately simple — length, lexical
/// diversity, and competency-term overlap — and clearly labelled as a stand-in.
public struct StubLocalInferenceService: LocalInferenceService {
    public init() {}

    public func transcribe(audio: Data) async throws -> String {
        // No on-device ASR yet; the UI collects typed answers in slice 1.
        // Returns empty so callers fall back to the typed transcript.
        ""
    }

    public func scoreAnswer(_ transcript: String, competency: String?) async throws -> Double {
        let words = transcript
            .lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
        guard !words.isEmpty else { return 0.0 }

        // Depth proxy: longer, less repetitive answers score higher, saturating.
        let lengthScore = min(1.0, Double(words.count) / 80.0)
        let diversity = Double(Set(words).count) / Double(words.count)

        // Relevance proxy: does the answer touch the competency it was asked about?
        var relevance = 0.5
        if let competency = competency?.lowercased(), !competency.isEmpty {
            let terms = competency.split { !$0.isLetter && !$0.isNumber }.map(String.init)
            let hits = terms.filter { term in words.contains(where: { $0.contains(term) }) }
            relevance = terms.isEmpty ? 0.5 : Double(hits.count) / Double(terms.count)
        }

        return max(0.0, min(1.0, 0.45 * lengthScore + 0.20 * diversity + 0.35 * relevance))
    }
}
