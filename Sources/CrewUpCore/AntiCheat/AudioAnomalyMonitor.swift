import AVFoundation

/// Monitors microphone input for sustained voice-level audio while the candidate
/// is *not* dictating an answer — the signature of coaching via speaker or a
/// second voice in the room.
///
/// An RMS level alone cannot distinguish the candidate's voice from a coach's,
/// so two attribution signals are layered on top:
///
///   • `isCandidateSpeechExpected` — the UI sets it true while the answer
///     recorder is running; background-audio judgment is suspended for that
///     span. Outside it the candidate should be silent, which lets the
///     threshold sit down in the coaching band instead of above it.
///   • `mouthActivityProvider` — VisionProctor's lip tracking. Voice while the
///     mouth is verifiably still fires the stronger `.secondVoice` finding
///     (even mid-dictation), and voice while the mouth is moving is treated as
///     the candidate's own and never flagged as background coaching.
///
/// Uses a dedicated AVAudioEngine — separate from the transcription engine — so the
/// two can run simultaneously. On macOS, CoreAudio HAL multiplexes input to multiple
/// readers, so there is no hardware conflict.
///
/// Residual false-positive risk: a candidate thinking aloud between answers.
/// Severity stays .medium so reviewers can contextualise against the replay.
///
/// A third, independent signal layers on top of both: **voice-identity
/// verification** against the baseline `SpeakerEmbedder` enrolled during
/// setup. Unlike `.secondVoice` (which needs a still mouth to attribute audio
/// to "not the candidate"), this compares the voice itself — it still works
/// when VisionProctor loses face tracking, and it catches a stand-in whose
/// mouth moves normally. It accumulates resampled 16 kHz mono audio into a
/// ring buffer whenever the instantaneous level is voice-like (the same
/// `rmsThreshold` gate as background-audio detection, so silence between
/// words doesn't count against the 3 s window), and every full window is
/// compared to the enrolled baseline off the main actor — CoreML inference
/// has no place blocking SwiftUI's main thread.
@MainActor
public final class AudioAnomalyMonitor {
    public var onFinding: ((IntegrityFinding) -> Void)?

    /// True while the candidate is actively dictating an answer (the UI toggles
    /// this from the transcriber's recording state). While true, audio is
    /// expected and no findings fire.
    public var isCandidateSpeechExpected: Bool = false {
        didSet {
            if isCandidateSpeechExpected { exceededSince = nil }
            silentMouthVoiceSince = nil
        }
    }

    /// Whether the candidate's mouth is currently moving, per VisionProctor's
    /// lip tracking (wired up by IntegrityMonitor). Returns nil when unknown —
    /// no stable single face on camera. This is what turns raw mic level into
    /// an attributable signal: voice + still mouth = someone else is speaking.
    public var mouthActivityProvider: (@MainActor () -> Bool?)?

    private let engine = AVAudioEngine()
    private var running = false

    // Sustained-level state (main actor only)
    private var exceededSince: Date?
    private var lastFiredAt: Date?
    private var episodeCount = 0

    // Second-voice state (voice while the mouth is verifiably still)
    private var silentMouthVoiceSince: Date?
    private var secondVoiceLastFiredAt: Date?
    private var secondVoiceEpisode = 0
    /// Shorter sustain than the background check: the mouth signal already
    /// rules out the candidate, so 3 s of overlapping voice is enough.
    private let secondVoiceSustainSeconds: TimeInterval = 3.0

    // Voice-identity state: ring buffer of voiced 16 kHz mono samples, and the
    // consecutive-low-similarity streak that gates a finding.
    private var voiceRing: [Float] = []
    private var voiceMismatchStreak = 0
    private var voiceMismatchLastFiredAt: Date?
    private var voiceMismatchEpisode = 0
    /// Two consecutive mismatched windows (~6 s of voiced audio) before firing —
    /// a single low-similarity window can be a noisy/short utterance.
    private let voiceMismatchConsecutiveWindows = 2
    private let voiceMismatchRefractorySeconds: TimeInterval = 30.0

    /// RMS power floor above which audio is treated as "active" (0.0–1.0).
    ///
    /// Typical levels at a MacBook mic (1 m from source):
    ///   - Ambient / HVAC:             0.001 – 0.008
    ///   - Candidate's own clear speech: 0.06  – 0.20
    ///   - Background coaching voice (speaker, 1–2 m away): 0.015 – 0.05
    ///
    /// Because detection only runs while the candidate is expected to be silent,
    /// the threshold sits just above ambient, at the bottom of the coaching
    /// band. Will still miss very quiet earpiece coaching (not mic-detectable
    /// by design).
    private let rmsThreshold: Float = 0.015
    /// Seconds the RMS must stay above threshold before a finding fires.
    /// 5 s filters out brief exclamations or paper-rustling.
    private let sustainSeconds: TimeInterval = 5.0
    /// Minimum gap between successive findings to avoid alert fatigue.
    private let refractorySeconds: TimeInterval = 30.0

    public nonisolated init() {}

    public func start() {
        guard !running,
              AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        else { return }

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { return }

        // Resampler to the speaker model's fixed input format. Built once here
        // and captured by value into the tap closure — never touched through
        // `self`, so it stays outside AudioAnomalyMonitor's main-actor isolation
        // even though the tap fires on a real-time audio thread.
        let speakerFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: SpeakerEmbedder.sampleRate,
            channels: 1,
            interleaved: false
        )
        let speakerConverter = speakerFormat.flatMap { AVAudioConverter(from: format, to: $0) }

        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            let rms = Self.rms(buffer)
            let voiceChunk: [Float]?
            if let target = speakerFormat, let converter = speakerConverter {
                voiceChunk = AudioResampling.resampleMono(buffer, converter: converter, targetFormat: target)
            } else {
                voiceChunk = nil
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.handle(rms: rms, voiceChunk: voiceChunk) }
            }
        }

        engine.prepare()
        do {
            try engine.start()
            running = true
        } catch {
            input.removeTap(onBus: 0)
        }
    }

    public func stop() {
        guard running else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        running = false
        exceededSince = nil
        lastFiredAt = nil
        episodeCount = 0
        silentMouthVoiceSince = nil
        secondVoiceLastFiredAt = nil
        secondVoiceEpisode = 0
        isCandidateSpeechExpected = false
        voiceRing = []
        voiceMismatchStreak = 0
        voiceMismatchLastFiredAt = nil
        voiceMismatchEpisode = 0
    }

    // MARK: - RMS handling (main actor)

    /// Internal (not private) with an injectable clock so the sustain/refractory
    /// state machine is unit-testable without a live microphone.
    func handle(rms: Float, voiceChunk: [Float]? = nil, at now: Date = Date()) {
        // Voice-identity accumulation runs off the rms>threshold gate like the
        // background-audio check below, but independently of it — it must keep
        // accumulating even while `isCandidateSpeechExpected` is true, since a
        // stand-in dictating a scripted answer is exactly the case to catch.
        if rms > rmsThreshold, let chunk = voiceChunk, !chunk.isEmpty,
           SpeakerEmbedder.shared.isAvailable, SpeakerEmbedder.shared.isEnrolled {
            voiceRing.append(contentsOf: chunk)
            if voiceRing.count >= SpeakerEmbedder.windowSamples {
                let window = Array(voiceRing.prefix(SpeakerEmbedder.windowSamples))
                voiceRing.removeFirst(SpeakerEmbedder.windowSamples)
                // CoreML inference must not run on the main actor — hop off,
                // then bring only the resulting scalar back for the state machine.
                Task.detached { [weak self] in
                    guard let similarity = SpeakerEmbedder.shared.compareToBaseline(waveform: window)
                    else { return }
                    guard let self else { return }
                    await self.handleVoiceSimilarity(similarity)
                }
            }
        }

        guard rms > rmsThreshold else {
            exceededSince = nil
            silentMouthVoiceSince = nil
            return
        }
        let mouthMoving = mouthActivityProvider?()

        // ── Second voice: audio while the mouth is verifiably still ──────────
        // Runs regardless of the dictation gate — a coach talking over the
        // candidate's pause mid-answer is exactly the case worth catching.
        if mouthMoving == false {
            if silentMouthVoiceSince == nil { silentMouthVoiceSince = now }
            if let since = silentMouthVoiceSince,
               now.timeIntervalSince(since) >= secondVoiceSustainSeconds,
               secondVoiceLastFiredAt.map({ now.timeIntervalSince($0) >= refractorySeconds }) ?? true {
                silentMouthVoiceSince = nil
                secondVoiceLastFiredAt = now
                secondVoiceEpisode += 1
                let suffix = secondVoiceEpisode > 1 ? " (\(secondVoiceEpisode)×)" : ""
                onFinding?(IntegrityFinding(
                    category: .secondVoice,
                    severity: .high,
                    detail: "Speech detected while the candidate's mouth was still — possible second voice\(suffix)"
                ))
            }
        } else {
            silentMouthVoiceSince = nil
        }

        // ── Background audio: sustained voice outside dictation ──────────────
        guard !isCandidateSpeechExpected else {
            exceededSince = nil
            return
        }
        // Mouth visibly moving = the candidate's own voice (reading the
        // question aloud, thinking out loud) — not background coaching.
        guard mouthMoving != true else {
            exceededSince = nil
            return
        }
        if exceededSince == nil { exceededSince = now }
        guard let since = exceededSince,
              now.timeIntervalSince(since) >= sustainSeconds else { return }
        if let last = lastFiredAt, now.timeIntervalSince(last) < refractorySeconds { return }

        lastFiredAt = now
        exceededSince = nil
        episodeCount += 1
        // Episode-numbered detail so IntegrityMonitor's category|detail de-dupe
        // records every distinct event, not just the first.
        let suffix = episodeCount > 1 ? " (\(episodeCount)×)" : ""
        onFinding?(IntegrityFinding(
            category: .backgroundAudio,
            severity: .medium,
            detail: "Voice-level audio while candidate was not answering — possible coaching\(suffix)"
        ))
    }

    // MARK: - Voice-identity state machine (main actor)

    /// Consecutive-window sustain + refractory, split out from the CoreML call
    /// itself so it is unit-testable with a synthetic similarity stream and an
    /// injectable clock, the same shape as the rms-based checks above.
    func handleVoiceSimilarity(_ similarity: Float, at now: Date = Date()) {
        if similarity < SpeakerEmbedder.shared.similarityThreshold {
            voiceMismatchStreak += 1
        } else {
            voiceMismatchStreak = 0
        }
        guard voiceMismatchStreak >= voiceMismatchConsecutiveWindows else { return }
        voiceMismatchStreak = 0
        if let last = voiceMismatchLastFiredAt, now.timeIntervalSince(last) < voiceMismatchRefractorySeconds {
            return
        }
        voiceMismatchLastFiredAt = now
        voiceMismatchEpisode += 1
        let suffix = voiceMismatchEpisode > 1 ? " (\(voiceMismatchEpisode)×)" : ""
        onFinding?(IntegrityFinding(
            category: .voiceMismatch,
            severity: .high,
            detail: "Voice doesn't match the enrolled baseline — possible different speaker\(suffix)"
        ))
    }

    // MARK: - Audio maths (nonisolated — called from CoreAudio thread)

    private nonisolated static func rms(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let data = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        let n = Int(buffer.frameLength)
        var sum: Float = 0
        for i in 0..<n { sum += data[i] * data[i] }
        return (sum / Float(n)).squareRoot()
    }
}
