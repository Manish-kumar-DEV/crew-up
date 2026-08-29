import Foundation

/// One environment check surfaced to the candidate before the interview starts.
/// Each check maps to one or more integrity detectors; its status is derived
/// from the worst-severity finding those detectors currently return.
public struct PreflightCheck: Identifiable, Sendable, Equatable {
    /// `blocked` disables "Begin interview" until resolved (hard evidence: a VM,
    /// a virtual camera, an active screen share). `warn` is advisory — the
    /// candidate is asked to fix it (e.g. disconnect headphones) but may proceed.
    public enum Status: Sendable {
        case pass
        case warn
        case blocked
    }

    public let id: String
    public let title: String
    public let status: Status
    /// The offending app/device/display name, when a detector named one.
    public let detail: String?

    public init(id: String, title: String, status: Status, detail: String?) {
        self.id = id
        self.title = title
        self.status = status
        self.detail = detail
    }
}

/// Turns the environment detectors into the staged pre-flight checklist. Pure and
/// finding-driven so it is unit-testable without real hardware: `evaluate` takes
/// findings, `evaluateEnvironment` runs the live detectors and feeds them in.
public enum PreflightEvaluator {
    struct CheckSpec {
        let id: String
        let title: String
        let categories: [IntegrityCategory]
    }

    /// One spec per candidate-facing check. `CaptureHiddenWindowDetector` is
    /// deliberately excluded from the gate (it also trips on privacy apps like
    /// password managers); it still runs during the live interview.
    static let specs: [CheckSpec] = [
        CheckSpec(id: "apps",        title: "No prohibited apps running",     categories: [.overlayProcess]),
        CheckSpec(id: "screenshare", title: "Screen not shared or recorded",  categories: [.screenSharing]),
        CheckSpec(id: "display",     title: "Single display connected",       categories: [.secondaryDisplay]),
        CheckSpec(id: "vm",          title: "Running on real hardware",       categories: [.virtualMachine]),
        CheckSpec(id: "camera",      title: "Real camera in use",             categories: [.virtualCamera]),
        CheckSpec(id: "audio",       title: "Real microphone in use",         categories: [.virtualAudio]),
        CheckSpec(id: "bluetooth",   title: "No Bluetooth devices connected", categories: [.bluetoothDevice]),
    ]

    /// Detectors run for the pre-flight gate. Camera/mic/vision liveness is
    /// handled separately by the live `VisionProctor` UI, not here.
    /// `serverBlocklist` mirrors whatever `IntegrityMonitor.applyOverlayBlocklist`
    /// picked up from `GET /blocklist`, so the pre-flight checklist — which
    /// re-scans every 2s while still on the setup screen — doesn't disagree
    /// with the live interview scan about what counts as a prohibited app.
    static func environmentDetectors(serverBlocklist: OverlayBlocklist? = nil) -> [IntegrityDetector] {
        [
            OverlayProcessDetector(
                extraBundleIDs: serverBlocklist?.bundleIDs ?? [],
                extraProcessNames: serverBlocklist?.processNames ?? []
            ),
            ScreenSharingDetector(),
            SecondaryDisplayDetector(),
            VirtualMachineDetector(),
            VirtualCameraDetector(),
            VirtualAudioDeviceDetector(),
            BluetoothDeviceDetector(),
        ]
    }

    public static func evaluate(findings: [IntegrityFinding]) -> [PreflightCheck] {
        specs.map { spec in
            let relevant = findings.filter { spec.categories.contains($0.category) }
            let status: PreflightCheck.Status
            switch relevant.map(\.severity).max() {
            case .none, .info:
                status = .pass
            case .low, .medium:
                status = .warn
            case .high, .critical:
                status = .blocked
            }
            return PreflightCheck(id: spec.id, title: spec.title, status: status, detail: relevant.first?.detail)
        }
    }

    public static func evaluateEnvironment(serverBlocklist: OverlayBlocklist? = nil) -> [PreflightCheck] {
        evaluate(findings: environmentDetectors(serverBlocklist: serverBlocklist).flatMap { $0.scan() })
    }

    /// The gate: "Begin interview" is allowed only when no check is `blocked`.
    /// `warn` checks (e.g. a connected Bluetooth device) surface a fix-me note
    /// but do not block.
    public static func canProceed(_ checks: [PreflightCheck]) -> Bool {
        !checks.contains { $0.status == .blocked }
    }
}
