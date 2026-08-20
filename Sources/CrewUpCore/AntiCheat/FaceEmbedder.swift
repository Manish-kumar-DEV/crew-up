import CoreML
import CoreImage
import Vision
import Accelerate

/// On-device face embedding engine backed by a CoreML model.
///
/// **To activate:** drop a compiled .mlpackage into the app target and set
/// `FaceEmbedder.shared.modelName` to its base name (default: "MobileFaceNet").
///
/// Recommended model: MobileFaceNet (≈5 MB, 512-dim output).
///   Input:  CVPixelBuffer 112×112 kCVPixelFormatType_32BGRA
///   Output: MLMultiArray [1 × 512] float32
///
/// Convert from ONNX with coremltools:
///   import coremltools as ct
///   model = ct.convert("mobilefacenet.onnx",
///       inputs=[ct.ImageType(name="input", shape=(1,3,112,112),
///               bias=[-1,-1,-1], scale=1/128.0)],
///       minimum_deployment_target=ct.target.macOS13)
///   model.save("MobileFaceNet.mlpackage")
///
/// When no model is bundled, `isAvailable` is false and `VisionProctor`
/// automatically falls back to the IOU-normalised landmark approach.
public final class FaceEmbedder: @unchecked Sendable {

    public static let shared = FaceEmbedder()

    // ── Configuration ────────────────────────────────────────────────────────

    /// Base name of the .mlpackage / .mlmodelc in the main bundle (no extension).
    public var modelName: String = "MobileFaceNet"

    /// Set this before calling load() to provide the model URL directly.
    /// When set, the Bundle.allBundles search is skipped entirely.
    /// Use this from the app target: FaceEmbedder.shared.modelURL = Bundle.module.url(...)
    public var modelURL: URL? = nil

    /// Face crop input size expected by the model.
    public var inputSize: (width: Int, height: Int) = (112, 112)

    /// Cosine similarity threshold (L2-normalised dot product, range [−1, 1]).
    /// Frames with similarity below this value are flagged as identity mismatches.
    /// Calibrated for MobileFaceNet on LFW: 0.40 ≈ 99 % precision.
    public var similarityThreshold: Float = 0.40

    // ── State ────────────────────────────────────────────────────────────────

    private var model: MLModel?
    private var inputFeatureName  = "input"
    private var outputFeatureName = "output"
    private let lock = NSLock()

    public var isAvailable: Bool { lock.withLock { model != nil } }

    private init() {}

    // MARK: - Model loading

    /// Loads the CoreML model. Idempotent — a second call is a no-op after the
    /// model is already loaded. Safe to call concurrently from any queue.
    ///
    /// Search order for the model file:
    ///   1. Bundle.main  (Xcode .app builds, or distribution builds)
    ///   2. All loaded bundles  (SwiftPM `swift run` places executable-target
    ///      resources in a sibling `<Product>_<Target>.bundle`, not Bundle.main)
    ///
    /// Compilation:
    ///   .mlmodelc   — already compiled by Xcode; loaded directly.
    ///   .mlpackage  — uncompiled output from coremltools; must be compiled with
    ///                 MLModel.compileModel(at:) before MLModel(contentsOf:) can
    ///                 load it. Compilation writes to a system temp directory and
    ///                 takes ~1–3 s on first run.
    public func load() {
        lock.lock(); defer { lock.unlock() }
        guard model == nil else { return }

        // Prefer an explicitly set URL (provided by the app target via Bundle.module,
        // which SwiftPM generates per-target and isn't accessible from CrewUpCore).
        // Fall back to a Bundle.allBundles search for Xcode .app builds where resources
        // land in Bundle.main.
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

        // .mlpackage / .mlmodel from coremltools are uncompiled and cannot be
        // loaded directly. Compile to a .mlmodelc in the system temp dir first.
        let modelURL: URL
        do {
            modelURL = url.pathExtension == "mlmodelc"
                ? url
                : try MLModel.compileModel(at: url)
        } catch {
            return
        }

        let cfg = MLModelConfiguration()
        cfg.computeUnits = .all      // ANE + GPU when available
        guard let loaded = try? MLModel(contentsOf: modelURL, configuration: cfg) else { return }

        // Discover the actual feature names from model metadata so the embedder
        // works with any model regardless of the names used during export.
        if let n = loaded.modelDescription.inputDescriptionsByName.keys.first  { inputFeatureName  = n }
        if let n = loaded.modelDescription.outputDescriptionsByName.keys.first { outputFeatureName = n }

        model = loaded
    }

    // MARK: - Embedding

    /// Crops the face from `pixelBuffer` using eye-center alignment when eye positions
    /// are supplied, or falls back to the bounding-box crop when they are not.
    ///
    /// **Eye-center alignment** (preferred): uses the inter-ocular distance (IOU) to
    /// compute a canonical crop size and position regardless of the original face-detection
    /// box.  This makes photo-vs-live comparisons domain-invariant: the same face always
    /// maps to the same 112×112 region even when the source image and the live frame
    /// differ in scale or framing.  Without alignment a ±5% crop shift on the same person
    /// can drop cosine similarity from 1.0 to 0.50, causing false "mismatch" for own photo.
    ///
    /// Called from `visionQueue` in VisionProctor — safe to call from any queue.
    public func embedding(
        pixelBuffer: CVPixelBuffer,
        faceBounds: CGRect,                 // VNFaceObservation.boundingBox (Vision-normalised, bottom-left)
        leftEyeCenter:  CGPoint? = nil,     // Vision-normalised, bottom-left
        rightEyeCenter: CGPoint? = nil      // Vision-normalised, bottom-left
    ) -> [Float]? {
        guard let m = lock.withLock({ model }) else { return nil }

        let cropped: CVPixelBuffer?
        if let le = leftEyeCenter, let re = rightEyeCenter {
            cropped = eyeAlignedCrop(pixelBuffer, leftEye: le, rightEye: re)
        } else {
            cropped = cropAndResize(pixelBuffer, faceBounds: faceBounds)
        }
        guard let cropped else { return nil }

        do {
            // Model was converted with TensorType input (not ImageType) for accuracy.
            // We must normalise manually: (pixel − 127.5) / 127.5, BGR channel order, NCHW.
            guard let tensor = pixelBufferToMultiArray(cropped) else { return nil }
            let features = try MLDictionaryFeatureProvider(
                dictionary: [inputFeatureName: MLFeatureValue(multiArray: tensor)]
            )
            let prediction = try m.prediction(from: features)
            guard let arr = prediction.featureValue(for: outputFeatureName)?.multiArrayValue
            else { return nil }

            let raw = (0..<arr.count).map { Float(truncating: arr[$0]) }
            return l2Normalize(raw)
        } catch {
            return nil
        }
    }

    // MARK: - Similarity

    /// Cosine similarity between two L2-normalised embedding vectors.
    /// Result is in [−1, 1]; same-identity pairs from MobileFaceNet score ≥ 0.40.
    /// Reduces to a simple dot product because embeddings are already unit-length.
    public static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return -1 }
        var result: Float = 0
        vDSP_dotpr(a, 1, b, 1, &result, vDSP_Length(a.count))
        return result
    }

    // MARK: - Eye-aligned crop (canonical 112×112)

    /// Computes a scale-normalised crop centred on the eye midpoint.
    ///
    /// The insightface ArcFace canonical template places the eyes at:
    ///   left-eye  (38.29, 51.70)  right-eye (73.53, 51.50) — in 112×112 output pixels
    ///   IOU ≈ 35.24 px  →  35.24/112 ≈ 0.3146 of output width
    ///   eye-centre: x≈0.499, y≈0.461 from top  (0.539 from bottom in Vision coords)
    ///
    /// For the source image we scale to match: cropSize = IOU_source / 0.3146,
    /// then position so the eye centre lands at the canonical location.
    private func eyeAlignedCrop(
        _ src: CVPixelBuffer,
        leftEye le: CGPoint,    // Vision-normalised, bottom-left origin
        rightEye re: CGPoint    // Vision-normalised, bottom-left origin
    ) -> CVPixelBuffer? {
        let imgW = CGFloat(CVPixelBufferGetWidth(src))
        let imgH = CGFloat(CVPixelBufferGetHeight(src))

        // Eye centre in Vision normalised coords
        let exN = (le.x + re.x) / 2
        let eyN = (le.y + re.y) / 2

        // IOU in pixels (images may not be square, so convert to px before computing distance)
        let iouPx = hypot((re.x - le.x) * imgW, (re.y - le.y) * imgH)
        guard iouPx > 4 else { return nil }

        // Crop size in pixels so IOU_source / cropPx ≈ 0.3146
        let cropPx = iouPx / 0.3146
        let cropWN = cropPx / imgW
        let cropHN = cropPx / imgH

        // Position: eye centre should land at (0.499, 0.539-from-bottom) of crop
        let x0 = exN - 0.499 * cropWN
        let y0 = eyN - 0.539 * cropHN   // Vision y increases upward, so subtract to go below eyes
        let x1 = x0 + cropWN
        let y1 = y0 + cropHN

        // Clamp to image bounds
        let cx0 = max(0.0, x0); let cy0 = max(0.0, y0)
        let cx1 = min(1.0, x1); let cy1 = min(1.0, y1)
        guard cx1 - cx0 > 0.01, cy1 - cy0 > 0.01 else { return nil }

        let cropRect = CGRect(x: cx0 * imgW, y: cy0 * imgH,
                              width: (cx1 - cx0) * imgW, height: (cy1 - cy0) * imgH)
        guard cropRect.width > 4, cropRect.height > 4 else { return nil }

        let scaleX = CGFloat(inputSize.width)  / cropRect.width
        let scaleY = CGFloat(inputSize.height) / cropRect.height

        let scaled = CIImage(cvPixelBuffer: src)
            .cropped(to: cropRect)
            .transformed(by: CGAffineTransform(translationX: -cropRect.minX, y: -cropRect.minY))
            .transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))

        var out: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault,
                            inputSize.width, inputSize.height,
                            kCVPixelFormatType_32BGRA, nil, &out)
        guard let out else { return nil }
        CIContext(options: [.useSoftwareRenderer: false]).render(scaled, to: out)
        return out
    }

    // MARK: - Face crop and resize (fallback when no eye landmarks)

    private func cropAndResize(
        _ src: CVPixelBuffer,
        faceBounds bb: CGRect       // Vision normalised [0,1], bottom-left origin
    ) -> CVPixelBuffer? {
        let imgW = CGFloat(CVPixelBufferGetWidth(src))
        let imgH = CGFloat(CVPixelBufferGetHeight(src))

        // Expand the tight Vision bounding box by 15% per side (30% total)
        // to include forehead, chin, and ear context that improves embedding quality.
        let padW = bb.width  * 0.15
        let padH = bb.height * 0.15
        let x0 = max(0.0, bb.minX - padW)
        let y0 = max(0.0, bb.minY - padH)
        let x1 = min(1.0, bb.maxX + padW)
        let y1 = min(1.0, bb.maxY + padH)

        // Vision: origin = bottom-left. CIImage: origin = bottom-left in pixels.
        // Both use the same orientation so no Y-flip is needed.
        let cropRect = CGRect(
            x: x0 * imgW,
            y: y0 * imgH,
            width:  (x1 - x0) * imgW,
            height: (y1 - y0) * imgH
        )
        guard cropRect.width > 4, cropRect.height > 4 else { return nil }

        let scaleX = CGFloat(inputSize.width)  / cropRect.width
        let scaleY = CGFloat(inputSize.height) / cropRect.height

        let scaled = CIImage(cvPixelBuffer: src)
            .cropped(to: cropRect)
            .transformed(by: CGAffineTransform(translationX: -cropRect.minX, y: -cropRect.minY))
            .transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))

        var out: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault,
                            inputSize.width, inputSize.height,
                            kCVPixelFormatType_32BGRA, nil, &out)
        guard let out else { return nil }

        // GPU-accelerated render via Metal when available.
        CIContext(options: [.useSoftwareRenderer: false]).render(scaled, to: out)
        return out
    }

    // MARK: - Pixel buffer → normalised NCHW tensor

    /// Converts a kCVPixelFormatType_32BGRA pixel buffer to a float32 MLMultiArray of
    /// shape [1, 3, H, W] with values in [−1, 1] using the insightface normalisation
    /// formula: (pixel − 127.5) / 127.5.  Channel order is BGR (matches training data).
    private func pixelBufferToMultiArray(_ buffer: CVPixelBuffer) -> MLMultiArray? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let W      = CVPixelBufferGetWidth(buffer)
        let H      = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let src    = base.assumingMemoryBound(to: UInt8.self)

        guard let arr = try? MLMultiArray(shape: [1, 3, H as NSNumber, W as NSNumber],
                                          dataType: .float32) else { return nil }
        let dst = arr.dataPointer.assumingMemoryBound(to: Float32.self)

        let HW = H * W
        for row in 0..<H {
            for col in 0..<W {
                let px = row * stride + col * 4
                // BGRA byte layout: B=0, G=1, R=2, A=3 — model expects BGR channels
                dst[0 * HW + row * W + col] = (Float(src[px + 0]) - 127.5) / 127.5  // B
                dst[1 * HW + row * W + col] = (Float(src[px + 1]) - 127.5) / 127.5  // G
                dst[2 * HW + row * W + col] = (Float(src[px + 2]) - 127.5) / 127.5  // R
            }
        }
        return arr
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
