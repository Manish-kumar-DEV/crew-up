import Foundation

/// Describes one downloadable ASR model the user can choose from.
public struct ASRModel: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let displayName: String
    public let tagline: String       // one-liner shown below the picker
    public let sizeMB: Int
    public let kind: Kind
    public let whisperModelName: String?   // non-nil only for .whisper kind

    public enum Kind: Equatable, Hashable, Sendable {
        case parakeet       // ParakeetStreamingASR — English, streaming + EOU
        case nemotron       // NemotronStreamingASR — 76 languages, streaming
        case parakeetTDT    // ParakeetASR TDT v3 — English, CoreML batch
        case qwen3          // Qwen3ASR 0.6B MLX — multilingual, VAD batch
        case omnilingual    // OmnilingualASR 300M — 1,672 languages, CoreML batch
        case whisper        // WhisperKit — batch (transcription appears after stop)
    }

    /// All available models, ordered by recommended priority.
    public static let catalog: [ASRModel] = [
        ASRModel(
            id: "parakeet-eou-120m",
            displayName: "Parakeet EOU 120M INT8",
            tagline: "English · ~60 MB · live words, auto sentence detection, CoreML INT8",
            sizeMB: 60, kind: .parakeet, whisperModelName: nil
        ),
        ASRModel(
            id: "nemotron-3.5-0.6b",
            displayName: "Nemotron 3.5 ASR 0.6B INT8",
            tagline: "76 languages · ~350 MB · live streaming, CoreML INT8",
            sizeMB: 350, kind: .nemotron, whisperModelName: nil
        ),
        ASRModel(
            id: "parakeet-tdt-v3",
            displayName: "Parakeet TDT v3",
            tagline: "English · ~300 MB · appears after stop, CoreML INT8",
            sizeMB: 300, kind: .parakeetTDT, whisperModelName: nil
        ),
        ASRModel(
            id: "qwen3-asr-0.6b",
            displayName: "Qwen3-ASR 0.6B",
            tagline: "Multilingual · ~300 MB · appears after stop, MLX 4-bit",
            sizeMB: 300, kind: .qwen3, whisperModelName: nil
        ),
        ASRModel(
            id: "omnilingual-300m",
            displayName: "Omnilingual ASR 300M",
            tagline: "1,672 languages · ~180 MB · appears after stop, CoreML INT8",
            sizeMB: 180, kind: .omnilingual, whisperModelName: nil
        ),
        ASRModel(
            id: "whisper-tiny-en",
            displayName: "Whisper Tiny.en",
            tagline: "English · ~75 MB · appears after stop",
            sizeMB: 75, kind: .whisper, whisperModelName: "openai_whisper-tiny.en"
        ),
        ASRModel(
            id: "whisper-base-en",
            displayName: "Whisper Base.en",
            tagline: "English · ~150 MB · appears after stop",
            sizeMB: 150, kind: .whisper, whisperModelName: "openai_whisper-base.en"
        ),
        ASRModel(
            id: "whisper-small-en",
            displayName: "Whisper Small.en",
            tagline: "English · ~480 MB · appears after stop",
            sizeMB: 480, kind: .whisper, whisperModelName: "openai_whisper-small.en"
        ),
        ASRModel(
            id: "distil-whisper-large-v3",
            displayName: "Distil-Whisper Large v3",
            tagline: "English · ~594 MB · appears after stop · strong technical jargon",
            sizeMB: 594, kind: .whisper,
            whisperModelName: "distil-whisper_distil-large-v3_594MB"
        ),
        ASRModel(
            id: "whisper-large-v3-q",
            displayName: "Whisper Large v3 (Quantized) ⭐",
            tagline: "Multilingual · ~626 MB · appears after stop · best accuracy, technical terms",
            sizeMB: 626, kind: .whisper,
            whisperModelName: "openai_whisper-large-v3-v20240930_626MB"
        ),
        ASRModel(
            id: "whisper-large-v3-turbo",
            displayName: "Whisper Large v3 Turbo",
            tagline: "Multilingual · ~954 MB · appears after stop · fast + accurate",
            sizeMB: 954, kind: .whisper,
            whisperModelName: "openai_whisper-large-v3_turbo_954MB"
        ),
        ASRModel(
            id: "whisper-large-v3",
            displayName: "Whisper Large v3 (Full)",
            tagline: "Multilingual · ~947 MB · appears after stop · maximum accuracy",
            sizeMB: 947, kind: .whisper,
            whisperModelName: "openai_whisper-large-v3_947MB"
        ),
    ]

    public static var defaultModel: ASRModel { catalog[0] }

    public static func find(id: String) -> ASRModel {
        catalog.first { $0.id == id } ?? defaultModel
    }
}
