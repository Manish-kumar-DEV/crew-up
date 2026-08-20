import CoreML
import Accelerate

/// On-device speaker embedding engine backed by a CoreML ECAPA-TDNN model —
/// the voice analogue of `FaceEmbedder`.
///
/// **To activate:** bundle `EcapaTDNN.mlpackage` (produced by
/// `scripts/convert_speaker_model.py`) and set `modelURL` from the app target,
/// the same dance as FaceEmbedder in CrewUpApp.
///
/// The model was traced with its mel-filterbank frontend *inside* the graph,
/// so the input is raw audio: exactly 3 seconds of 16 kHz mono float32
/// ([1 × 48000]), output a 192-dim embedding. No DSP happens in Swift — that
/// was the deliberate conversion choice, because a hand-rolled Swift fbank
/// matching speechbrain's would be the most error-prone part of the pipeline.
///
/// When no model is bundled, `isAvailable` is false and voice-identity
/// checking is silently off (the FaceEmbedder degradation pattern).
public final class SpeakerEmbedder: @unchecked Sendable {

    public static let shared = SpeakerEmbedder()

    // ── Configuration ────────────────────────────────────────────────────────

    public var modelName: String = "EcapaTDNN"

    /// Set before load() to skip the bundle search (app target does this via
    /// Bundle.module, which CrewUpCore cannot see).
    public var modelURL: URL? = nil

    /// The model's fixed input window: 3 s of 16 kHz mono.
    public static let sampleRate: Double = 16_000
    public static let windowSamples: Int = 48_000

    /// Cosine similarity floor for "same speaker". ECAPA-voxceleb same-speaker
    /// pairs typically score well above 0.5 and different speakers well below
    /// 0.35 on real speech; 0.40 splits the bands with margin. Calibrate
    /// against real sessions before trusting it for auto-reject-grade findings
    /// (the synthetic-voice fixtures cluster much higher than real speech).
    public var similarityThreshold: Float = 0.40

    // ── State ────────────────────────────────────────────────────────────────

    private var model: MLModel?
    private var inputFeatureName = "waveform"
    private var outputFeatureName = "embedding"
    private let lock = NSLock()

    /// Baseline embedding enrolled during setup; nil until enrollment.
    public private(set) var baseline: [Float]?

    public var isAvailable: Bool { lock.withLock { model != nil } }
    public var isEnrolled: Bool { lock.withLock { baseline != nil } }

    private init() {}

    // MARK: - Model loading (mirrors FaceEmbedder.load())

    public func load() {
        lock.lock(); defer { lock.unlock() }
        guard model == nil else { return }

        let url: URL
        if let explicit = modelURL {
            url = explicit
        } else {
            let name = modelName
            let extensions = ["mlmodelc", "mlpackage", "mlmodel"]
            var seen = Set<ObjectIdentifier>()
            let allBundles = ([Bundle.main] + Bundle.allBundles + Bundle.allFrameworks)
                .filter { seen.insert(ObjectIdentifier($0)).inserted }
            guard let found = allBundles.lazy.compactMap({ bundle in
                extensions.lazy.compactMap({ bundle.url(forResource: name, withExtension: $0) }).first
            }).first else {
                return
            }
            url = found
        }

        let compiledURL: URL
        do {
            compiledURL = url.pathExtension == "mlmodelc"
                ? url
                : try MLModel.compileModel(at: url)
        } catch {
            return
        }

        let cfg = MLModelConfiguration()
        cfg.computeUnits = .all
        guard let loaded = try? MLModel(contentsOf: compiledURL, configuration: cfg) else { return }

        if let n = loaded.modelDescription.inputDescriptionsByName.keys.first { inputFeatureName = n }
        if let n = loaded.modelDescription.outputDescriptionsByName.keys.first { outputFeatureName = n }
        model = loaded
    }

    // MARK: - Embedding

    /// Computes an L2-normalised 192-dim embedding for exactly
    /// `windowSamples` of 16 kHz mono audio. Safe to call from any queue.
    public func embedding(waveform: [Float]) -> [Float]? {
        guard waveform.count == Self.windowSamples,
              let m = lock.withLock({ model }) else { return nil }

        guard let tensor = try? MLMultiArray(
            shape: [1, Self.windowSamples as NSNumber], dataType: .float32
        ) else { return nil }
        let dst = tensor.dataPointer.assumingMemoryBound(to: Float32.self)
        waveform.withUnsafeBufferPointer { dst.update(from: $0.baseAddress!, count: $0.count) }

        guard let features = try? MLDictionaryFeatureProvider(
                dictionary: [inputFeatureName: MLFeatureValue(multiArray: tensor)]),
              let prediction = try? m.prediction(from: features),
              let arr = prediction.featureValue(for: outputFeatureName)?.multiArrayValue
        else { return nil }

        let raw = (0..<arr.count).map { Float(truncating: arr[$0]) }
        return l2Normalize(raw)
    }

    /// Cosine similarity between two L2-normalised embeddings (dot product).
    public static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return -1 }
        var result: Float = 0
        vDSP_dotpr(a, 1, b, 1, &result, vDSP_Length(a.count))
        return result
    }

    // MARK: - Baseline enrollment

    /// Enrolls the candidate's voice baseline from a 3 s window captured
    /// during setup. Returns false when the model is unavailable or the
    /// window has the wrong length.
    public func enroll(waveform: [Float]) -> Bool {
        guard let emb = embedding(waveform: waveform) else { return false }
        lock.withLock { baseline = emb }
        return true
    }

    /// Similarity of a live window against the enrolled baseline; nil when
    /// not enrolled or the model is unavailable.
    public func compareToBaseline(waveform: [Float]) -> Float? {
        guard let base = lock.withLock({ baseline }),
              let emb = embedding(waveform: waveform) else { return nil }
        return Self.cosineSimilarity(base, emb)
    }

    /// Clears the baseline between sessions (a new candidate must re-enroll).
    public func resetBaseline() {
        lock.withLock { baseline = nil }
    }

    // MARK: - L2 normalisation

    private func l2Normalize(_ v: [Float]) -> [Float] {
        var sumSq: Float = 0
        vDSP_svesq(v, 1, &sumSq, vDSP_Length(v.count))
        let norm = sumSq.squareRoot()
        guard norm > 1e-8 else { return v }
        var scale = 1.0 / norm
        var out = [Float](repeating: 0, count: v.count)
        vDSP_vsmul(v, 1, &scale, &out, 1, vDSP_Length(v.count))
        return out
    }
}
