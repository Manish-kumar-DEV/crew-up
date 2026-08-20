import AVFoundation
import Vision

/// On-device face-analysis proctoring using the front camera.
///
/// Two queues:
///   processingQueue  — AVFoundation delegate only. Returns immediately — never blocks.
///   visionQueue      — Vision inference per frame. Isolated so stalls never affect
///                      AVFoundation frame delivery.
///
/// Key design decisions:
///   • VNImageRequestHandler created fresh per frame (not VNSequenceRequestHandler).
///     Reusing a sequence handler accumulates Metal/GPU state over ~100 frames and
///     eventually stalls visionQueue indefinitely — manifests as cap counter frozen
///     at ~110 while the camera preview layer still updates.
///   • copyPixelBuffer copies plane-by-plane with correct row strides. Row mismatch
///     between src (pool buffer) and dst (fresh CVPixelBuffer) causes silent memory
///     corruption → Vision passes malformed data to Metal → GPU hang.
///   • 3 fps gate keeps visionQueue clear without sacrificing detection latency.
@MainActor
public final class VisionProctor: NSObject, ObservableObject {

    // MARK: - Live published state

    @Published public private(set) var isRunning          = false
    @Published public private(set) var faceCount          = 0
    @Published public private(set) var detectedHumanCount = 0   // body-silhouette count (catches profiles/backs)
    @Published public private(set) var isFacePresent      = false
    @Published public private(set) var isGazeDeviated     = false
    @Published public private(set) var debugLog           = "Not started"
    @Published public private(set) var thermalState       = ProcessInfo.processInfo.thermalState

    /// Highest-confidence person count: takes the max of face detection and
    /// body-silhouette detection so either signal alone is sufficient.
    public var visiblePersonCount: Int { max(faceCount, detectedHumanCount) }

    // MARK: - Public

    public var onFinding: ((IntegrityFinding) -> Void)?

    nonisolated(unsafe) public let session = AVCaptureSession()

    // MARK: - Queues

    nonisolated(unsafe) private let videoOutput = AVCaptureVideoDataOutput()

    /// AVFoundation delegate queue — must never block.
    private let processingQueue = DispatchQueue(
        label: "com.crewup.av", qos: .userInteractive)

    /// Vision inference queue — isolated so stalls don't affect processingQueue.
    private let visionQueue = DispatchQueue(
        label: "com.crewup.vision", qos: .userInitiated)

    // MARK: - Frame-rate gate (processingQueue only)

    nonisolated(unsafe) private var lastProcessedTime: CFAbsoluteTime = 0
    private let minFrameInterval: CFAbsoluteTime = 1.0 / 3.0   // 3 fps

    /// True while visionQueue is processing a frame. Frames arriving while this
    /// is set are dropped on processingQueue (never block, never queue up).
    /// Accessed from two queues — worst-case: a single skipped frame. Fine.
    nonisolated(unsafe) private var pendingAnalysis = false

    // MARK: - Notification observer tokens (main actor)

    private var thermalObserver:    NSObjectProtocol?
    private var sessionErrObserver: NSObjectProtocol?
    private var sessionIntObserver: NSObjectProtocol?
    private var sessionResObserver: NSObjectProtocol?

    // MARK: - Diagnostic counters

    /// Incremented on processingQueue every time a frame passes the rate gate.
    nonisolated(unsafe) private var captureCount = 0
    /// Incremented on main actor every time handleValues() runs.
    private var handleCount = 0

    // MARK: - Sustained-condition state (main actor)

    private var faceAbsentSince:     Date?
    private var multipleFacesSince:  Date?
    private var gazeDeviationSince:  Date?
    private var turnedAwaySince:     Date?
    private var faceAbsentEpisode    = 0
    private var gazeDeviationEpisode = 0
    private var turnedAwayEpisode    = 0
    private var prevMultiple         = false

    // MARK: - Mouth activity (main actor) — audio-visual second-voice correlation

    /// Whether the candidate's mouth has been moving over the last ~2 s.
    /// nil = unknown (no stable single face, or not enough samples yet).
    /// Read by AudioAnomalyMonitor to attribute mic audio to the candidate:
    /// voice + still mouth = someone else is speaking.
    public private(set) var isMouthActive: Bool?
    private var mouthSamples: [(t: Date, v: Double)] = []
    /// Lip-separation swing (in inter-ocular units) over the sample window that
    /// counts as "speaking". Speech swings ~0.1–0.3; a still face stays < 0.03.
    private let mouthActivitySwing: Double = 0.05
    private let mouthSampleWindow: TimeInterval = 2.5

    // MARK: - Prompted liveness challenge (main actor)

    /// Direction the candidate is asked to turn their head.
    public enum TurnDirection: String, Sendable {
        case left, right
    }

    /// Challenge lifecycle, observed by the setup screen.
    public enum LivenessChallengeState: Equatable, Sendable {
        case idle
        case prompting(turn: TurnDirection, step: Int, total: Int)
        case passed
        case failed(String)
    }

    /// Setup-time challenge: the candidate is asked to turn their head in a
    /// randomised sequence of directions, each within a timeout. A photo can't
    /// comply at all; a pre-recorded replay can't follow a *random* order.
    @Published public private(set) var challengeState: LivenessChallengeState = .idle
    private var challengeSteps: [TurnDirection] = []
    private var challengeDeadline: Date?
    /// Yaw magnitude that counts as "turned" — slightly under the deviation
    /// threshold so an honest, comfortable turn registers reliably.
    private let challengeYawThreshold: Double = 0.35
    private let challengeStepTimeout: TimeInterval = 10.0

    // MARK: - Blink liveness (main actor)

    /// A photo or replayed still never blinks. Track the eye-aspect-ratio (EAR)
    /// against a per-person rolling baseline; a drop below `blinkRatio` of the
    /// baseline is a blink. Humans blink 15–20×/min, so even sampling at 3 fps
    /// the odds of observing zero blinks in `noBlinkWindow` are negligible for
    /// a live face.
    public private(set) var blinkCount = 0
    private var earBaseline: Double?
    private var earSampleCount = 0
    private var livenessWindowStart: Date?
    private var noBlinkEpisode = 0
    private let blinkRatio: Double = 0.6
    private let noBlinkWindow: TimeInterval = 60.0
    /// Baseline samples required before no-blink judgment starts (~5 s at 3 fps).
    private let earWarmupSamples = 15

    // Identity reference (main actor)
    // Reference is auto-captured from the first stable single-face frame so it
    // is locked to whoever is sitting at setup, before the interview starts.
    @Published public private(set) var hasIdentityReference = false
    private var referenceLandmarks:  [CGPoint]?   // used when CoreML model is unavailable
    private var referenceEmbedding:  [Float]?     // preferred: CoreML face embedding vector

    /// The most recently computed embedding from the live camera feed (single-face frames only).
    /// Updated every ~0.3 s. Used to validate uploaded photo IDs at setup time.
    @Published public private(set) var latestLiveEmbedding: [Float]?

    /// Most recent normalised landmark points from the live camera (fallback when no CoreML model).
    @Published public private(set) var latestLiveLandmarks: [CGPoint]?
    private let identityThreshold: Double = 0.08  // landmark distance threshold (fallback only)

    // Refractory + counter so identity mismatch can fire more than once
    // (IntegrityMonitor de-dupes by detail string; the counter makes each
    // occurrence unique while still rate-limiting noise).
    private var identityMismatchCount     = 0
    private var identityMismatchLastFired: Date?
    private let identityMismatchRefractory: TimeInterval = 60.0

    // Sustain windows before a finding fires. At ~3 fps a threshold below ~1 s
    // is only 1–2 frames, so a single detection flicker (hand over face, photo
    // on the wall momentarily read as a face) becomes a high-severity finding.
    private let faceAbsentThreshold:    TimeInterval = 2.0
    private let multipleFacesThreshold: TimeInterval = 1.0
    private let gazeDeviationThreshold: TimeInterval = 0.8
    private let turnedAwayThreshold:    TimeInterval = 2.0
    private let yawThreshold:   Double =  0.4   // ≈ 23° sideways
    private let pitchThreshold: Double = -0.4   // looking down
    /// Pupil offset (fraction of eye width) treated as eyes-off-screen while
    /// the head stays frontal. Centred gaze reads ~0; a hard sideways glance
    /// reads ~±0.3. Kept conservative — pupil landmarks are noisy at 640×480.
    private let gazeRatioThreshold: Double = 0.22

    // MARK: - Init

    public override nonisolated init() { super.init() }

    // MARK: - Lifecycle

    /// Clears the stored identity reference so the next stable frame is
    /// treated as a fresh baseline. Use this if the candidate needs to
    /// re-seat themselves before the interview begins.
    public func resetIdentityReference() {
        referenceLandmarks        = nil
        referenceEmbedding        = nil
        hasIdentityReference      = false
        identityMismatchCount     = 0
        identityMismatchLastFired = nil
    }

    /// Replaces the auto-captured reference with landmarks extracted from a
    /// supplied image — e.g. a government-issued ID photo uploaded before the
    /// interview. Runs Vision on the background queue; returns true if a face
    /// was found and the reference was updated.
    ///
    /// Future use: call this from the pre-interview ID-upload flow so the
    /// comparison is anchored to the candidate's document photo rather than
    /// (or in addition to) the live setup frame.
    public func setReferenceFromImage(_ cgImage: CGImage) async -> Bool {
        return await withCheckedContinuation { continuation in
            visionQueue.async { [weak self] in
                guard let self else { continuation.resume(returning: false); return }

                // Detect face to get bounding box (needed for embedding crop).
                let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up)
                let req = VNDetectFaceLandmarksRequest()
                try? handler.perform([req])
                guard let obs = req.results?.first else {
                    continuation.resume(returning: false); return
                }

                // Eye-aligned crop for domain-invariant photo-vs-live comparison.
                let (lEye, rEye) = Self.eyeCenters(from: obs)

                // Prefer embedding path; fall back to landmarks when model unavailable.
                if FaceEmbedder.shared.isAvailable,
                   let pb  = Self.cgImageToPixelBuffer(cgImage),
                   let emb = FaceEmbedder.shared.embedding(pixelBuffer: pb,
                                                           faceBounds: obs.boundingBox,
                                                           leftEyeCenter: lEye,
                                                           rightEyeCenter: rEye) {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self.referenceEmbedding       = emb
                            self.referenceLandmarks       = nil
                            self.hasIdentityReference     = true
                            self.identityMismatchCount    = 0
                            self.identityMismatchLastFired = nil
                            continuation.resume(returning: true)
                        }
                    }
                } else if let lm = Self.normalizeLandmarks(obs), lm.count >= 4 {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self.referenceLandmarks       = lm
                            self.referenceEmbedding       = nil
                            self.hasIdentityReference     = true
                            self.identityMismatchCount    = 0
                            self.identityMismatchLastFired = nil
                            continuation.resume(returning: true)
                        }
                    }
                } else {
                    continuation.resume(returning: false)
                }
            }
        }
    }

    /// Compares the uploaded photo ID's embedding against the most recent live camera embedding.
    /// Call immediately after a successful `setReferenceFromImage(_:)` to validate that the
    /// person in the photo matches whoever is currently in front of the camera.
    ///
    /// Returns a value in [0, 1] (higher = more similar):
    ///   • CoreML path:  cosine similarity between 512-d embeddings
    ///   • Landmark fallback: 1 − (distance / threshold), clamped to [0, 1]
    /// Returns nil when no live face data is available yet.
    /// Appends a one-line note to the live debug log. Used to surface events (e.g. photo upload
    /// comparison result) that happen outside the normal vision frame pipeline.
    public func appendDebugNote(_ note: String) {
        debugLog += "\n\(note)"
    }

    /// Clears the photo ID reference so the live camera can re-establish the identity lock.
    /// Called when the candidate removes a mismatched photo on the setup screen.
    public func clearIDReference() {
        referenceEmbedding       = nil
        referenceLandmarks       = nil
        hasIdentityReference     = false
        identityMismatchCount    = 0
        identityMismatchLastFired = nil
    }

    /// Compares the uploaded photo ID's embedding against the most recent live camera embedding.
    /// Only works when the CoreML face model is loaded (`FaceEmbedder.shared.isAvailable`).
    ///
    /// Landmark geometry is intentionally excluded here: it is designed for continuous
    /// drift detection across many live frames under consistent conditions, not for a
    /// single-shot photo-vs-live comparison where head pose at the moment of upload
    /// introduces too much noise to be reliable.
    ///
    /// Returns cosine similarity in [−1, 1], or nil when the model is unavailable.
    public func compareReferenceAgainstLiveFeed() -> Float? {
        guard FaceEmbedder.shared.isAvailable else { return nil }
        guard let ref = referenceEmbedding, let live = latestLiveEmbedding else { return nil }
        return FaceEmbedder.cosineSimilarity(ref, live)
    }

    public func start() {
        guard !isRunning,
              AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        else { return }
        configureSession()
        // Warm up the face embedding model in the background. load() is idempotent
        // so calling it again on a restart is safe and fast (returns immediately).
        visionQueue.async { FaceEmbedder.shared.load() }
        processingQueue.async { [weak self] in self?.session.startRunning() }
        reset()
        isRunning    = true
        thermalState = ProcessInfo.processInfo.thermalState
        debugLog     = "Started — waiting for first frame"

        // Monitor thermal pressure for the life of this session.
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.thermalState = ProcessInfo.processInfo.thermalState
            }
        }
    }

    public func stop() {
        guard isRunning else { return }
        processingQueue.async { [weak self] in self?.session.stopRunning() }
        removeObservers()
        isRunning          = false
        faceCount          = 0
        detectedHumanCount = 0
        isFacePresent      = false
        isGazeDeviated     = false
        debugLog           = "Stopped"
    }

    private func removeObservers() {
        [thermalObserver, sessionErrObserver, sessionIntObserver, sessionResObserver]
            .compactMap { $0 }
            .forEach { NotificationCenter.default.removeObserver($0) }
        thermalObserver    = nil
        sessionErrObserver = nil
        sessionIntObserver = nil
        sessionResObserver = nil
    }

    private func reset() {
        faceAbsentSince = nil; multipleFacesSince = nil; gazeDeviationSince = nil
        turnedAwaySince = nil; turnedAwayEpisode = 0
        faceAbsentEpisode = 0; gazeDeviationEpisode = 0; prevMultiple = false
        referenceLandmarks = nil; referenceEmbedding = nil; hasIdentityReference = false
        identityMismatchCount = 0; identityMismatchLastFired = nil
        pendingAnalysis = false; captureCount = 0; handleCount = 0
        mouthSamples = []; isMouthActive = nil
        earBaseline = nil; earSampleCount = 0; blinkCount = 0
        livenessWindowStart = nil; noBlinkEpisode = 0
        challengeState = .idle; challengeSteps = []; challengeDeadline = nil
    }

    // MARK: - Pixel buffer copy

    /// Creates an independent CVPixelBuffer not backed by AVFoundation's pool.
    ///
    /// Copies plane-by-plane with row-by-row memcpy when bytes-per-row differ
    /// between src and dst. CVPixelBufferCreate may choose a different row alignment
    /// than the pool allocator; a flat memcpy across the full plane silently overwrites
    /// dst padding regions and corrupts the pixel data, causing Vision's Metal kernel
    /// to hang when it processes the malformed buffer.
    private nonisolated static func copyPixelBuffer(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        let w   = CVPixelBufferGetWidth(src)
        let h   = CVPixelBufferGetHeight(src)
        let fmt = CVPixelBufferGetPixelFormatType(src)

        var dst: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, w, h, fmt, nil, &dst)
        guard let dst else { return nil }

        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        defer {
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
            CVPixelBufferUnlockBaseAddress(dst, [])
        }

        if CVPixelBufferIsPlanar(src) {
            for plane in 0..<CVPixelBufferGetPlaneCount(src) {
                guard let s = CVPixelBufferGetBaseAddressOfPlane(src, plane),
                      let d = CVPixelBufferGetBaseAddressOfPlane(dst, plane) else { continue }
                let srcBPR = CVPixelBufferGetBytesPerRowOfPlane(src, plane)
                let dstBPR = CVPixelBufferGetBytesPerRowOfPlane(dst, plane)
                let rows   = CVPixelBufferGetHeightOfPlane(src, plane)
                if srcBPR == dstBPR {
                    memcpy(d, s, srcBPR * rows)
                } else {
                    let copyW = min(srcBPR, dstBPR)
                    for row in 0..<rows {
                        memcpy(d.advanced(by: row * dstBPR),
                               s.advanced(by: row * srcBPR), copyW)
                    }
                }
            }
        } else {
            guard let s = CVPixelBufferGetBaseAddress(src),
                  let d = CVPixelBufferGetBaseAddress(dst) else { return nil }
            let srcBPR = CVPixelBufferGetBytesPerRow(src)
            let dstBPR = CVPixelBufferGetBytesPerRow(dst)
            if srcBPR == dstBPR {
                memcpy(d, s, srcBPR * h)
            } else {
                let copyW = min(srcBPR, dstBPR)
                for row in 0..<h {
                    memcpy(d.advanced(by: row * dstBPR),
                           s.advanced(by: row * srcBPR), copyW)
                }
            }
        }
        return dst
    }

    // MARK: - Session setup

    private func configureSession() {
        guard session.inputs.isEmpty else { return }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .vga640x480
        // Prefer the built-in camera explicitly: the system default can be a
        // virtual camera (OBS et al.) replaying a pre-recorded feed. The
        // fallback default is still monitored by VirtualCameraDetector.
        let builtIn = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera],
            mediaType: .video,
            position: .unspecified
        ).devices.first
        guard let device = builtIn ?? AVCaptureDevice.default(for: .video),
              let input  = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input)
        else { return }
        session.addInput(input)
        videoOutput.setSampleBufferDelegate(self, queue: processingQueue)
        videoOutput.alwaysDiscardsLateVideoFrames = true
        guard session.canAddOutput(videoOutput) else { return }
        session.addOutput(videoOutput)

        let nc = NotificationCenter.default

        // Runtime error — hardware fault, resource contention, etc.
        // Reset pendingAnalysis and attempt a restart after 1 s.
        sessionErrObserver = nc.addObserver(
            forName: .AVCaptureSessionRuntimeError,
            object: session,
            queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, self.isRunning else { return }
                let err = note.userInfo?[AVCaptureSessionErrorKey] as? Error
                self.pendingAnalysis = false
                self.debugLog = "⚠️ Session error: \(err?.localizedDescription ?? "unknown") — restarting in 1 s"
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    MainActor.assumeIsolated { [weak self] in
                        guard let self, self.isRunning else { return }
                        self.processingQueue.async { self.session.startRunning() }
                    }
                }
            }
        }

        // Interrupted — another app (FaceTime, Photo Booth, Continuity Camera)
        // took exclusive camera access. macOS doesn't expose a reason code in the
        // notification userInfo, so just log a generic message.
        sessionIntObserver = nc.addObserver(
            forName: .AVCaptureSessionWasInterrupted,
            object: session,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pendingAnalysis = false
                self.debugLog = "⏸ Camera interrupted — another app has exclusive access; will auto-resume"
            }
        }

        // Interruption ended — reclaim the camera and restart frame delivery.
        // Notification was renamed in macOS 15; use the new name when available.
        let interruptionEndedName: Notification.Name = {
            if #available(macOS 15, *) { return AVCaptureSession.interruptionEndedNotification }
            return .AVCaptureSessionInterruptionEnded
        }()
        sessionResObserver = nc.addObserver(
            forName: interruptionEndedName,
            object: session,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isRunning else { return }
                self.debugLog = "▶ Camera resumed — restarting session"
                self.processingQueue.async { self.session.startRunning() }
            }
        }
    }
}

// MARK: - AVCaptureVideoDataOutputSampleBufferDelegate

extension VisionProctor: AVCaptureVideoDataOutputSampleBufferDelegate {

    /// Runs on processingQueue. Must return immediately.
    public nonisolated func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        // ── Rate gate ─────────────────────────────────────────────────────────
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastProcessedTime >= minFrameInterval else { return }
        lastProcessedTime = now
        captureCount += 1
        let cc = captureCount

        // ── Drop silently while Vision is busy ────────────────────────────────
        guard !pendingAnalysis else { return }
        pendingAnalysis = true

        // Copy the pool buffer synchronously so captureOutput can release it
        // back to AVFoundation immediately upon return.
        guard let poolBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let copy = Self.copyPixelBuffer(poolBuffer)
        else {
            pendingAnalysis = false
            return
        }

        // ── Dispatch Vision — processingQueue returns NOW ─────────────────────
        visionQueue.async { [weak self, copy] in
            guard let self else { return }
            defer { self.pendingAnalysis = false }

            // Fresh handler every frame — no shared Metal/GPU state accumulates.
            // VNSequenceRequestHandler corrupts its context after ~100 frames and
            // causes this queue to hang, freezing the cap counter permanently.
            let handler = VNImageRequestHandler(cvPixelBuffer: copy, orientation: .up)
            // Both requests share one handler invocation — Vision batches the
            // underlying ML work and is faster than two separate perform() calls.
            //
            // faceRequest  — frontal face detection + landmarks (existing path).
            // humanRequest — full-body / upper-body human detection. Catches
            //                people who are present but not facing the camera
            //                (profile, back-of-head, partial appearance at edge).
            let faceRequest  = VNDetectFaceLandmarksRequest()
            let humanRequest = VNDetectHumanRectanglesRequest()
            // upperBodyOnly catches people who are partially in frame —
            // profile view, back-of-head, or cropped at the waist edge —
            // which full-body mode misses entirely.
            humanRequest.upperBodyOnly = true
            try? handler.perform([faceRequest, humanRequest])

            let count      = faceRequest.results?.count  ?? 0
            let humanCount = humanRequest.results?.count ?? 0
            let firstFace  = faceRequest.results?.first
            let yaw   = firstFace?.yaw?.doubleValue   ?? 0.0
            let pitch = firstFace?.pitch?.doubleValue ?? 0.0
            let bb    = firstFace?.boundingBox ?? .zero
            let landmarks = Self.normalizeLandmarks(firstFace)
            let ear       = Self.eyeAspectRatio(from: firstFace)
            let mouthOpen = Self.mouthOpenness(from: firstFace)
            let gazeRatio = Self.horizontalGazeRatio(from: firstFace)

            // Extract eye centres for eye-aligned face crop.
            // VNFaceLandmarkRegion2D points are in bounding-box-local coords;
            // multiply by bbox to get Vision-normalised image coords.
            let (lEye, rEye) = Self.eyeCenters(from: firstFace)

            // Compute face embedding on visionQueue where the pixel buffer is
            // available. Only attempted for single-face frames to save CPU.
            // If the CoreML model is not bundled, returns nil and handleValues
            // falls back to the IOU-normalised landmark comparison.
            let faceEmbedding: [Float]? = count == 1
                ? FaceEmbedder.shared.embedding(pixelBuffer: copy, faceBounds: bb,
                                                leftEyeCenter: lEye, rightEyeCenter: rEye)
                : nil

            let lmCount = landmarks?.count ?? 0
            let log: String
            if count == 0 {
                log = "cap=#\(cc) · faces=0 · humans=\(humanCount) · ABSENT"
            } else {
                let embedTag = faceEmbedding != nil ? " · emb=✓" : " · emb=✗"
                log = "cap=#\(cc) · faces=\(count) · humans=\(humanCount) · lm=\(lmCount)\(embedTag)"
                   + "\nyaw=\(String(format: "%.2f", yaw))"
                   + " pitch=\(String(format: "%.2f", pitch))"
                   + "\nbb(\(String(format: "%.2f", bb.origin.x)),"
                   + "\(String(format: "%.2f", bb.origin.y))"
                   + " \(String(format: "%.2f", bb.width))×\(String(format: "%.2f", bb.height)))"
            }

            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.handleValues(count: count, humanCount: humanCount,
                                      yaw: yaw, pitch: pitch,
                                      bb: bb, landmarks: landmarks,
                                      embedding: faceEmbedding,
                                      ear: ear, mouthOpenness: mouthOpen,
                                      gazeRatio: gazeRatio,
                                      log: log, at: Date())
                }
            }
        }
    }
}

// MARK: - State updates (main actor)

private extension VisionProctor {

    func handleValues(count: Int, humanCount: Int, yaw: Double, pitch: Double,
                      bb: CGRect, landmarks: [CGPoint]?, embedding: [Float]?,
                      ear: Double? = nil, mouthOpenness: Double? = nil,
                      gazeRatio: Double? = nil,
                      log: String, at now: Date) {
        handleCount += 1
        let thermalSuffix: String
        switch thermalState {
        case .nominal:  thermalSuffix = ""
        case .fair:     thermalSuffix = "\n🌡 thermal: warm (fair)"
        case .serious:  thermalSuffix = "\n🌡 thermal: HOT (serious) — Vision may slow"
        case .critical: thermalSuffix = "\n🌡 thermal: CRITICAL — proctoring degraded"
        @unknown default: thermalSuffix = ""
        }
        debugLog = log + "\nhandle=#\(handleCount)" + thermalSuffix

        // ── Live state ────────────────────────────────────────────────────────
        faceCount           = count
        detectedHumanCount  = humanCount
        isFacePresent       = count > 0
        // Two ways to look away: turning the head (yaw/pitch) or moving only
        // the eyes while the head stays frontal (pupil offset). Either counts.
        let headDeviated    = abs(yaw) > yawThreshold || pitch < pitchThreshold
        let eyesDeviated    = gazeRatio.map { abs($0) > gazeRatioThreshold } ?? false
        let deviated        = headDeviated || eyesDeviated
        isGazeDeviated      = deviated

        // Challenge runs before the per-branch returns below so its timeout
        // fires even when the face is momentarily lost mid-turn.
        updateLivenessChallenge(yaw: yaw, faceCount: count, at: now)

        // ── No face ───────────────────────────────────────────────────────────
        if count == 0 {
            gazeDeviationSince = nil
            prevMultiple       = false
            multipleFacesSince = nil
            suspendFaceSignals()

            // Body silhouette still visible → the person is present but turned
            // away (profile / back-of-head past the face detector's limits).
            // That is a gaze problem, not an absence — flagging it as absence
            // would put a 0.35 high-severity penalty on a sideways glance.
            if humanCount >= 1 {
                faceAbsentSince = nil
                if turnedAwaySince == nil { turnedAwaySince = now }
                if let since = turnedAwaySince,
                   now.timeIntervalSince(since) >= turnedAwayThreshold {
                    turnedAwaySince    = nil
                    turnedAwayEpisode += 1
                    let ep = turnedAwayEpisode > 1 ? " (ep\(turnedAwayEpisode))" : ""
                    fire(IntegrityFinding(
                        category: .gazeDeviation, severity: .medium,
                        detail: "Candidate turned away from camera for 2+ s\(ep)"
                    ))
                }
                return
            }

            turnedAwaySince = nil
            if faceAbsentSince == nil { faceAbsentSince = now }
            if let since = faceAbsentSince,
               now.timeIntervalSince(since) >= faceAbsentThreshold {
                faceAbsentSince    = nil
                faceAbsentEpisode += 1
                let ep = faceAbsentEpisode > 1 ? " (ep\(faceAbsentEpisode))" : ""
                fire(IntegrityFinding(
                    category: .faceAbsent, severity: .high,
                    detail: "Candidate absent from camera\(ep)"
                ))
            }
            return
        }

        // ── Face present ──────────────────────────────────────────────────────
        faceAbsentSince = nil
        turnedAwaySince = nil

        // Mouth activity + blink liveness are only meaningful when exactly one
        // face is tracked — with several people, neither signal can be
        // attributed to the candidate.
        if count == 1 {
            updateMouthActivity(mouthOpenness, at: now)
            updateBlinkLiveness(ear: ear, at: now)
            let mouthTag = isMouthActive.map { $0 ? "live" : "still" } ?? "?"
            let gazeTag  = gazeRatio.map { String(format: "%+.2f", $0) } ?? "?"
            debugLog += "\nmouth=\(mouthTag) · blinks=\(blinkCount) · pupil=\(gazeTag)"
        } else {
            suspendFaceSignals()
        }

        // Face detection catches frontal faces; human detection catches people
        // who are present but not facing the camera (profile, back-of-head, edge).
        // Both signals are combined so either alone triggers the finding.
        let isMultiple = count >= 2 || humanCount >= 2
        let multipleDetail: String = count >= 2
            ? "\(count) faces detected — possible coaching"
            : "\(humanCount) persons in frame (not all facing camera) — possible coaching"
        if isMultiple {
            if multipleFacesSince == nil { multipleFacesSince = now }
            if let since = multipleFacesSince,
               now.timeIntervalSince(since) >= multipleFacesThreshold {
                multipleFacesSince = nil
                fire(IntegrityFinding(
                    category: .multipleFaces, severity: .high,
                    detail: multipleDetail
                ))
            }
        } else {
            multipleFacesSince = nil
        }
        prevMultiple = isMultiple

        if deviated {
            if gazeDeviationSince == nil { gazeDeviationSince = now }
            if let since = gazeDeviationSince,
               now.timeIntervalSince(since) >= gazeDeviationThreshold {
                gazeDeviationSince   = nil
                gazeDeviationEpisode += 1
                let what: String
                if headDeviated {
                    let dir = abs(yaw) > yawThreshold ? (yaw > 0 ? "right" : "left") : "down"
                    what = "Gaze \(dir)"
                } else {
                    let dir = (gazeRatio ?? 0) > 0 ? "right" : "left"
                    what = "Eyes \(dir) while head frontal"
                }
                let ep  = gazeDeviationEpisode > 1 ? " (ep\(gazeDeviationEpisode))" : ""
                fire(IntegrityFinding(
                    category: .gazeDeviation, severity: .medium,
                    detail: "\(what) for 0.8+ s — possible second screen or notes\(ep)"
                ))
            }
        } else {
            gazeDeviationSince = nil
        }

        // ── Identity verification ─────────────────────────────────────────────
        // Only run for a single, non-deviated face so lighting changes and
        // extreme head-poses don't produce false geometry / embedding shifts.
        guard count == 1, !deviated else {
            if count == 1 { debugLog += "\nid=deviated" }
            return
        }

        var mismatchDetected = false

        if let currentEmbed = embedding {
            latestLiveEmbedding = currentEmbed   // always capture most recent live embedding

            // ── CoreML embedding path (preferred) ─────────────────────────────
            guard let refEmbed = referenceEmbedding else {
                // Auto-capture: first qualifying frame during setup locks the candidate.
                referenceEmbedding   = currentEmbed
                hasIdentityReference = true
                debugLog += "\nid=REF-EMBED(\(currentEmbed.count)d)"
                return
            }
            let sim = FaceEmbedder.cosineSimilarity(refEmbed, currentEmbed)
            debugLog += "\nid-cos=\(String(format: "%.3f", sim))"
            mismatchDetected = sim < FaceEmbedder.shared.similarityThreshold

        } else if let current = landmarks {
            latestLiveLandmarks = current   // always capture most recent live landmarks

            // ── Landmark geometry fallback (no CoreML model bundled) ──────────
            guard let ref = referenceLandmarks else {
                referenceLandmarks   = current
                hasIdentityReference = true
                debugLog += "\nid=REF-LM(\(current.count)pts)"
                return
            }
            guard ref.count == current.count else {
                debugLog += "\nid=dim-mismatch"; return
            }
            let dist = zip(ref, current)
                .map { a, b in hypot(a.x - b.x, a.y - b.y) }
                .reduce(0.0, +) / Double(ref.count)
            debugLog += "\nid-lm=\(String(format: "%.3f", dist))/\(String(format: "%.2f", identityThreshold))"
            mismatchDetected = dist > identityThreshold

        } else {
            debugLog += "\nid=no-signal"
            return
        }

        guard mismatchDetected else { return }

        // Rate-limit re-fires: once per refractory window so a low-confidence
        // frame cluster fires once, not dozens of times per minute.
        // Each occurrence gets a unique detail string so IntegrityMonitor's
        // de-dupe (keyed on category|detail) records every distinct real event.
        if let last = identityMismatchLastFired,
           now.timeIntervalSince(last) < identityMismatchRefractory { return }
        identityMismatchLastFired  = now
        identityMismatchCount     += 1
        let suffix = identityMismatchCount > 1 ? " (\(identityMismatchCount)×)" : ""
        let method = embedding != nil ? "embedding" : "geometry"
        fire(IntegrityFinding(
            category: .identityMismatch, severity: .high,
            detail: "Face \(method) diverged from session reference\(suffix) — possible candidate substitution"
        ))
    }

    func fire(_ finding: IntegrityFinding) {
        onFinding?(finding)
    }
}

// MARK: - Mouth activity + blink liveness (main actor; internal for tests)

extension VisionProctor {

    /// Height/width ratio of a point cloud's bounding box. For an eye contour
    /// this is the eye-aspect-ratio (EAR): it collapses toward zero mid-blink.
    /// Absolute value is person- and pose-dependent, so callers compare it
    /// against a per-person rolling baseline, never a fixed constant.
    nonisolated static func aspectRatio(of points: [CGPoint]) -> Double? {
        guard points.count >= 4,
              let minX = points.map(\.x).min(), let maxX = points.map(\.x).max(),
              let minY = points.map(\.y).min(), let maxY = points.map(\.y).max()
        else { return nil }
        let width = Double(maxX - minX)
        guard width > 1e-6 else { return nil }
        return Double(maxY - minY) / width
    }

    /// Horizontal pupil offset within the eye contour, in [-0.5, 0.5]:
    /// 0 = pupil centred, ±0.5 = pupil at the eye corner. This is what catches
    /// eyes-only glances at a second screen or notes — head pose stays frontal,
    /// so yaw/pitch never move, but the pupils do.
    nonisolated static func gazeOffsetRatio(eyePoints: [CGPoint], pupil: CGPoint) -> Double? {
        guard eyePoints.count >= 4,
              let minX = eyePoints.map(\.x).min(), let maxX = eyePoints.map(\.x).max()
        else { return nil }
        let width = Double(maxX - minX)
        guard width > 1e-6 else { return nil }
        let centerX = Double(minX + maxX) / 2
        return (Double(pupil.x) - centerX) / width
    }

    /// Mean horizontal gaze offset across both eyes, or nil when Vision didn't
    /// resolve the pupils (low light, small face, mid-blink).
    nonisolated static func horizontalGazeRatio(from obs: VNFaceObservation?) -> Double? {
        guard let lm = obs?.landmarks else { return nil }
        var ratios: [Double] = []
        if let eye = lm.leftEye?.normalizedPoints,
           let pupil = lm.leftPupil?.normalizedPoints.first,
           let r = gazeOffsetRatio(eyePoints: eye, pupil: pupil) { ratios.append(r) }
        if let eye = lm.rightEye?.normalizedPoints,
           let pupil = lm.rightPupil?.normalizedPoints.first,
           let r = gazeOffsetRatio(eyePoints: eye, pupil: pupil) { ratios.append(r) }
        guard !ratios.isEmpty else { return nil }
        return ratios.reduce(0, +) / Double(ratios.count)
    }

    /// Resets the signals that require a stable single face. Called whenever
    /// the face is lost or several people are in frame, so stale mouth/blink
    /// state never leaks across such gaps.
    func suspendFaceSignals() {
        mouthSamples = []
        isMouthActive = nil
        livenessWindowStart = nil
    }

    /// Starts (or restarts) the head-turn challenge with a randomised
    /// direction sequence. Call from the setup screen; observe `challengeState`.
    public func beginLivenessChallenge(at now: Date = Date()) {
        challengeSteps = Bool.random() ? [.left, .right] : [.right, .left]
        challengeState = .prompting(turn: challengeSteps[0], step: 1, total: challengeSteps.count)
        challengeDeadline = now.addingTimeInterval(challengeStepTimeout)
    }

    /// Advances the challenge from per-frame yaw. Internal for tests; driven by
    /// `handleValues` in production.
    func updateLivenessChallenge(yaw: Double, faceCount: Int, at now: Date) {
        guard case .prompting(let turn, let step, let total) = challengeState else { return }

        if let deadline = challengeDeadline, now > deadline {
            challengeState = .failed("Head turn not detected in time — tap Retry")
            challengeDeadline = nil
            fire(IntegrityFinding(
                category: .livenessAnomaly, severity: .medium,
                detail: "Liveness challenge failed — requested head turn was not performed"
            ))
            return
        }
        guard faceCount == 1 else { return }

        let satisfied = switch turn {
        case .right: yaw >  challengeYawThreshold
        case .left:  yaw < -challengeYawThreshold
        }
        guard satisfied else { return }

        if step >= total {
            challengeState = .passed
            challengeDeadline = nil
        } else {
            challengeState = .prompting(turn: challengeSteps[step], step: step + 1, total: total)
            challengeDeadline = now.addingTimeInterval(challengeStepTimeout)
        }
    }

    /// Tracks lip separation over a short rolling window. Speaking swings the
    /// separation; a still (or photographed) mouth doesn't.
    func updateMouthActivity(_ openness: Double?, at now: Date) {
        guard let openness else { return }
        mouthSamples.append((t: now, v: openness))
        mouthSamples.removeAll { now.timeIntervalSince($0.t) > mouthSampleWindow }
        guard mouthSamples.count >= 4 else {
            isMouthActive = nil
            return
        }
        let values = mouthSamples.map(\.v)
        isMouthActive = (values.max()! - values.min()!) > mouthActivitySwing
    }

    /// Detects blinks as EAR drops below `blinkRatio` of a per-person rolling
    /// baseline, and fires a liveness finding when no blink is seen for
    /// `noBlinkWindow` — the signature of a photo or replayed still.
    func updateBlinkLiveness(ear: Double?, at now: Date) {
        guard let ear, ear > 0 else { return }

        guard let baseline = earBaseline else {
            earBaseline = ear
            earSampleCount = 1
            livenessWindowStart = now
            return
        }

        if ear < baseline * blinkRatio {
            blinkCount += 1
            livenessWindowStart = now
        } else {
            // Slow EMA over open-eye samples only, so blinks don't drag the
            // baseline down toward the blink threshold.
            earBaseline = baseline * 0.95 + ear * 0.05
            earSampleCount += 1
        }

        // Don't judge until the baseline has settled on this person's face.
        guard earSampleCount >= earWarmupSamples else { return }
        if livenessWindowStart == nil { livenessWindowStart = now }
        if let start = livenessWindowStart,
           now.timeIntervalSince(start) >= noBlinkWindow {
            livenessWindowStart = now
            noBlinkEpisode += 1
            let ep = noBlinkEpisode > 1 ? " (ep\(noBlinkEpisode))" : ""
            fire(IntegrityFinding(
                category: .livenessAnomaly, severity: .medium,
                detail: "No blink detected for \(Int(noBlinkWindow))+ s — possible photo or replayed video\(ep)"
            ))
        }
    }
}

// MARK: - CGImage → CVPixelBuffer (nonisolated — called from visionQueue)

private extension VisionProctor {

    /// Renders a CGImage into a fresh BGRA CVPixelBuffer so FaceEmbedder can
    /// crop and resize it on the same queue without AVFoundation involvement.
    nonisolated static func cgImageToPixelBuffer(_ cgImage: CGImage) -> CVPixelBuffer? {
        let w = cgImage.width, h = cgImage.height
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, nil, &pb)
        guard let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let ctx = CGContext(
            data: CVPixelBufferGetBaseAddress(pb),
            width: w, height: h,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                      | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h)))
        return pb
    }
}

// MARK: - Landmark normalization (nonisolated — called from visionQueue)

private extension VisionProctor {

    /// Returns left and right eye centres in Vision-normalised image coordinates
    /// (bottom-left origin, [0,1]).  The VNFaceLandmarkRegion2D points are in
    /// bounding-box-local coordinates, so we multiply by the bbox to get image coords.
    nonisolated static func eyeCenters(from obs: VNFaceObservation?) -> (CGPoint?, CGPoint?) {
        guard let obs,
              let lmk = obs.landmarks,
              let lePts = lmk.leftEye?.normalizedPoints,  !lePts.isEmpty,
              let rePts = lmk.rightEye?.normalizedPoints, !rePts.isEmpty
        else { return (nil, nil) }
        let bb = obs.boundingBox
        func toImage(_ p: CGPoint) -> CGPoint {
            CGPoint(x: bb.origin.x + p.x * bb.width,
                    y: bb.origin.y + p.y * bb.height)
        }
        return (toImage(centroid(lePts)), toImage(centroid(rePts)))
    }

    /// Returns face-local normalised key-point positions for identity comparison.
    ///
    /// Coordinate system: origin = eye midpoint, unit = inter-ocular distance (IOU).
    /// This factors out head translation and scale so only face *geometry* is compared.
    ///
    /// Points chosen for discrimination:
    ///   - Left / right eyebrow centroids  (brow height, arch — highly person-specific)
    ///   - Nose crest centroid             (nose bridge width / height)
    ///   - Nose tip                        (nose length below eyes)
    ///   - Outer-lip left / right halves   (mouth width, lip thickness)
    ///   - Chin tip from faceContour       (face shape: pointed / round / square)
    ///
    /// NOTE: left/right eye centroids are NOT included — they trivially normalise to
    /// (±0.5, 0) for every person and carry zero discriminative information.
    nonisolated static func normalizeLandmarks(_ obs: VNFaceObservation?) -> [CGPoint]? {
        guard let lm = obs?.landmarks,
              let leftEyePts  = lm.leftEye?.normalizedPoints,  !leftEyePts.isEmpty,
              let rightEyePts = lm.rightEye?.normalizedPoints, !rightEyePts.isEmpty
        else { return nil }

        let leftEye  = centroid(leftEyePts)
        let rightEye = centroid(rightEyePts)
        let mid = CGPoint(x: (leftEye.x + rightEye.x) / 2,
                          y: (leftEye.y + rightEye.y) / 2)
        let iou = hypot(rightEye.x - leftEye.x, rightEye.y - leftEye.y)
        guard iou > 1e-6 else { return nil }

        func norm(_ p: CGPoint) -> CGPoint {
            CGPoint(x: (p.x - mid.x) / iou, y: (p.y - mid.y) / iou)
        }

        var result: [CGPoint] = []

        // Eyebrows — arch height + position above eyes is one of the most
        // person-specific facial features.
        if let pts = lm.leftEyebrow?.normalizedPoints,  !pts.isEmpty { result.append(norm(centroid(pts))) }
        if let pts = lm.rightEyebrow?.normalizedPoints, !pts.isEmpty { result.append(norm(centroid(pts))) }

        // Nose bridge and tip — reveals nose length, bridge width.
        if let pts = lm.noseCrest?.normalizedPoints, !pts.isEmpty    { result.append(norm(centroid(pts))) }
        if let pts = lm.nose?.normalizedPoints,      !pts.isEmpty    { result.append(norm(pts.last!))      }

        // Mouth — split outer lip into left / right halves so corner position
        // and mouth width contribute independently.
        if let pts = lm.outerLips?.normalizedPoints, pts.count >= 4 {
            let half = pts.count / 2
            result.append(norm(centroid(Array(pts[0..<half]))))
            result.append(norm(centroid(Array(pts[half...]))))
        }

        // Chin — bottom-centre of faceContour encodes face shape (oval/round/square).
        if let pts = lm.faceContour?.normalizedPoints, !pts.isEmpty {
            result.append(norm(pts[pts.count / 2]))
        }

        guard result.count >= 4 else { return nil }
        return result
    }

    nonisolated static func centroid(_ points: [CGPoint]) -> CGPoint {
        CGPoint(
            x: points.map(\.x).reduce(0, +) / Double(points.count),
            y: points.map(\.y).reduce(0, +) / Double(points.count)
        )
    }

    /// Mean eye-aspect-ratio across both eyes, in bounding-box-local units.
    nonisolated static func eyeAspectRatio(from obs: VNFaceObservation?) -> Double? {
        guard let lm = obs?.landmarks else { return nil }
        let ears = [lm.leftEye, lm.rightEye]
            .compactMap { $0?.normalizedPoints }
            .compactMap { aspectRatio(of: $0) }
        guard !ears.isEmpty else { return nil }
        return ears.reduce(0, +) / Double(ears.count)
    }

    /// Vertical lip separation normalised by inter-ocular distance, so the
    /// value is comparable regardless of how close the candidate sits.
    /// Prefers innerLips (actual mouth opening); falls back to outerLips.
    nonisolated static func mouthOpenness(from obs: VNFaceObservation?) -> Double? {
        guard let lm = obs?.landmarks,
              let lips = (lm.innerLips ?? lm.outerLips)?.normalizedPoints, lips.count >= 3,
              let lePts = lm.leftEye?.normalizedPoints,  !lePts.isEmpty,
              let rePts = lm.rightEye?.normalizedPoints, !rePts.isEmpty
        else { return nil }
        let le = centroid(lePts), re = centroid(rePts)
        let iou = hypot(re.x - le.x, re.y - le.y)
        guard iou > 1e-6,
              let minY = lips.map(\.y).min(), let maxY = lips.map(\.y).max()
        else { return nil }
        return Double(maxY - minY) / Double(iou)
    }
}
