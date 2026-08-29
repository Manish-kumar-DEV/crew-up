import Foundation
#if canImport(AppKit)
import AppKit
#endif
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(AVFoundation)
import AVFoundation
#endif
#if canImport(CoreAudio)
import CoreAudio
#endif
#if canImport(IOBluetooth)
import IOBluetooth
#endif

/// A detector inspects the machine for one class of integrity risk and returns
/// any findings observed at this instant. Detectors are intentionally cheap and
/// synchronous so the monitor can poll them on a tight cadence.
public protocol IntegrityDetector: Sendable {
    var category: IntegrityCategory { get }
    func scan() -> [IntegrityFinding]
    /// Called by the monitor when a new session begins so stateful detectors
    /// can re-baseline (e.g. the clipboard change count) instead of reporting
    /// activity that happened between sessions.
    func sessionWillStart()
}

public extension IntegrityDetector {
    func sessionWillStart() {}
}

// MARK: - Process enumeration

/// Enumerates every process on the system via libproc. Unlike
/// `NSWorkspace.runningApplications` — which only lists Launch Services–registered
/// applications — this sees launchd daemons (`screencaptured`, `screensharingd`)
/// and cheat tools running as bare binaries outside a .app bundle.
enum ProcessLister {
    /// Lowercased executable names of all running processes.
    static func allProcessNames() -> Set<String> {
        var pidCount = proc_listallpids(nil, 0)
        guard pidCount > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(pidCount) + 64)
        pidCount = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard pidCount > 0 else { return [] }

        var names = Set<String>()
        var buf = [CChar](repeating: 0, count: 4096)
        for pid in pids.prefix(Int(pidCount)) where pid > 0 {
            // proc_pidpath gives the full executable path; proc_name is the
            // fallback for processes whose path we cannot read (truncated to
            // 32 chars, still enough for name matching).
            if proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 {
                let path = String(cString: buf)
                names.insert(URL(fileURLWithPath: path).lastPathComponent.lowercased())
            } else if proc_name(pid, &buf, UInt32(buf.count)) > 0 {
                names.insert(String(cString: buf).lowercased())
            }
        }
        return names
    }
}

// MARK: - Overlay / cheat-tool process detection

/// The extra names fetched from crewup-server's `GET /blocklist`, carried
/// from `InterviewViewModel` to both places that construct
/// `OverlayProcessDetector` (the live `IntegrityMonitor` and the pre-flight
/// `PreflightEvaluator`) so the two stay in sync.
public struct OverlayBlocklist: Equatable, Sendable {
    public let bundleIDs: Set<String>
    public let processNames: Set<String>

    public init(bundleIDs: Set<String>, processNames: Set<String>) {
        self.bundleIDs = bundleIDs
        self.processNames = processNames
    }
}

/// Flags known interview-overlay tools by bundle identifier and process name.
/// These render answers "under" the screen-capture layer, so the durable signal
/// is that their *process* is running, not what's on screen.
public struct OverlayProcessDetector: IntegrityDetector {
    public let category: IntegrityCategory = .overlayProcess

    /// Known offenders, hard-coded as the offline floor.
    public static let knownBundleIDs: Set<String> = [
        "com.cluely.app",
        "com.interviewcoder.app",
    ]
    public static let knownProcessNames: Set<String> = [
        "cluely",
        "interview coder",
        "interviewcoder",
        "leetcode whisperer",
    ]

    /// Additional entries merged in for this instance — fetched from
    /// crewup-server's GET /blocklist at session start when the session
    /// token carries a reportEndpoint. Empty for offline sessions, which
    /// then rely solely on the hard-coded lists above.
    private let extraBundleIDs: Set<String>
    private let extraProcessNames: Set<String>

    public init(extraBundleIDs: Set<String> = [], extraProcessNames: Set<String> = []) {
        self.extraBundleIDs = extraBundleIDs
        self.extraProcessNames = extraProcessNames
    }

    public func scan() -> [IntegrityFinding] {
        #if canImport(AppKit)
        let bundleIDs = Self.knownBundleIDs.union(extraBundleIDs)
        let processNames = Self.knownProcessNames.union(extraProcessNames)

        var findings: [IntegrityFinding] = []
        var flagged = Set<String>()
        for app in NSWorkspace.shared.runningApplications {
            let bundle = app.bundleIdentifier?.lowercased() ?? ""
            let name = app.localizedName?.lowercased() ?? ""
            if bundleIDs.contains(bundle)
                || processNames.contains(where: { name.contains($0) }) {
                let display = app.localizedName ?? bundle
                if flagged.insert(display.lowercased()).inserted {
                    findings.append(IntegrityFinding(
                        category: category,
                        severity: .critical,
                        detail: "Known overlay tool running: \(display)"
                    ))
                }
            }
        }

        // Bare-binary scan — NSWorkspace only sees Launch Services apps, so a
        // cheat tool launched as a plain process (dev build, renamed .app
        // stripped to its executable) never appears there.
        let processes = ProcessLister.allProcessNames()
        for known in processNames {
            let squashed = known.replacingOccurrences(of: " ", with: "")
            if let match = processes.first(where: { $0.contains(known) || $0.contains(squashed) }),
               flagged.insert(match).inserted {
                findings.append(IntegrityFinding(
                    category: category,
                    severity: .critical,
                    detail: "Known overlay tool running: \(match)"
                ))
            }
        }
        return findings
        #else
        return []
        #endif
    }
}

// MARK: - Capture-hidden window detection

/// Flags apps whose on-screen windows are excluded from screen capture
/// (`NSWindow.sharingType = .none`). Overlay cheat tools rely on exactly this
/// mechanism to stay invisible in shared screens and recordings — so the hiding
/// trick itself becomes the durable, name-independent signal, catching tools
/// that renamed themselves past `OverlayProcessDetector`'s list.
///
/// Apple system UI and this app's own window (see `WindowSharingPreventer`) are
/// excluded; a handful of privacy-conscious third-party apps (password managers)
/// can also trip this, which is why the finding names the app for the reviewer.
public struct CaptureHiddenWindowDetector: IntegrityDetector {
    public let category: IntegrityCategory = .overlayProcess
    public init() {}

    public func scan() -> [IntegrityFinding] {
        #if canImport(CoreGraphics) && canImport(AppKit)
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let infos = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var findings: [IntegrityFinding] = []
        var flaggedOwners = Set<String>()
        let myPID = Int(getpid())

        for info in infos {
            // kCGWindowSharingNone == 0: the window is excluded from capture.
            guard let sharing = info[kCGWindowSharingState as String] as? Int,
                  sharing == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? Int,
                  pid != myPID
            else { continue }

            // Apple system agents legitimately hide UI from capture.
            if let app = NSRunningApplication(processIdentifier: pid_t(pid)),
               app.bundleIdentifier?.hasPrefix("com.apple.") == true { continue }
            var buf = [CChar](repeating: 0, count: 4096)
            if proc_pidpath(pid_t(pid), &buf, UInt32(buf.count)) > 0 {
                let path = String(cString: buf)
                if path.hasPrefix("/System/") || path.hasPrefix("/usr/") { continue }
            }

            // Ignore tiny utility/indicator windows.
            if let bounds = info[kCGWindowBounds as String] as? [String: Any],
               let w = bounds["Width"] as? Double, let h = bounds["Height"] as? Double,
               w < 40 || h < 40 { continue }

            let owner = (info[kCGWindowOwnerName as String] as? String) ?? "pid \(pid)"
            guard flaggedOwners.insert(owner.lowercased()).inserted else { continue }
            findings.append(IntegrityFinding(
                category: category,
                severity: .high,
                detail: "App is hiding a window from screen capture: \(owner)"
            ))
        }
        return findings
        #else
        return []
        #endif
    }
}

// MARK: - Screen sharing / recording detection

/// Flags active screen-recording, sharing, or remote access. Two complementary
/// strategies:
///
/// 1. CGWindowList scan — checks on-screen window owner names against a list
///    of known capture apps (Zoom, OBS, Loom, QuickTime, etc.). Catches third-party
///    tools and the macOS built-in recording toolbar (`screencaptureui`).
///
/// 2. libproc process scan — `screencaptured` (built-in Cmd+Shift+5 recording)
///    and `screensharingd` (macOS Screen Sharing host) are launchd daemons with
///    no on-screen window, and NSWorkspace never lists daemons, so they are only
///    visible through full process enumeration. The same scan surfaces
///    third-party remote-access hosts (TeamViewer, AnyDesk, …) whose background
///    services mean someone may be viewing or controlling the machine.
public struct ScreenSharingDetector: IntegrityDetector {
    public let category: IntegrityCategory = .screenSharing

    /// On-screen window owners known to be screen-capture tools.
    static let captureOwners: Set<String> = [
        "zoom.us", "obs", "screenflow", "loom", "quicktime player",
        "msteams", "screen sharing",
        "screencaptureui",   // macOS built-in recording toolbar (Cmd+Shift+5)
        // "google chrome helper" intentionally excluded — appears for all web browsing.
    ]

    /// Daemons that run only while the screen is actively recorded or shared.
    static let activeCaptureProcesses: Set<String> = [
        "screencaptured",    // built-in screen recording (Cmd+Shift+5 → Record)
        "screensharingd",    // macOS Screen Sharing / Remote Management host
    ]

    /// Remote-access hosts. Their background services run whenever the software
    /// is installed — presence is a risk signal, not proof of an active session,
    /// hence the lower severity.
    static let remoteAccessProcesses: Set<String> = [
        "teamviewer",
        "anydesk",
        "rustdesk",
        "remoting_me2me_host",   // Chrome Remote Desktop host
    ]

    public init() {}

    public func scan() -> [IntegrityFinding] {
        var findings: [IntegrityFinding] = []

        // ── Strategy 1: on-screen window owner names ──────────────────────────
        #if canImport(CoreGraphics)
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        if let infos = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] {
            var owners = Set<String>()
            for info in infos {
                if let owner = info[kCGWindowOwnerName as String] as? String {
                    owners.insert(owner.lowercased())
                }
            }
            let windowFindings = Self.captureOwners
                .filter { candidate in owners.contains(where: { $0.contains(candidate) }) }
                .map { owner in
                    IntegrityFinding(
                        category: category,
                        severity: .medium,
                        detail: "Screen-capture-capable app on screen: \(owner)"
                    )
                }
            findings.append(contentsOf: windowFindings)
        }
        #endif

        // ── Strategy 2: capture daemons + remote-access hosts ─────────────────
        let processes = ProcessLister.allProcessNames()
        for daemon in Self.activeCaptureProcesses
        where processes.contains(where: { $0.contains(daemon) }) {
            findings.append(IntegrityFinding(
                category: category,
                severity: .high,
                detail: "Screen recording or sharing is active (\(daemon) running)"
            ))
        }
        for host in Self.remoteAccessProcesses
        where processes.contains(where: { $0.contains(host) }) {
            findings.append(IntegrityFinding(
                category: category,
                severity: .medium,
                detail: "Remote-access software running: \(host)"
            ))
        }

        return findings
    }
}

// MARK: - Secondary display detection

/// Flags any monitor beyond the primary — a common place to stage answers — and
/// active display mirroring. Mirroring needs its own check: NSScreen reports a
/// mirror set as a single screen, so duplicating the display to a TV or iPad
/// (AirPlay, Sidecar mirroring) for a helper in another room is invisible to
/// the screen-count check.
public struct SecondaryDisplayDetector: IntegrityDetector {
    public let category: IntegrityCategory = .secondaryDisplay
    public init() {}

    public func scan() -> [IntegrityFinding] {
        #if canImport(AppKit)
        var findings: [IntegrityFinding] = []

        let count = NSScreen.screens.count
        if count > 1 {
            findings.append(IntegrityFinding(
                category: category,
                severity: .high,
                detail: "\(count) displays attached; secondary screens must be disconnected"
            ))
        }

        var onlineCount: UInt32 = 0
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: 16)
        if CGGetOnlineDisplayList(UInt32(displayIDs.count), &displayIDs, &onlineCount) == .success,
           displayIDs.prefix(Int(onlineCount)).contains(where: { CGDisplayIsInMirrorSet($0) != 0 }) {
            findings.append(IntegrityFinding(
                category: category,
                severity: .high,
                detail: "Display mirroring is active — the screen is being duplicated to another display"
            ))
        }

        return findings
        #else
        return []
        #endif
    }
}

// MARK: - Clipboard activity detection

/// Detects pastes during an answer by watching `NSPasteboard.changeCount`. The
/// monitor calls `scan()` repeatedly; a bump in the count between calls means
/// the clipboard changed (a copy or paste) while the candidate was answering.
public final class ClipboardActivityDetector: IntegrityDetector, @unchecked Sendable {
    public let category: IntegrityCategory = .clipboardActivity
    private var lastChangeCount: Int
    private var eventCount = 0

    public init() {
        #if canImport(AppKit)
        self.lastChangeCount = NSPasteboard.general.changeCount
        #else
        self.lastChangeCount = 0
        #endif
    }

    /// Re-baseline so clipboard use between sessions isn't reported as a
    /// finding on the new session's first scan.
    public func sessionWillStart() {
        #if canImport(AppKit)
        lastChangeCount = NSPasteboard.general.changeCount
        #endif
        eventCount = 0
    }

    /// Event-numbered detail so the monitor's `category|detail` de-dupe records
    /// every distinct clipboard event instead of collapsing them into one.
    static func detail(forEvent n: Int) -> String {
        n > 1 ? "Clipboard changed during the session (\(n)×)"
              : "Clipboard changed during the session"
    }

    public func scan() -> [IntegrityFinding] {
        #if canImport(AppKit)
        let current = NSPasteboard.general.changeCount
        defer { lastChangeCount = current }
        guard current != lastChangeCount else { return [] }
        eventCount += 1
        return [IntegrityFinding(
            category: category,
            severity: .low,
            detail: Self.detail(forEvent: eventCount)
        )]
        #else
        return []
        #endif
    }
}

// MARK: - Virtual machine detection

/// Flags sessions running under a hypervisor (a common sandbox for staging
/// scripted answers). Uses the `kern.hv_vmm_present` sysctl.
public struct VirtualMachineDetector: IntegrityDetector {
    public let category: IntegrityCategory = .virtualMachine
    public init() {}

    public func scan() -> [IntegrityFinding] {
        var present: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let result = sysctlbyname("kern.hv_vmm_present", &present, &size, nil, 0)
        guard result == 0, present != 0 else { return [] }
        return [IntegrityFinding(
            category: category,
            severity: .high,
            detail: "Session is running inside a virtual machine"
        )]
    }
}

// MARK: - Virtual camera detection

/// Flags virtual/synthetic camera devices (OBS Virtual Camera, ManyCam, …).
/// A virtual camera can replay a pre-recorded loop of the candidate, defeating
/// the entire vision-proctoring pipeline, so mere presence is high severity —
/// and critical when the virtual device is the system default the capture
/// session would pick up.
public struct VirtualCameraDetector: IntegrityDetector {
    public let category: IntegrityCategory = .virtualCamera

    /// kIOAudioDeviceTransportTypeVirtual ('virt') — the transport CoreMediaIO
    /// reports for software cameras.
    static let virtualTransport: Int32 = 0x7669_7274

    /// Known virtual-camera product names (matched case-insensitively) for
    /// devices that misreport their transport type. Camo is listed by name even
    /// though its transport is usually 'virt' — belt and braces for the one
    /// virtual camera regularly present on real candidate machines.
    static let knownVirtualNames: [String] = [
        "obs virtual", "manycam", "camtwist", "snap camera", "virtual camera", "virtualcam",
        "camo",
    ]

    /// Case-insensitive name match, exposed for tests.
    static func isKnownVirtualName(_ name: String) -> Bool {
        let lowered = name.lowercased()
        return knownVirtualNames.contains(where: { lowered.contains($0) })
    }

    public init() {}

    public func scan() -> [IntegrityFinding] {
        #if canImport(AVFoundation)
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video,
            position: .unspecified
        )
        let defaultID = AVCaptureDevice.default(for: .video)?.uniqueID
        var findings: [IntegrityFinding] = []
        for device in discovery.devices {
            let isVirtual = device.transportType == Self.virtualTransport
                || Self.isKnownVirtualName(device.localizedName)
            guard isVirtual else { continue }
            let isDefault = device.uniqueID == defaultID
            findings.append(IntegrityFinding(
                category: category,
                severity: isDefault ? .critical : .high,
                detail: isDefault
                    ? "Virtual camera is the active default camera: \(device.localizedName) — feed cannot be trusted"
                    : "Virtual camera device present: \(device.localizedName)"
            ))
        }
        return findings
        #else
        return []
        #endif
    }
}

// MARK: - Virtual audio device detection

/// Flags virtual and aggregate CoreAudio devices (BlackHole, Loopback,
/// Soundflower, VB-Cable, …). These route audio between apps — the plumbing for
/// streaming interview audio to a helper, or for feeding synthetic audio into
/// the mic. A virtual device that is the *default input* is critical: the ASR
/// transcript can no longer be trusted to be the candidate's live voice.
public struct VirtualAudioDeviceDetector: IntegrityDetector {
    public let category: IntegrityCategory = .virtualAudio

    /// Known virtual-audio product names, for devices that report a hardware
    /// transport type anyway. "camo" covers Camo's virtual microphone, the
    /// audio half of the virtual camera regularly present on real machines.
    static let knownVirtualNames: [String] = [
        "blackhole", "loopback", "soundflower", "vb-cable", "vb cable", "ishowu audio",
        "camo",
    ]

    /// Case-insensitive name match, exposed for tests.
    static func isKnownVirtualName(_ name: String) -> Bool {
        let lowered = name.lowercased()
        return knownVirtualNames.contains(where: { lowered.contains($0) })
    }

    public init() {}

    public func scan() -> [IntegrityFinding] {
        #if canImport(CoreAudio)
        let defaultInput = Self.defaultInputDeviceID()
        var findings: [IntegrityFinding] = []
        for deviceID in Self.allDeviceIDs() {
            let name = Self.name(of: deviceID) ?? "audio device \(deviceID)"
            let transport = Self.transportType(of: deviceID)
            let isVirtual = transport == kAudioDeviceTransportTypeVirtual
                || transport == kAudioDeviceTransportTypeAggregate
                || Self.isKnownVirtualName(name)
            guard isVirtual else { continue }
            let isDefaultInput = deviceID == defaultInput
            findings.append(IntegrityFinding(
                category: category,
                severity: isDefaultInput ? .critical : .medium,
                detail: isDefaultInput
                    ? "Virtual audio device is the active microphone: \(name) — audio input cannot be trusted"
                    : "Virtual audio device present: \(name) — audio can be routed to another app"
            ))
        }
        return findings
        #else
        return []
        #endif
    }

    #if canImport(CoreAudio)
    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    static func allDeviceIDs() -> [AudioDeviceID] {
        var addr = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr
        else { return [] }
        return ids
    }

    private static func defaultInputDeviceID() -> AudioDeviceID? {
        var addr = address(kAudioHardwarePropertyDefaultInputDevice)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr,
              id != 0 else { return nil }
        return id
    }

    private static func transportType(of id: AudioDeviceID) -> UInt32? {
        var addr = address(kAudioDevicePropertyTransportType)
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &transport) == noErr else { return nil }
        return transport
    }

    private static func name(of id: AudioDeviceID) -> String? {
        var addr = address(kAudioObjectPropertyName)
        var cfName: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &cfName) { ptr in
            AudioObjectGetPropertyData(id, &addr, 0, nil, &size, ptr)
        }
        guard status == noErr else { return nil }
        let name = cfName as String
        return name.isEmpty ? nil : name
    }
    #endif
}

// MARK: - Bluetooth device detection

/// Flags connected Bluetooth peripherals — headphones and earbuds are a live
/// audio channel a coach can whisper answers through, invisible to the on-screen
/// checks. Presence isn't proof (a Bluetooth mouse is harmless), so this is a
/// `.medium` signal; the pre-flight gate turns it into a must-disconnect step.
///
/// Uses IOBluetooth's paired-device list rather than CoreBluetooth: CoreBluetooth
/// (`CBCentralManager`) only surfaces BLE peripherals it is actively scanning for
/// and would miss a connected classic-audio headset entirely.
public struct BluetoothDeviceDetector: IntegrityDetector {
    public let category: IntegrityCategory = .bluetoothDevice

    /// Names of currently-connected Bluetooth devices. Injectable so the finding
    /// logic is unit-testable without real hardware; the default queries the OS.
    let connectedDeviceNames: @Sendable () -> [String]

    public init(
        connectedDeviceNames: @escaping @Sendable () -> [String]
            = BluetoothDeviceDetector.systemConnectedDeviceNames
    ) {
        self.connectedDeviceNames = connectedDeviceNames
    }

    public func scan() -> [IntegrityFinding] {
        connectedDeviceNames().map { name in
            IntegrityFinding(
                category: category,
                severity: .medium,
                detail: "Bluetooth device connected: \(name) — disconnect before the interview"
            )
        }
    }

    #if canImport(IOBluetooth)
    @Sendable public static func systemConnectedDeviceNames() -> [String] {
        guard let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] else { return [] }
        return paired
            .filter { $0.isConnected() }
            .map { $0.name ?? $0.addressString ?? "Unknown Bluetooth device" }
    }
    #else
    @Sendable public static func systemConnectedDeviceNames() -> [String] { [] }
    #endif
}
