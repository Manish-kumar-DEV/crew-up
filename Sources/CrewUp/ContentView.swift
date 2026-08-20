import SwiftUI
import AppKit
import CrewUpCore
import AVFoundation
import QuartzCore
import UniformTypeIdentifiers

// MARK: - Root

struct ContentView: View {
    @EnvironmentObject private var vm: InterviewViewModel
    @StateObject private var settings = SettingsStore()

    var body: some View {
        Group {
            switch vm.phase {
            case .landing:      LandingView()
            case .setup:        RoleSetupView()
            case .interviewing: InterviewView()
            case .finalizing:   WaitingView(message: "Scoring the session and writing the report…")
            case .complete:     ReportView()
            }
        }
        .padding(vm.phase == .interviewing || vm.phase == .landing ? 0 : 24)
        .background(WindowSharingPreventer())
        .background(WindowLockdown(locked: vm.phase == .interviewing))
        .observeIntegrity(vm.integrity)
        .environmentObject(settings)
        .environmentObject(vm.integrity.visionProctor)
    }
}

// MARK: - Setup (redesigned)

struct RoleSetupView: View {
    @EnvironmentObject private var vm: InterviewViewModel
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var transcriber: MicrophoneTranscriber
    @EnvironmentObject private var proctor: VisionProctor

    @State private var title        = "Backend Engineer"
    @State private var seniority    = "Senior · L5"
    @State private var competencies = "Distributed Systems, Concurrency, System Design, Data Modeling"
    @State private var context      = ""
    @State private var micStatus    = AVCaptureDevice.authorizationStatus(for: .audio)
    @State private var cameraStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var editingRole  = false
    @State private var showSettings  = false
    @State private var showHistory   = false
    @State private var showTestSheet = false

    @State private var showIDPicker      = false
    @State private var idPhotoName:    String?  = nil
    @State private var idPhotoThumbnail: NSImage? = nil
    @State private var isProcessingID  = false
    @State private var idUploadFailed  = false
    @State private var idMatchWarning: String? = nil
    @State private var showDebugLog = false

    @State private var preflightChecks: [PreflightCheck] = []
    @StateObject private var voiceRecorder = VoiceEnrollmentRecorder()

    private var competencyList: [String] {
        competencies.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private var environmentClean: Bool {
        PreflightEvaluator.canProceed(preflightChecks)
    }

    private var canBegin: Bool {
        micStatus == .authorized
            && cameraStatus == .authorized
            && transcriber.modelState == .ready
            && !competencyList.isEmpty
            && idMatchWarning == nil
            && environmentClean
            && proctor.challengeState == .passed
    }

    var body: some View {
        HStack(alignment: .top, spacing: 24) {
            leftColumn.frame(maxWidth: .infinity, alignment: .leading)
            rightColumn.frame(width: 268)
        }
        .onAppear {
            micStatus    = AVCaptureDevice.authorizationStatus(for: .audio)
            cameraStatus = AVCaptureDevice.authorizationStatus(for: .video)
            if cameraStatus == .authorized { proctor.start() }
            runEnvironmentCheck()
            // A fresh setup screen means a fresh candidate — any voice baseline
            // enrolled by whoever went through setup previously in this app
            // process must not leak into this session's comparisons.
            SpeakerEmbedder.shared.resetBaseline()
            // Pre-fill role from session token if the candidate came from LandingView.
            if let r = vm.pendingRole {
                title        = r.title
                seniority    = r.seniority
                competencies = r.competencies.joined(separator: ", ")
                context      = r.context
            }
        }
        .onChange(of: cameraStatus) { _, new in
            if new == .authorized { proctor.start() }
        }
        // Re-evaluate photo-vs-live match every time the live embedding updates (~3 fps).
        // Without this, the "Photo matches / mismatch" label only updates at upload time.
        .onChange(of: proctor.latestLiveEmbedding) { _, _ in
            guard idPhotoName != nil else { return }
            guard let sim = proctor.compareReferenceAgainstLiveFeed() else { return }
            let threshold = FaceEmbedder.shared.similarityThreshold
            if sim < threshold {
                let pct  = Int(sim * 100)
                let need = Int(threshold * 100)
                idMatchWarning = "Photo doesn't match the person in front of the camera (\(pct)% similarity — needs ≥\(need)%). Upload your own photo or tap Remove."
            } else {
                idMatchWarning = nil
            }
        }
        // Instant re-check when a display is connected or disconnected.
        .onReceive(
            NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
        ) { _ in runEnvironmentCheck() }
        // Poll every 2 s for screen-sharing and overlay-tool changes,
        // which have no OS-level notification we can subscribe to.
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in
            runEnvironmentCheck()
        }
        .sheet(isPresented: $showTestSheet) {
            TranscriptionTestSheet().environmentObject(transcriber)
        }
        .fileImporter(
            isPresented: $showIDPicker,
            allowedContentTypes: [.image]
        ) { result in
            guard case .success(let url) = result else { return }
            guard url.startAccessingSecurityScopedResource() else { return }
            defer { url.stopAccessingSecurityScopedResource() }
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return }
            let name = url.deletingPathExtension().lastPathComponent
            idPhotoThumbnail = NSImage(cgImage: cgImage, size: .zero)
            idUploadFailed = false
            isProcessingID = true
            Task {
                let ok = await proctor.setReferenceFromImage(cgImage)
                await MainActor.run {
                    isProcessingID = false
                    if ok {
                        idPhotoName = name
                        // Immediately compare the uploaded photo against whoever
                        // is currently in front of the camera.
                        if let sim = proctor.compareReferenceAgainstLiveFeed() {
                            let pct = Int(sim * 100)
                            let threshold = Int(FaceEmbedder.shared.similarityThreshold * 100)
                            let method = FaceEmbedder.shared.isAvailable ? "embedding" : "landmark"
                            proctor.appendDebugNote("📷 ID photo uploaded · \(method) · sim=\(pct)% (need ≥\(threshold)%)")
                            if sim < FaceEmbedder.shared.similarityThreshold {
                                if FaceEmbedder.shared.isAvailable {
                                    idMatchWarning = "Photo doesn't match the person in front of the camera (\(pct)% similarity — needs ≥\(threshold)%). Upload your own photo or tap Remove."
                                } else {
                                    idMatchWarning = "Photo face doesn't match the person in front of the camera. Upload your own photo or tap Remove."
                                }
                            } else {
                                idMatchWarning = nil
                            }
                        } else {
                            // nil means either: model not loaded (emb=✗) or no live face captured yet.
                            // Landmark-based photo comparison is too noisy for a single frame — skip it.
                            proctor.appendDebugNote("📷 ID photo uploaded · emb=✗ — upload-time comparison requires CoreML model · interview will use landmark drift detection")
                            idMatchWarning = nil
                        }
                    } else {
                        idPhotoName = nil
                        idPhotoThumbnail = nil
                        idUploadFailed = true
                        idMatchWarning = nil
                    }
                }
            }
        }
    }

    // MARK: - Left column

    private var leftColumn: some View {
        VStack(alignment: .leading, spacing: 20) {
            headerSection
            readinessCard
            roleCard
            actionBar
        }
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("READINESS CHECK")
                .font(.system(size: 10, weight: .semibold))
                .kerning(2)
                .foregroundStyle(.secondary)

            Text("You're a few checks\naway from starting.")
                .font(.system(size: 27, weight: .bold))
                .fixedSize(horizontal: false, vertical: true)

            Text("Crew Up runs your screen locally on this Mac. Confirm access below, then begin when you're ready — the interview is one question at a time.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var readinessCard: some View {
        VStack(spacing: 0) {
            SetupCheckRow(
                icon: "mic.fill", title: "Microphone access",
                subtitle: "Used for live, on-device transcription",
                status: micStatus == .authorized ? .ok("Allowed") : .needsPermission("Allow")
            ) {
                Task {
                    _ = await AVCaptureDevice.requestAccess(for: .audio)
                    micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
                }
            }
            Divider().padding(.horizontal, 14)

            SetupCheckRow(
                icon: "camera.fill", title: "Camera access",
                subtitle: "Face presence for the integrity monitor",
                status: cameraStatus == .authorized ? .ok("Allowed") : .needsPermission("Allow")
            ) {
                Task {
                    _ = await AVCaptureDevice.requestAccess(for: .video)
                    cameraStatus = AVCaptureDevice.authorizationStatus(for: .video)
                    if cameraStatus == .authorized { proctor.start() }
                }
            }
            Divider().padding(.horizontal, 14)

            SetupCheckRow(
                icon: "waveform", title: "On-device transcription",
                subtitle: asrSubtitle, status: asrStatus,
                secondaryLabel: transcriber.modelState == .ready ? "Test voice" : nil
            ) { showTestSheet = true }
            Divider().padding(.horizontal, 14)

            SetupCheckRow(
                icon: "person.text.rectangle",
                title: "Photo ID verification",
                subtitle: idPhotoName.map { "Anchored to: \($0)" }
                    ?? "Optional · Upload a government ID to anchor face comparison",
                status: idPhotoStatus,
                secondaryLabel: isProcessingID ? nil : (idPhotoName == nil ? "Upload" : "Change")
            ) { showIDPicker = true }
            Divider().padding(.horizontal, 14)

            SetupCheckRow(
                icon: "faceid",
                title: "Liveness check",
                subtitle: livenessSubtitle,
                status: livenessStatus,
                secondaryLabel: livenessButtonLabel
            ) { proctor.beginLivenessChallenge() }
            Divider().padding(.horizontal, 14)

            SetupCheckRow(
                icon: "lock.fill", title: "Secure environment",
                subtitle: "No overlays, screen sharing, or extra displays",
                status: environmentClean ? .ok("Verified") : .warn("Issues found")
            )
        }
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(NSColor.separatorColor), lineWidth: 0.5))
    }

    private var idPhotoStatus: SetupCheckRow.Status {
        if isProcessingID { return .spinning }
        if idPhotoName != nil { return .ok("Verified") }
        if idUploadFailed { return .warn("No face found") }
        return .warn("Optional")
    }

    private var livenessSubtitle: String {
        switch proctor.challengeState {
        case .idle:
            return "Prove you're live on camera — follow two quick head turns"
        case .prompting(let turn, let step, let total):
            return "Step \(step) of \(total): turn your head \(turn.rawValue.uppercased()), then back"
        case .passed:
            return "Live person confirmed on camera"
        case .failed(let reason):
            return reason
        }
    }

    private var livenessStatus: SetupCheckRow.Status {
        switch proctor.challengeState {
        case .idle:           return .warn("Required")
        case .prompting:      return .spinning
        case .passed:         return .ok("Verified")
        case .failed:         return .warn("Failed")
        }
    }

    private var livenessButtonLabel: String? {
        switch proctor.challengeState {
        case .idle:      return cameraStatus == .authorized ? "Start" : nil
        case .prompting: return nil
        case .passed:    return "Redo"
        case .failed:    return "Retry"
        }
    }

    private var asrSubtitle: String {
        switch transcriber.modelState {
        case .notStarted:         return "Apple Speech model · Not loaded"
        case .downloading(let p): return "Downloading \(Int(p * 100))%…"
        case .loading:            return "Loading into memory…"
        case .ready:              return "Apple Speech model · 0 bytes uploaded"
        case .failed(let r):      return "Failed: \(r)"
        }
    }

    private var asrStatus: SetupCheckRow.Status {
        switch transcriber.modelState {
        case .notStarted:         return .warn("Not loaded")
        case .downloading(let p): return .progress(p)
        case .loading:            return .spinning
        case .ready:              return .ok("Ready")
        case .failed:             return .warn("Failed")
        }
    }

    // MARK: - Role card

    private var roleCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            if editingRole {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Role configuration").font(.headline)
                        Spacer()
                        Button("Done") { withAnimation { editingRole = false } }
                            .buttonStyle(.borderedProminent).tint(.indigo).controlSize(.small)
                    }
                    TextField("Role title", text: $title)
                        .textFieldStyle(.roundedBorder)
                    TextField("Seniority (e.g. Senior · L5)", text: $seniority)
                        .textFieldStyle(.roundedBorder)
                    TextField("Competencies (comma-separated)", text: $competencies)
                        .textFieldStyle(.roundedBorder)
                    TextField("Context for screener (optional)", text: $context, axis: .vertical)
                        .textFieldStyle(.roundedBorder).lineLimit(2...3)
                }
            } else {
                HStack(alignment: .top, spacing: 0) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Text(title.isEmpty ? "Untitled Role" : title)
                                .font(.title3.bold())
                            if !seniority.isEmpty {
                                Text(seniority)
                                    .font(.system(size: 11, weight: .semibold))
                                    .padding(.horizontal, 8).padding(.vertical, 3)
                                    .background(Color.secondary.opacity(0.1), in: Capsule())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if !competencyList.isEmpty {
                            TagsFlow(tags: competencyList)
                        }
                    }
                    Spacer(minLength: 12)
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("FORMAT")
                            .font(.system(size: 9, weight: .semibold))
                            .kerning(1.2)
                            .foregroundStyle(.tertiary)
                        Text("\(max(competencyList.count * 2, 2)) questions")
                            .font(.callout.bold())
                        Text("~\(max(competencyList.count * 5, 5)) min")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Button { withAnimation { editingRole = true } } label: {
                    Label("Edit role", systemImage: "pencil")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(NSColor.separatorColor), lineWidth: 0.5))
    }

    // MARK: - Action bar

    private var actionBar: some View {
        HStack(spacing: 10) {
            Button {
                let role = Role(title: title, seniority: seniority,
                                competencies: competencyList, context: context)
                Task { await vm.start(role: role, sessionID: vm.pendingSessionID) }
            } label: {
                HStack(spacing: 6) {
                    Text("Begin interview")
                    Image(systemName: "arrow.right")
                }
                .frame(minWidth: 140)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color(red: 0.30, green: 0.25, blue: 0.90))
            .disabled(!canBegin)

            Button { runEnvironmentCheck() } label: {
                Label("Re-run system check", systemImage: "gearshape")
            }
            .buttonStyle(.bordered)

            Spacer()

            Button { showHistory = true } label: {
                Label("History", systemImage: "clock")
                    .font(.caption).foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .sheet(isPresented: $showHistory) {
                HistoryView()
            }

            Button { showSettings = true } label: {
                Label(
                    settings.isCloudConfigured ? "Cloud AI" : "Works offline",
                    systemImage: settings.isCloudConfigured ? "cloud.fill" : "wifi.slash"
                )
                .font(.caption).foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .sheet(isPresented: $showSettings) {
                SettingsView().environmentObject(settings)
            }
        }
    }

    // MARK: - Right column

    private var rightColumn: some View {
        VStack(spacing: 14) {
            liveCameraCard
            VoiceEnrollmentCard(recorder: voiceRecorder)
            integrityMonitorCard
            debugLogCard
        }
    }

    private var debugLogCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { showDebugLog.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: showDebugLog ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                    Text("Vision debug log")
                        .font(.system(size: 11, weight: .medium))
                    Spacer()
                    if showDebugLog && proctor.isRunning {
                        HStack(spacing: 3) {
                            Circle().fill(.green).frame(width: 5, height: 5)
                            Text("LIVE").font(.system(size: 9, weight: .bold)).foregroundStyle(.green)
                        }
                    }
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14).padding(.vertical, 10)
            }
            .buttonStyle(.plain)

            if showDebugLog {
                Divider()
                ScrollView {
                    Text(proctor.debugLog)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.primary.opacity(0.85))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .textSelection(.enabled)
                }
                .frame(height: 150)
                .background(Color(NSColor.textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 0))
            }
        }
        .background(.background, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color(NSColor.separatorColor), lineWidth: 0.5))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private var liveCameraCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack(alignment: .topLeading) {
                Group {
                    if cameraStatus == .authorized && proctor.isRunning {
                        CameraPreviewView(session: proctor.session)
                    } else {
                        Rectangle()
                            .fill(Color.secondary.opacity(0.08))
                            .overlay {
                                VStack(spacing: 8) {
                                    Image(systemName: "camera.slash")
                                        .font(.title2).foregroundStyle(.tertiary)
                                    if cameraStatus != .authorized {
                                        Text("Camera permission required")
                                            .font(.caption).foregroundStyle(.tertiary)
                                    }
                                }
                            }
                    }
                }
                .aspectRatio(4/3, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(proctor.isFacePresent
                                ? Color.green.opacity(0.5)
                                : Color.secondary.opacity(0.1), lineWidth: 1.5)
                )

                // LIVE indicator
                HStack(spacing: 4) {
                    Circle().fill(.red).frame(width: 6, height: 6)
                    Text("LIVE").font(.system(size: 9, weight: .bold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(.black.opacity(0.55), in: Capsule())
                .padding(8)
            }

            // Face status row
            HStack(spacing: 8) {
                Image(systemName: "person.fill").font(.callout).foregroundStyle(.secondary)
                Text(faceStatusLabel).font(.callout)
                Spacer()
                Text(proctor.hasIdentityReference ? "Identity locked" : "Waiting…")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(proctor.hasIdentityReference ? .green : .secondary)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(
                        (proctor.hasIdentityReference ? Color.green : Color.secondary).opacity(0.12),
                        in: Capsule()
                    )
            }

            // Detection dot
            HStack(spacing: 5) {
                Circle()
                    .fill(proctor.hasIdentityReference ? Color.green : Color.orange)
                    .frame(width: 6, height: 6)
                Text(proctor.hasIdentityReference ? "Face detected · Identity locked"
                     : proctor.isFacePresent ? "Face detected · Locking identity…"
                     : proctor.isRunning ? "No face detected" : "Camera starting…")
                    .font(.caption).foregroundStyle(.secondary)
            }

            if let thumb = idPhotoThumbnail {
                Divider().padding(.vertical, 2)
                let matched = idMatchWarning == nil
                HStack(spacing: 8) {
                    Image(nsImage: thumb)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 32, height: 32)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                        .overlay(RoundedRectangle(cornerRadius: 5)
                            .stroke((matched ? Color.green : Color.orange).opacity(0.6), lineWidth: 1.5))
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 4) {
                            Image(systemName: matched ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(matched ? .green : .orange)
                            Text(matched ? "Photo matches live camera" : "Photo mismatch")
                                .font(.caption.bold())
                                .foregroundStyle(matched ? .green : .orange)
                        }
                        Text(idMatchWarning ?? (idPhotoName ?? ""))
                            .font(.caption2).foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer()
                    VStack(spacing: 4) {
                        Button("Change") { showIDPicker = true }
                            .buttonStyle(.plain).font(.caption2).foregroundStyle(.secondary)
                        if !matched {
                            Button("Remove") {
                                idPhotoName = nil; idPhotoThumbnail = nil
                                idMatchWarning = nil; idUploadFailed = false
                                proctor.clearIDReference()
                            }
                            .buttonStyle(.plain).font(.caption2).foregroundStyle(.red)
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(.background, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color(NSColor.separatorColor), lineWidth: 0.5))
    }

    private var faceStatusLabel: String {
        if !proctor.isRunning { return "Camera not started" }
        switch proctor.visiblePersonCount {
        case 0:  return "No face in frame"
        case 1:  return "It's you"
        default: return "\(proctor.visiblePersonCount) people visible"
        }
    }

    private var integrityMonitorCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Card header
            HStack(spacing: 10) {
                Image(systemName: "shield.fill")
                    .foregroundStyle(Color(red: 0.30, green: 0.25, blue: 0.90))
                    .font(.callout)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Integrity monitor").font(.callout.bold())
                    Text("ON-DEVICE · VISION + SPEECH")
                        .font(.system(size: 9, weight: .semibold))
                        .kerning(0.8)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                HStack(spacing: 4) {
                    Circle().fill(.green).frame(width: 6, height: 6)
                    Text("Active").font(.caption.bold())
                }
                .foregroundStyle(.green)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(.green.opacity(0.12), in: Capsule())
            }
            .padding(14)

            Divider()

            IntegrityStatusRow(
                icon: "person.fill", label: "Single face in frame",
                value: proctor.visiblePersonCount == 1 ? "Confirmed"
                     : proctor.visiblePersonCount == 0 ? "Waiting" : "Multiple",
                ok: proctor.visiblePersonCount == 1)
            IntegrityStatusRow(
                icon: "eye.fill", label: "Attention",
                value: !proctor.isRunning ? "Waiting"
                     : proctor.isGazeDeviated ? "Off screen" : "On screen",
                ok: proctor.isRunning && proctor.isFacePresent && !proctor.isGazeDeviated)

            Divider()

            PreflightWizardView(checks: preflightChecks)
                .padding(.bottom, 6)
        }
        .background(.background, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color(NSColor.separatorColor), lineWidth: 0.5))
    }

    private func runEnvironmentCheck() {
        preflightChecks = PreflightEvaluator.evaluateEnvironment()
    }
}

// MARK: - Transcription Test Sheet

struct TranscriptionTestSheet: View {
    @EnvironmentObject private var transcriber: MicrophoneTranscriber
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Test Transcription").font(.title2.bold())
                    Text(transcriber.selectedModel.displayName)
                        .font(.callout).foregroundStyle(.secondary)
                    Text(transcriber.selectedModel.tagline)
                        .font(.caption).foregroundStyle(.tertiary)
                }
                Spacer()
                Button("Close") {
                    stopIfRecording()
                    dismiss()
                }
                .keyboardShortcut(.escape)
            }

            Text("Speak naturally for 10–20 seconds using the kind of technical language you'd use in the interview. Verify the model handles your accent and vocabulary well.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            ScrollView {
                VStack {
                    if transcriber.transcript.isEmpty {
                        Text(transcriber.status == .recording
                             ? (transcriber.isBatchEngine ? "Listening — text will appear after you stop…" : "Listening…")
                             : "Tap Record and start speaking")
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 20)
                    } else {
                        Text(transcriber.transcript)
                            .font(.body)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                }
                .padding(12)
            }
            .frame(minHeight: 140)
            .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))

            if transcriber.isBatchEngine {
                Label("This model transcribes after you stop — live words don't stream.",
                      systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                Button {
                    Task { await transcriber.toggle() }
                } label: {
                    Label(
                        transcriber.status == .recording ? "Stop" : "Record",
                        systemImage: transcriber.status == .recording
                            ? "stop.circle.fill" : "mic.circle.fill"
                    )
                }
                .tint(transcriber.status == .recording ? .red : .accentColor)
                .buttonStyle(.borderedProminent)
                .disabled(transcriber.status == .preparing)

                if !transcriber.transcript.isEmpty {
                    Button("Clear") { transcriber.clearTranscript() }
                        .buttonStyle(.bordered)
                        .disabled(transcriber.status == .recording)
                }

                Spacer()

                Button("Use this model") {
                    stopIfRecording()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
            }
        }
        .padding(24)
        .frame(width: 520, height: 420)
        .onAppear { transcriber.clearTranscript() }
        .onDisappear {
            stopIfRecording()
            transcriber.clearTranscript()
        }
    }

    private func stopIfRecording() {
        if transcriber.status == .recording { transcriber.stop() }
    }
}

// MARK: - Interview

// MARK: - Interview (redesigned)

struct InterviewView: View {
    @EnvironmentObject private var vm: InterviewViewModel
    @EnvironmentObject private var transcriber: MicrophoneTranscriber
    @EnvironmentObject private var proctor: VisionProctor

    @State private var overlayOffset: CGSize = .zero
    @State private var dragBase:      CGSize = .zero
    @State private var elapsedSeconds: Int   = 0
    @State private var recordingClock: Timer?

    // MARK: Body

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            // Full-bleed gradient background (matches setup screen)
            LinearGradient(
                colors: [
                    Color(red: 0.40, green: 0.49, blue: 0.93),
                    Color(red: 0.60, green: 0.34, blue: 0.80),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            // Main white card
            mainCard.padding(20)

            // Floating camera card (draggable)
            if proctor.isRunning {
                cameraCard
                    .offset(overlayOffset)
                    .gesture(
                        DragGesture()
                            .onChanged { v in
                                overlayOffset = CGSize(
                                    width:  dragBase.width  + v.translation.width,
                                    height: dragBase.height + v.translation.height)
                            }
                            .onEnded { _ in dragBase = overlayOffset }
                    )
                    .onHover { h in if h { NSCursor.openHand.push() } else { NSCursor.pop() } }
                    .padding(24)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: transcriber.status) { _, status in
            // While the candidate is dictating, their own voice is expected —
            // suspend the background-audio coaching check for that span.
            vm.integrity.audioAnomalyMonitor.isCandidateSpeechExpected = (status == .recording)
            if status == .recording {
                elapsedSeconds = 0
                recordingClock = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
                    MainActor.assumeIsolated { elapsedSeconds += 1 }
                }
            } else {
                recordingClock?.invalidate()
                recordingClock = nil
            }
        }
        .alert(
            transcriber.issue?.title ?? "",
            isPresented: Binding(
                get: { transcriber.issue != nil },
                set: { if !$0 { transcriber.clearIssue() } }
            ),
            presenting: transcriber.issue
        ) { issue in
            alertActions(for: issue)
        } message: { issue in
            Text(issue.message)
        }
    }

    // MARK: Main card

    private var mainCard: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().opacity(0.08)

            if let question = vm.currentQuestion {
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 24) {
                        metaRow(for: question)
                        questionBlock(for: question)
                        answerCard
                    }
                    .padding(28)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                Divider().opacity(0.08)
                actionBar
            } else if vm.isAwaitingEngine {
                WaitingView(message: "Preparing your questions…")
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 18)
                .fill(.white.opacity(0.97))
                .shadow(color: .black.opacity(0.14), radius: 28, y: 8)
        )
    }

    // MARK: Header bar

    private var headerBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.shield.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color(red: 0.40, green: 0.49, blue: 0.93))
            Text("Crew Up")
                .font(.system(size: 14, weight: .semibold))
            Text("·")
                .foregroundStyle(.tertiary)
            Text("Interview")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)

            Spacer()

            // AI source (small, unobtrusive)
            if vm.usesCloudAI {
                HStack(spacing: 4) {
                    Image(systemName: "cloud.fill").font(.system(size: 10))
                    Text("AI: Claude").font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(Color(red: 0.40, green: 0.49, blue: 0.93))
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Color(red: 0.40, green: 0.49, blue: 0.93).opacity(0.1), in: Capsule())
            }

            // Monitored badge
            HStack(spacing: 5) {
                Circle().fill(.green).frame(width: 7, height: 7)
                Image(systemName: "eye.fill").font(.system(size: 10))
                Text("Monitored").font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(.green)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(.green.opacity(0.1), in: Capsule())

            // In-app exit — the OS window controls are hidden under lockdown, so
            // this is the candidate's only way out of the interview.
            Button {
                transcriber.stop()
                Task { await vm.finish() }
            } label: {
                Text("End interview")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .overlay(Capsule().stroke(Color.secondary.opacity(0.3)))
            }
            .buttonStyle(.plain)
            .disabled(vm.isAwaitingEngine)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
    }

    // MARK: Meta row

    private func metaRow(for question: Question) -> some View {
        HStack {
            // Competency pill + question counter
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 11, weight: .semibold))
                    Text(question.competency ?? "General")
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(Color(red: 0.36, green: 0.40, blue: 0.86))
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 9)
                        .fill(Color(red: 0.91, green: 0.91, blue: 0.98))
                )

                HStack(spacing: 4) {
                    Text("Q\(vm.exchanges.count + 1)")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                    if let total = vm.role?.competencies.count, total > 0 {
                        Text("/ \(total)")
                            .font(.system(size: 13))
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            Spacer()

            // Integrity pill
            let score  = vm.integrityScore
            let iColor: Color = score >= 0.8 ? .green : score >= 0.5 ? .orange : .red
            let iLabel = score >= 0.8 ? "Integrity clean"
                       : score >= 0.5 ? "Some findings"
                       : "Integrity risk"
            HStack(spacing: 5) {
                Circle().fill(iColor).frame(width: 7, height: 7)
                Text(iLabel).font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(iColor)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(iColor.opacity(0.1), in: Capsule())
        }
    }

    // MARK: Question block

    private func questionBlock(for question: Question) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(question.text)
                .font(.system(size: 27, weight: .bold))
                .foregroundStyle(Color(white: 0.08))
                .fixedSize(horizontal: false, vertical: true)
                .lineSpacing(4)

            if question.kind == .followUp {
                HStack(spacing: 5) {
                    Image(systemName: "sparkles").font(.system(size: 11))
                    Text("Adaptive follow-up · Grounded in your last answer")
                        .font(.system(size: 12)).italic()
                }
                .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Answer card

    private var answerCard: some View {
        VStack(spacing: 0) {
            // Card header
            HStack(spacing: 8) {
                Text("Your answer")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color(white: 0.15))

                if transcriber.status == .recording {
                    HStack(spacing: 4) {
                        Circle().fill(.red).frame(width: 7, height: 7)
                        Text("Recording").font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(.red)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(.red.opacity(0.1), in: Capsule())

                    HStack(spacing: 4) {
                        Image(systemName: "mic").font(.system(size: 11))
                        Text("Listening").font(.system(size: 12))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(.secondary.opacity(0.1), in: Capsule())
                } else if transcriber.status == .preparing {
                    Text("Preparing…")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }

                Spacer()

                if transcriber.status == .recording {
                    Text(String(format: "%02d:%02d", elapsedSeconds / 60, elapsedSeconds % 60))
                        .font(.system(size: 13, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)

            Divider()

            // Text area
            ZStack(alignment: .topLeading) {
                TextEditor(text: $vm.draftAnswer)
                    .font(.system(size: 15))
                    .scrollContentBackground(.hidden)
                    .background(.clear)
                    .frame(minHeight: 160, maxHeight: 260)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .onChange(of: transcriber.transcript) { _, v in
                        if !v.isEmpty { vm.draftAnswer = v }
                    }

                if vm.draftAnswer.isEmpty {
                    Text(transcriber.status == .recording
                         ? "Your answer will appear here as you speak…"
                         : "Start recording or type your answer here…")
                        .font(.system(size: 15))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 17).padding(.vertical, 16)
                        .allowsHitTesting(false)
                }
            }

            Divider()

            // Card footer: waveform + label
            HStack {
                WaveformView(isActive: transcriber.status == .recording)
                    .frame(width: 180, height: 32)
                Spacer()
                Text("TRANSCRIBED ON-DEVICE")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .kerning(0.8)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
        }
        .background(.white, in: RoundedRectangle(cornerRadius: 14))
        .shadow(color: .black.opacity(0.06), radius: 16, y: 4)
    }

    // MARK: Action bar

    private var actionBar: some View {
        HStack(spacing: 16) {
            // Record/stop button + status text
            HStack(spacing: 12) {
                Button {
                    Task { await transcriber.toggle() }
                } label: {
                    ZStack {
                        Circle()
                            .fill(transcriber.status == .recording
                                  ? Color.red
                                  : Color(red: 0.36, green: 0.40, blue: 0.86))
                            .frame(width: 44, height: 44)
                        Image(systemName: transcriber.status == .recording ? "stop.fill" : "mic.fill")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(.white)
                    }
                }
                .buttonStyle(.plain)
                .disabled(transcriber.status == .preparing)

                VStack(alignment: .leading, spacing: 2) {
                    Text(transcriber.status == .recording ? "Recording your answer"
                       : transcriber.status == .preparing ? "Preparing…"
                       : "Ready to record")
                        .font(.system(size: 13, weight: .semibold))
                    Text(transcriber.status == .recording
                         ? "Tap stop when you're done, then submit"
                         : "Tap the mic to start")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            // Re-record (clear + stop)
            Button {
                vm.draftAnswer = ""
                transcriber.stop()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "mic")
                    Text("Re-record")
                }
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)

            // Submit
            Button {
                transcriber.stop()
                Task { await vm.submitAnswer() }
            } label: {
                HStack(spacing: 6) {
                    Text("Submit answer")
                    Image(systemName: "arrow.right")
                }
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 22).padding(.vertical, 11)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color(red: 0.36, green: 0.40, blue: 0.86))
                )
            }
            .buttonStyle(.plain)
            .disabled(vm.draftAnswer.trimmingCharacters(in: .whitespaces).isEmpty
                      || vm.isAwaitingEngine)
        }
        .padding(.horizontal, 22).padding(.vertical, 16)
    }

    // MARK: Camera card

    private var cameraCard: some View {
        VStack(spacing: 6) {
            ZStack {
                CameraPreviewView(session: proctor.session)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                RoundedRectangle(cornerRadius: 10)
                    .stroke(cameraRingColor, lineWidth: 2)
            }
            .frame(width: 120, height: 90)
            .shadow(color: .black.opacity(0.2), radius: 10, y: 4)

            HStack(spacing: 4) {
                Circle().fill(cameraRingColor).frame(width: 6, height: 6)
                Text("You")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white)
            }
        }
    }

    private var cameraRingColor: Color {
        if !proctor.isFacePresent    { return .red    }
        if proctor.visiblePersonCount > 1
        || proctor.isGazeDeviated   { return .orange  }
        return .green
    }

    // MARK: Alert actions

    @ViewBuilder
    private func alertActions(for issue: TranscriptionIssue) -> some View {
        switch issue {
        case .permissionDenied:
            Button("Open Privacy Settings") {
                if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                    NSWorkspace.shared.open(u)
                }
            }
            Button("Cancel", role: .cancel) { transcriber.clearIssue() }
        case .modelUnavailable, .failed:
            Button("OK", role: .cancel) { transcriber.clearIssue() }
        }
    }
}

// MARK: - Report

struct ReportView: View {
    @EnvironmentObject private var vm: InterviewViewModel
    var body: some View {
        VStack(spacing: 0) {
            if let report = vm.report {
                ReportDetailView(report: report)
            } else {
                Text("No report available.")
            }
            Divider()
            HStack {
                Spacer()
                Button("Done") { vm.restart() }
                    .buttonStyle(.bordered)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
        }
    }
}

/// Standalone report renderer. Accepts a ScreeningReport directly so it can be
/// used both in the post-interview flow (via ReportView) and in HistoryView
/// without requiring the InterviewViewModel to be in scope.
struct ReportDetailView: View {
    let report: ScreeningReport
    @State private var exportError: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Screening report").font(.largeTitle.bold())
                    Spacer()
                    Button {
                        exportReport(report)
                    } label: {
                        Label("Export JSON", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.bordered)
                }

                HStack(spacing: 24) {
                    Metric(label: "Knowledge", value: report.knowledgeScore)
                    Metric(label: "Integrity", value: report.integrityScore)
                    RecommendationBadge(recommendation: report.recommendation)
                }
                Text(report.summary).font(.body)

                if !report.integrityFindings.isEmpty {
                    Text("Integrity findings").font(.headline)
                    ForEach(report.integrityFindings) { f in
                        Label("\(f.severity.rawValue.capitalized): \(f.detail)",
                              systemImage: "exclamationmark.shield")
                            .font(.callout)
                    }
                }

                Text("Transcript").font(.headline)
                ForEach(report.exchanges) { ex in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(ex.question.text).font(.callout.bold())
                        Text(ex.answer?.transcript ?? "(no answer)")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }

                if let err = exportError {
                    Text("Export failed: \(err)").font(.caption).foregroundStyle(.red)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func exportReport(_ report: ScreeningReport) {
        let signed: ReportSigner.SignedExport
        do {
            signed = try ReportSigner.sign(report)
        } catch {
            exportError = "Signing failed: \(error.localizedDescription)"
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting    = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(signed) else {
            exportError = "Failed to encode report."
            return
        }
        let slug  = report.role.title.lowercased().replacingOccurrences(of: " ", with: "-")
        let panel = NSSavePanel()
        panel.allowedContentTypes  = [.json]
        panel.nameFieldStringValue = "screening-report-\(slug).json"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try data.write(to: url, options: .atomic)
            } catch {
                exportError = error.localizedDescription
            }
        }
    }
}

// MARK: - History

struct HistoryView: View {
    @State private var reports: [ScreeningReport] = []
    @State private var selected: ScreeningReport?

    // Import & verify state
    @State private var showImport      = false
    @State private var importedExport: ReportSigner.SignedExport?
    @State private var importIsValid   = false
    @State private var showImportResult = false
    @State private var importError: String?

    var body: some View {
        NavigationStack {
            Group {
                if reports.isEmpty {
                    ContentUnavailableView(
                        "No past sessions",
                        systemImage: "clock",
                        description: Text("Completed interviews appear here. Use Import & Verify to check a report you received.")
                    )
                } else {
                    List {
                        ForEach(reports) { report in
                            Button { selected = report } label: {
                                HistoryRow(report: report)
                            }
                            .buttonStyle(.plain)
                        }
                        .onDelete { indices in
                            for i in indices {
                                try? ReportStore.shared.delete(reports[i])
                            }
                            reports.remove(atOffsets: indices)
                        }
                    }
                }
            }
            .navigationTitle("Past sessions")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { showImport = true } label: {
                        Label("Import & Verify", systemImage: "checkmark.seal")
                    }
                }
            }
        }
        .sheet(item: $selected) { report in
            ReportDetailView(report: report)
                .padding(24)
                .frame(minWidth: 540, minHeight: 440)
        }
        .sheet(isPresented: $showImportResult) {
            if let export = importedExport {
                VerifiedReportView(export: export, isValid: importIsValid)
                    .frame(minWidth: 560, minHeight: 480)
            } else if let err = importError {
                VStack(spacing: 12) {
                    Image(systemName: "xmark.circle.fill").font(.largeTitle).foregroundStyle(.red)
                    Text("Could not read report").font(.headline)
                    Text(err).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .padding(32)
                .frame(minWidth: 340)
            }
        }
        .fileImporter(isPresented: $showImport, allowedContentTypes: [.json]) { result in
            guard case .success(let url) = result else { return }
            guard url.startAccessingSecurityScopedResource() else {
                importError = "Permission denied reading file."
                importedExport = nil
                showImportResult = true
                return
            }
            defer { url.stopAccessingSecurityScopedResource() }

            guard let data = try? Data(contentsOf: url) else {
                importError = "Could not read the file."
                importedExport = nil
                showImportResult = true
                return
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            guard let export = try? decoder.decode(ReportSigner.SignedExport.self, from: data) else {
                importError = "File is not a valid CrewUp signed report. Make sure you're opening a report exported from CrewUp."
                importedExport = nil
                showImportResult = true
                return
            }
            importedExport  = export
            importIsValid   = (try? ReportSigner.verify(export)) ?? false
            importError     = nil
            showImportResult = true
        }
        .onAppear { reports = ReportStore.shared.loadAll() }
        .frame(minWidth: 480, minHeight: 320)
    }
}

// MARK: - Landing

struct LandingView: View {
    @EnvironmentObject private var vm: InterviewViewModel
    @State private var useCode     = true
    @State private var code        = ""
    @State private var decoded: SessionToken?
    @State private var decodeError: String?

    private var canContinue: Bool {
        useCode ? decoded != nil : true
    }

    private var borderColor: Color {
        if decodeError != nil { return .red }
        if decoded     != nil { return .green }
        return Color.secondary.opacity(0.3)
    }

    var body: some View {
        VStack(spacing: 32) {
            Spacer()

            // Identity
            VStack(spacing: 6) {
                Text("CrewUp")
                    .font(.system(size: 40, weight: .bold, design: .rounded))
                Text("Verified skill interviews")
                    .font(.title3).foregroundStyle(.secondary)
            }

            // Mode toggle
            Picker("", selection: $useCode) {
                Text("Session Code").tag(true)
                Text("No Code").tag(false)
            }
            .pickerStyle(.segmented)
            .frame(width: 280)
            .onChange(of: useCode) { _, _ in
                decoded = nil; decodeError = nil
            }

            // Code entry — shown only in "Session Code" mode
            if useCode {
                VStack(alignment: .leading, spacing: 10) {
                    TextEditor(text: $code)
                        .font(.system(.caption, design: .monospaced))
                        .frame(width: 420, height: 88)
                        .scrollDisabled(true)
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(borderColor))
                        .onChange(of: code) { _, new in validate(new) }

                    Group {
                        if let token = decoded {
                            Label("\(token.role.title) · \(token.role.seniority)",
                                  systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        } else if let err = decodeError {
                            Text(err).foregroundStyle(.red)
                        } else {
                            Text("Paste the session code from your interviewer.")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.callout)
                    .frame(height: 20)
                }
                .transition(.opacity)
            }

            // Continue
            Button {
                if useCode, let token = decoded {
                    vm.prepareSession(role: token.role, sessionID: token.sessionID, reportEndpoint: token.reportEndpoint)
                } else {
                    vm.skipToSetup()
                }
            } label: {
                Text("Continue")
                    .frame(width: 200)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color(red: 0.30, green: 0.25, blue: 0.90))
            .controlSize(.large)
            .disabled(!canContinue)

            Spacer()
        }
        .animation(.easeInOut(duration: 0.2), value: useCode)
        .frame(minWidth: 540, minHeight: 400)
    }

    private func validate(_ input: String) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { decoded = nil; decodeError = nil; return }
        do {
            decoded     = try SessionToken.decode(trimmed)
            decodeError = nil
        } catch {
            decoded     = nil
            decodeError = error.localizedDescription
        }
    }
}

// MARK: - Verified report

struct VerifiedReportView: View {
    let export: ReportSigner.SignedExport
    let isValid: Bool

    private var fingerprint: String { String(export.publicKey.prefix(12)) + "…" }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // Verification banner
                HStack(spacing: 12) {
                    Image(systemName: isValid ? "checkmark.seal.fill" : "xmark.seal.fill")
                        .font(.title2)
                        .foregroundStyle(isValid ? .green : .red)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(isValid
                             ? "Signature valid — report unmodified"
                             : "Signature INVALID — report may have been tampered with")
                            .font(.headline)
                            .foregroundStyle(isValid ? .green : .red)
                        HStack(spacing: 6) {
                            Text("Signed \(export.signedAt.formatted(date: .abbreviated, time: .shortened))")
                            Text("·")
                            Text("Key: \(fingerprint)")
                            if let sid = export.report.sessionID {
                                Text("·")
                                Text("Session: \(sid.uuidString.prefix(8).uppercased())")
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding()
                .background(
                    (isValid ? Color.green : Color.red).opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 10)
                )

                Divider()

                ReportDetailView(report: export.report)
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct HistoryRow: View {
    let report: ScreeningReport
    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(report.role.title).font(.headline)
                Text(report.role.seniority).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 3) {
                RecommendationBadge(recommendation: report.recommendation)
                Text(report.createdAt, style: .date)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Shared components

struct IntegrityBadge: View {
    let score: Double
    let findings: [IntegrityFinding]
    private var color: Color {
        score >= 0.8 ? .green : score >= 0.5 ? .orange : .red
    }
    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(color).frame(width: 10, height: 10)
            Text("Integrity \(Int(score * 100))%").font(.caption.bold())
            if !findings.isEmpty {
                Text("· \(findings.count) finding\(findings.count == 1 ? "" : "s")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(8)
        .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct AISourceBadge: View {
    let usesCloud: Bool
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: usesCloud ? "cloud.fill" : "wifi.slash")
            Text(usesCloud ? "AI: Claude (cloud)" : "AI: offline fallback")
        }
        .font(.caption.bold())
        .padding(8)
        .background((usesCloud ? Color.blue : Color.orange).opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 8))
        .foregroundStyle(usesCloud ? .blue : .orange)
    }
}

struct SettingsView: View {
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Anthropic API Key").font(.title2.bold())
            Text("Powers adaptive questions, live follow-ups, and answer scoring (claude-sonnet-4-6). Stored locally on this Mac.")
                .font(.caption).foregroundStyle(.secondary)
            SecureField("sk-ant-…", text: $settings.apiKey).textFieldStyle(.roundedBorder)
            HStack(spacing: 6) {
                Image(systemName: settings.isCloudConfigured ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(settings.isCloudConfigured ? .green : .orange)
                Text(settings.isCloudConfigured ? "Cloud AI enabled" : "No key — offline fallback questions")
                    .font(.caption)
            }
            HStack { Spacer(); Button("Done") { dismiss() }.buttonStyle(.borderedProminent) }
        }
        .padding(24).frame(width: 460)
    }
}

struct Metric: View {
    let label: String; let value: Double
    var body: some View {
        VStack(alignment: .leading) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text("\(Int(value * 100))%").font(.title2.bold())
        }
    }
}

struct RecommendationBadge: View {
    let recommendation: ScreeningReport.Recommendation
    private var color: Color {
        switch recommendation {
        case .advance: .green; case .review: .orange; case .reject: .red
        }
    }
    var body: some View {
        VStack(alignment: .leading) {
            Text("Decision").font(.caption).foregroundStyle(.secondary)
            Text(recommendation.rawValue.capitalized).font(.title2.bold()).foregroundStyle(color)
        }
    }
}

struct WaitingView: View {
    let message: String
    var body: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text(message).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct SignalPill: View {
    let icon: String
    let label: String
    let color: Color
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: icon).font(.system(size: 9))
            Text(label).font(.system(size: 9, weight: .medium))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background(color.opacity(0.15), in: Capsule())
    }
}

// MARK: - Waveform

struct WaveformView: View {
    let isActive: Bool
    private let barCount = 28

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.12, paused: !isActive)) { timeline in
            let t = isActive ? timeline.date.timeIntervalSinceReferenceDate : 0
            HStack(alignment: .center, spacing: 2.5) {
                ForEach(0..<barCount, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color(red: 0.36, green: 0.55, blue: 0.94))
                        .frame(width: 3, height: barHeight(t: t, index: i))
                }
            }
        }
    }

    private func barHeight(t: Double, index: Int) -> CGFloat {
        guard isActive else { return 3 }
        let f = Double(index)
        let w1 = sin(t * 5.5 + f * 0.65) * 7
        let w2 = sin(t * 9.0 + f * 1.20) * 4
        let w3 = sin(t * 3.0 + f * 0.30) * 4
        return max(3, min(26, CGFloat(12 + w1 + w2 + w3)))
    }
}

// MARK: - Camera preview

struct CameraPreviewView: NSViewRepresentable {
    let session: AVCaptureSession

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        view.layer = preview
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

private struct IntegrityObserver: ViewModifier {
    @ObservedObject var integrity: IntegrityMonitor
    func body(content: Content) -> some View { content }
}

extension View {
    func observeIntegrity(_ integrity: IntegrityMonitor) -> some View {
        modifier(IntegrityObserver(integrity: integrity))
    }
}

// MARK: - Setup check row

struct SetupCheckRow: View {
    enum Status {
        case ok(String)
        case warn(String)
        case needsPermission(String)
        case progress(Double)
        case spinning
    }

    let icon: String
    let title: String
    let subtitle: String
    let status: Status
    var secondaryLabel: String? = nil
    var onAction: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(width: 32, height: 32)
                .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 7))

            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout.bold())
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }

            Spacer()

            if let label = secondaryLabel {
                Button(label) { onAction?() }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 6)
            }

            statusBadge
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch status {
        case .ok(let label):
            HStack(spacing: 4) {
                Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                Text(label).font(.caption.bold())
            }
            .foregroundStyle(.green)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(.green.opacity(0.12), in: Capsule())

        case .warn(let label):
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark").font(.system(size: 10, weight: .bold))
                Text(label).font(.caption.bold())
            }
            .foregroundStyle(.orange)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(.orange.opacity(0.12), in: Capsule())

        case .needsPermission(let label):
            Button(label) { onAction?() }
                .buttonStyle(.bordered).controlSize(.small).tint(.blue)

        case .progress(let p):
            HStack(spacing: 8) {
                ProgressView(value: p).frame(width: 56)
                Text("\(Int(p * 100))%").font(.caption).foregroundStyle(.secondary)
            }

        case .spinning:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Loading…").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Integrity status row (setup screen right panel)

struct IntegrityStatusRow: View {
    let icon: String
    let label: String
    let value: String
    let ok: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 12))
                .foregroundStyle(ok ? .green : .orange)
                .frame(width: 22)
            Text(label).font(.callout)
            Spacer()
            HStack(spacing: 4) {
                Text(value)
                    .font(.caption)
                    .foregroundStyle(ok ? Color.secondary : Color.orange)
                if ok {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.green)
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
    }
}

// MARK: - Wrapping tag layout

struct TagsFlow: View {
    let tags: [String]

    var body: some View {
        FlowLayout(spacing: 6) {
            ForEach(tags, id: \.self) { tag in
                Text(tag)
                    .font(.caption)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? .infinity
        var y: CGFloat = 0; var rowH: CGFloat = 0; var x: CGFloat = 0
        for sv in subviews {
            let sz = sv.sizeThatFits(.unspecified)
            if x + sz.width > maxW, x > 0 { y += rowH + spacing; x = 0; rowH = 0 }
            x += sz.width + spacing; rowH = max(rowH, sz.height)
        }
        return CGSize(width: maxW, height: y + rowH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX; var y = bounds.minY; var rowH: CGFloat = 0
        for sv in subviews {
            let sz = sv.sizeThatFits(.unspecified)
            if x + sz.width > bounds.maxX, x > bounds.minX {
                y += rowH + spacing; x = bounds.minX; rowH = 0
            }
            sv.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(sz))
            x += sz.width + spacing; rowH = max(rowH, sz.height)
        }
    }
}
