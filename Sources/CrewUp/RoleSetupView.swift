import SwiftUI
import AppKit
import CrewUpCore
import AVFoundation
import UniformTypeIdentifiers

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
    @State private var showEnvironmentDetail = false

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
        ScrollView {
            HStack(alignment: .top, spacing: 24) {
                leftColumn.frame(maxWidth: 640, alignment: .leading)
                rightColumn.frame(minWidth: 260, maxWidth: 340)
            }
            .frame(maxWidth: .infinity, alignment: .center)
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

            // Collapsed by default — this duplicates, in more granular form, the
            // "Secure environment" summary row already shown in the readiness
            // checklist. Mirrors debugLogCard's disclosure pattern below so the
            // detail is a tap away without permanently consuming vertical space.
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { showEnvironmentDetail.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: showEnvironmentDetail ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                    Text("Environment detail")
                        .font(.system(size: 11, weight: .medium))
                    Spacer()
                    environmentSummaryBadge
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14).padding(.vertical, 10)
            }
            .buttonStyle(.plain)

            if showEnvironmentDetail {
                Divider()
                PreflightWizardView(checks: preflightChecks)
                    .padding(.bottom, 6)
            }
        }
        .background(.background, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color(NSColor.separatorColor), lineWidth: 0.5))
    }

    private var environmentSummaryCounts: (blocked: Int, warn: Int) {
        let blocked = preflightChecks.filter { $0.status == .blocked }.count
        let warn = preflightChecks.filter { $0.status == .warn }.count
        return (blocked, warn)
    }

    @ViewBuilder
    private var environmentSummaryBadge: some View {
        let counts = environmentSummaryCounts
        if counts.blocked > 0 {
            Text("\(counts.blocked) must resolve")
                .font(.caption2.bold()).foregroundStyle(.red)
        } else if counts.warn > 0 {
            Text("\(counts.warn) fix recommended")
                .font(.caption2.bold()).foregroundStyle(.orange)
        } else {
            Text("All clear")
                .font(.caption2.bold()).foregroundStyle(.green)
        }
    }

    private func runEnvironmentCheck() {
        preflightChecks = PreflightEvaluator.evaluateEnvironment(serverBlocklist: vm.serverBlocklist)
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
