import SwiftUI
import CrewUpCore

/// Setup-screen card for enrolling the candidate's voice baseline — the audio
/// analogue of the camera identity lock. Best-effort: skipping it just means
/// `AudioAnomalyMonitor`'s voice-mismatch check never runs during the
/// interview, so nothing here blocks "Begin interview".
struct VoiceEnrollmentCard: View {
    @ObservedObject var recorder: VoiceEnrollmentRecorder

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "waveform")
                    .foregroundStyle(Color(red: 0.30, green: 0.25, blue: 0.90))
                Text("Voice sample").font(.callout.bold())
                Spacer()
                statusBadge
            }

            Text("Read a sentence aloud so we can confirm it's your voice answering, not someone else's.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                recorder.start()
            } label: {
                Text(buttonTitle)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(recorder.isRecording)
        }
        .padding(14)
        .background(.background, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color(NSColor.separatorColor), lineWidth: 0.5))
    }

    private var buttonTitle: String {
        switch recorder.state {
        case .idle:                          return "Record voice sample"
        case .recording(let remaining):      return "Recording… \(Int(remaining.rounded(.up)))s"
        case .enrolled:                      return "Re-record"
        case .failed:                        return "Try again"
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch recorder.state {
        case .idle:
            Text("Not enrolled").font(.caption).foregroundStyle(.secondary)
        case .recording:
            HStack(spacing: 4) {
                Circle().fill(.orange).frame(width: 6, height: 6)
                Text("Recording").font(.caption.bold())
            }
            .foregroundStyle(.orange)
        case .enrolled:
            HStack(spacing: 4) {
                Image(systemName: "checkmark").font(.system(size: 9, weight: .bold))
                Text("Enrolled").font(.caption.bold())
            }
            .foregroundStyle(.green)
        case .failed(let reason):
            Text(reason).font(.caption).foregroundStyle(.red)
        }
    }
}
