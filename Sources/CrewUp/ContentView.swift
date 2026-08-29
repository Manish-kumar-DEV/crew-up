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

