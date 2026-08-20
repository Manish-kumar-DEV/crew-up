import AVFoundation
import Combine

/// Captures a short (3 s) voice sample during setup and enrolls it as the
/// candidate's baseline in `SpeakerEmbedder`, so `AudioAnomalyMonitor` can
/// later flag a sustained voice mismatch during the interview.
///
/// Deliberately a standalone `AVAudioEngine` rather than reusing
/// `AudioAnomalyMonitor`'s: enrollment happens once during setup, before the
/// interview's monitor is started, and the two must never fight over the
/// input node's tap slot.
///
/// Enrollment is best-effort, matching `FaceEmbedder`'s degradation pattern —
/// if the model isn't bundled or the mic isn't authorized, `AudioAnomalyMonitor`
/// simply never runs the voice-identity check (gated on `isEnrolled`); nothing
/// blocks "Begin interview" on this.
@MainActor
public final class VoiceEnrollmentRecorder: ObservableObject {
    public enum State: Equatable {
        case idle
        case recording(secondsRemaining: Double)
        case enrolled
        case failed(String)
    }

    @Published public private(set) var state: State = .idle

    private let engine = AVAudioEngine()
    private var samples: [Float] = []
    private var displayTimer: Timer?
    private var startedAt: Date?

    public nonisolated init() {}

    public var isRecording: Bool {
        if case .recording = state { return true }
        return false
    }

    /// Starts a 3 s capture. No-op if already recording, the model isn't
    /// loaded, or the mic isn't authorized.
    public func start() {
        guard !isRecording else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            state = .failed("Microphone not authorized")
            return
        }
        guard SpeakerEmbedder.shared.isAvailable else {
            state = .failed("Voice model unavailable")
            return
        }

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            state = .failed("Microphone unavailable")
            return
        }
        let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: SpeakerEmbedder.sampleRate,
            channels: 1,
            interleaved: false
        )
        guard let target = targetFormat, let converter = AVAudioConverter(from: format, to: target) else {
            state = .failed("Could not set up audio conversion")
            return
        }

        samples = []
        startedAt = Date()
        state = .recording(secondsRemaining: 3.0)

        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            guard let chunk = AudioResampling.resampleMono(buffer, converter: converter, targetFormat: target)
            else { return }
            Task { @MainActor [weak self] in self?.append(chunk) }
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            state = .failed("Could not start the microphone")
            return
        }

        displayTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tick() }
        }
    }

    /// Stops an in-progress capture and returns to `.idle` without enrolling.
    public func cancel() {
        guard isRecording else { return }
        stopCapture()
        state = .idle
    }

    private func tick() {
        guard let startedAt, isRecording else { return }
        let remaining = max(0, 3.0 - Date().timeIntervalSince(startedAt))
        state = .recording(secondsRemaining: remaining)
    }

    private func append(_ chunk: [Float]) {
        guard isRecording else { return }
        samples.append(contentsOf: chunk)
        guard samples.count >= SpeakerEmbedder.windowSamples else { return }

        let window = Array(samples.prefix(SpeakerEmbedder.windowSamples))
        stopCapture()
        // CoreML inference off the main actor, same discipline as
        // AudioAnomalyMonitor's runtime comparison.
        Task.detached { [weak self] in
            let ok = SpeakerEmbedder.shared.enroll(waveform: window)
            guard let self else { return }
            await MainActor.run { self.state = ok ? .enrolled : .failed("Enrollment failed") }
        }
    }

    private func stopCapture() {
        displayTimer?.invalidate()
        displayTimer = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }
}
