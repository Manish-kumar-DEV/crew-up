import Foundation
import Combine
#if canImport(AppKit)
import AppKit
#endif

/// Polls the integrity detectors on a cadence while an interview is in progress,
/// accumulates de-duplicated findings, and republishes a live integrity score.
///
/// `@MainActor` because it is an `ObservableObject` driving SwiftUI; the detector
/// scans are cheap and synchronous, so polling on the main actor is fine for
/// slice 1. If detectors grow heavier, move `tick()` to a background executor.
@MainActor
public final class IntegrityMonitor: ObservableObject {
    @Published public private(set) var findings: [IntegrityFinding] = []
    @Published public private(set) var integrityScore: Double = 1.0
    @Published public private(set) var isMonitoring: Bool = false

    private var detectors: [IntegrityDetector]
    private let interval: TimeInterval
    private var task: Task<Void, Never>?
    #if canImport(AppKit)
    private var focusObserver: NSObjectProtocol?
    private var windowFocusLossCount = 0
    #endif

    /// De-dupe key so we record a category/detail combo at most once.
    private var seen = Set<String>()

    /// Vision-based camera proctoring (face detection, gaze tracking).
    public let visionProctor = VisionProctor()

    /// Microphone-level background audio detection (coaching via speaker).
    public let audioAnomalyMonitor = AudioAnomalyMonitor()

    public nonisolated init(
        detectors: [IntegrityDetector] = IntegrityMonitor.defaultDetectors(),
        interval: TimeInterval = 2.0
    ) {
        self.detectors = detectors
        self.interval = interval
    }

    public nonisolated static func defaultDetectors() -> [IntegrityDetector] {
        [
            OverlayProcessDetector(),
            CaptureHiddenWindowDetector(),
            ScreenSharingDetector(),
            SecondaryDisplayDetector(),
            ClipboardActivityDetector(),
            VirtualMachineDetector(),
            VirtualCameraDetector(),
            VirtualAudioDeviceDetector(),
            BluetoothDeviceDetector(),
        ]
    }

    public func start() {
        guard !isMonitoring else { return }

        // Fresh session: findings from a previous interview in this app launch
        // must not contaminate this session's report or score.
        findings = []
        seen = []
        integrityScore = 1.0
        #if canImport(AppKit)
        windowFocusLossCount = 0
        #endif
        detectors.forEach { $0.sessionWillStart() }

        isMonitoring = true

        // Wire sub-monitors into the shared finding stream.
        visionProctor.onFinding = { [weak self] finding in self?.record(finding) }
        visionProctor.start()
        // Reference is auto-captured from the first stable frame during setup.
        // Do NOT call resetIdentityReference() here — that would throw away the
        // reference already locked to the candidate during the setup screen.
        audioAnomalyMonitor.onFinding = { [weak self] finding in self?.record(finding) }
        // Feed the proctor's lip tracking into the audio monitor so mic audio
        // can be attributed: voice + still mouth = a second person speaking.
        audioAnomalyMonitor.mouthActivityProvider = { [weak self] in
            self?.visionProctor.isMouthActive
        }
        audioAnomalyMonitor.start()

        // Fire on every app-level focus loss so alt-tabs during an answer are caught.
        #if canImport(AppKit)
        focusObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.windowFocusLossCount += 1
                let n = self.windowFocusLossCount
                let detail = n > 1
                    ? "App left foreground during interview (\(n)×)"
                    : "App left foreground during interview"
                self.record(IntegrityFinding(
                    category: .windowFocusLoss,
                    severity: .medium,
                    detail: detail
                ))
            }
        }
        #endif

        // Immediate first scan so pre-existing conditions (a VM, a second
        // monitor) are caught before the candidate sees question one.
        tick()
        task = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(self.interval * 1_000_000_000))
                if Task.isCancelled { break }
                self.tick()
            }
        }
    }

    public func stop() {
        task?.cancel()
        task = nil
        visionProctor.stop()
        audioAnomalyMonitor.stop()
        #if canImport(AppKit)
        if let focusObserver { NotificationCenter.default.removeObserver(focusObserver) }
        focusObserver = nil
        windowFocusLossCount = 0
        #endif
        isMonitoring = false
    }

    /// Record an externally-observed finding (e.g. window focus loss reported by
    /// the view layer) into the same stream.
    public func record(_ finding: IntegrityFinding) {
        ingest([finding])
    }

    /// Merges org-updatable names (fetched from crewup-server's
    /// `GET /blocklist`) into the live overlay-tool scan, or clears back to
    /// the hard-coded offline list when passed `nil` — used at the start of
    /// each new session so one candidate's fetched blocklist can't linger
    /// into the next, unrelated (or offline) one on the same running app.
    /// `detectors` is built once at init — long before a session's
    /// `reportEndpoint` is known — so this is the seam that lets the network
    /// tell it more names after the fact. Safe to call whether or not
    /// `start()` has run yet; the replacement takes effect on the next
    /// `tick()`.
    public func applyOverlayBlocklist(_ blocklist: OverlayBlocklist?) {
        guard let idx = detectors.firstIndex(where: { $0.category == .overlayProcess }) else { return }
        detectors[idx] = OverlayProcessDetector(
            extraBundleIDs: blocklist?.bundleIDs ?? [],
            extraProcessNames: blocklist?.processNames ?? []
        )
    }

    private func tick() {
        let fresh = detectors.flatMap { $0.scan() }
        ingest(fresh)
    }

    private func ingest(_ fresh: [IntegrityFinding]) {
        var added = false
        for finding in fresh {
            let key = "\(finding.category.rawValue)|\(finding.detail)"
            if seen.insert(key).inserted {
                findings.append(finding)
                added = true
            }
        }
        if added {
            integrityScore = IntegrityScoring.score(for: findings)
        }
    }
}
