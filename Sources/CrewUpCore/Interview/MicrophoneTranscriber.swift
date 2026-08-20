import AVFoundation
import Combine
import Foundation
import os
import ParakeetStreamingASR
import NemotronStreamingASR
import ParakeetASR
import Qwen3ASR
import OmnilingualASR
import WhisperKit

// MARK: - User-visible issues

public enum TranscriptionIssue: Equatable, Sendable {
    case permissionDenied
    case modelUnavailable(String)
    case failed(String)

    public var title: String {
        switch self {
        case .permissionDenied:   return "Microphone access is off"
        case .modelUnavailable:   return "Speech model unavailable"
        case .failed:             return "Transcription error"
        }
    }
    public var message: String {
        switch self {
        case .permissionDenied:
            return "Crew Up needs Microphone access. Enable it in System Settings → Privacy & Security → Microphone."
        case let .modelUnavailable(d):
            return "The on-device speech model couldn't be prepared. \(d)\n\nCheck your internet connection — the model downloads once and is cached locally."
        case let .failed(d):
            return "Something went wrong while transcribing. \(d)"
        }
    }
    public var inlineLabel: String {
        switch self {
        case .permissionDenied:   return "Mic permission needed"
        case .modelUnavailable:   return "Model unavailable — tap for details"
        case .failed:             return "Transcription error — tap for details"
        }
    }
}

// MARK: - Engine tag

public enum TranscriptionEngine: Equatable {
    case parakeet       // Parakeet EOU 120M — streaming + EOU
    case nemotron       // Nemotron 3.5 0.6B — streaming
    case parakeetTDT    // Parakeet TDT v3 — batch after stop
    case qwen3          // Qwen3-ASR 0.6B — VAD batch after stop
    case omnilingual    // Omnilingual 300M — batch after stop
    case whiskerKit     // WhisperKit *.en — batch after stop
    case unavailable
}

// MARK: - Session actors (inference sessions / models are not thread-safe)

private actor ParakeetSessionActor {
    private var session: ParakeetStreamingASR.StreamingSession?
    private let model: ParakeetStreamingASRModel

    init(model: ParakeetStreamingASRModel) throws {
        self.model = model
        session = try model.createSession()
    }
    func push(_ samples: [Float]) throws -> [ParakeetStreamingASRModel.PartialTranscript] {
        guard let session else { return [] }
        return try session.pushAudio(samples)
    }
    func finalize() throws -> [ParakeetStreamingASRModel.PartialTranscript] {
        guard let session else { return [] }
        return try session.finalize()
    }
    func reset() throws { session = try model.createSession() }
}

private actor NemotronSessionActor {
    private var session: NemotronStreamingASR.StreamingSession?
    private let model: NemotronStreamingASRModel

    init(model: NemotronStreamingASRModel) throws {
        self.model = model
        session = try model.createSession()
    }
    func push(_ samples: [Float]) throws -> [NemotronStreamingASRModel.PartialTranscript] {
        guard let session else { return [] }
        return try session.pushAudio(samples)
    }
    func finalize() throws -> [NemotronStreamingASRModel.PartialTranscript] {
        guard let session else { return [] }
        return try session.finalize()
    }
    func reset() throws { session = try model.createSession() }
}

// Batch model actors — run synchronous inference off the MainActor.
// Calling `await actor.transcribe(audio)` suspends the main thread and
// executes on the actor's cooperative executor.

private actor ParakeetTDTActor {
    private let model: ParakeetASRModel
    init(model: ParakeetASRModel) { self.model = model }
    func transcribe(_ audio: [Float]) throws -> String {
        try model.transcribeAudio(audio, sampleRate: 16000)
    }
}

private actor Qwen3Actor {
    private let model: Qwen3ASR.StreamingASR
    init(model: Qwen3ASR.StreamingASR) { self.model = model }
    func transcribe(_ audio: [Float]) async throws -> String {
        var fullText = ""
        for try await segment in model.transcribeStream(audio: audio, sampleRate: 16000) {
            if segment.isFinal {
                fullText += fullText.isEmpty ? segment.text : " \(segment.text)"
            }
        }
        return fullText.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private actor OmnilingualActor {
    private let model: OmnilingualASRModel
    init(model: OmnilingualASRModel) { self.model = model }
    func transcribe(_ audio: [Float]) throws -> String {
        try model.transcribeAudio(audio, sampleRate: 16000)
    }
}

// MARK: - MicrophoneTranscriber

/// Live on-device speech-to-text with a user-selectable ASR model.
/// Call `preload()` at app launch, `selectModel(_:)` to switch engines.
@MainActor
public final class MicrophoneTranscriber: ObservableObject {
    public enum Status: Equatable { case idle, preparing, recording }

    @Published public private(set) var transcript: String = ""
    @Published public private(set) var status: Status = .idle

    public enum ModelState: Equatable {
        case notStarted
        case downloading(Double)   // 0…1
        case loading               // CoreML / MLX load from disk
        case ready
        case failed(String)
    }
    @Published public private(set) var modelState: ModelState = .notStarted

    @Published public private(set) var selectedModel: ASRModel = {
        let savedId = UserDefaults.standard.string(forKey: "selectedASRModelId") ?? ""
        return ASRModel.find(id: savedId)
    }()

    @Published public private(set) var engine: TranscriptionEngine = .unavailable
    @Published public private(set) var engineLabel: String = ""
    @Published public var issue: TranscriptionIssue?

    /// True when the current engine produces transcription only after stop (not live).
    public var isBatchEngine: Bool {
        switch engine {
        case .parakeetTDT, .qwen3, .omnilingual, .whiskerKit: return true
        default: return false
        }
    }

    private let log = Logger(subsystem: "com.crewup.app", category: "speech")

    // Audio pipeline
    private let audioEngine = AVAudioEngine()
    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    private var converter: AVAudioConverter?

    // Streaming engines
    private var parakeetModel: ParakeetStreamingASRModel?
    private var parakeetActor: ParakeetSessionActor?
    private var committedText = ""

    private var nemotronModel: NemotronStreamingASRModel?
    private var nemotronActor: NemotronSessionActor?

    // Batch engines (share a sample buffer, transcribe on stop)
    private var parakeetTDTActor: ParakeetTDTActor?
    private var qwen3Actor: Qwen3Actor?
    private var omnilingualActor: OmnilingualActor?
    private var whisperKit: WhisperKit?
    private var batchBuffer: [Float] = []

    private var preloadTask: Task<Void, Never>?

    public init() {}

    // MARK: - Model selection + lifecycle

    /// Begin downloading/loading the currently selected model in the background.
    /// Safe to call multiple times — repeated calls are ignored unless state is `.notStarted`.
    public func preload() {
        guard case .notStarted = modelState else { return }
        preloadTask = Task { await loadEngine(for: selectedModel) }
    }

    /// Switch to a different ASR model. Cancels any in-progress download, clears
    /// the current engine state, and immediately begins loading the new model.
    public func selectModel(_ model: ASRModel) {
        guard model.id != selectedModel.id else { return }
        preloadTask?.cancel()
        preloadTask = nil
        // Tear down all engines
        parakeetModel = nil;    parakeetActor = nil
        nemotronModel = nil;    nemotronActor = nil
        parakeetTDTActor = nil; qwen3Actor = nil; omnilingualActor = nil
        whisperKit = nil
        engine = .unavailable;  engineLabel = ""
        committedText = "";     batchBuffer = []
        // Persist and start loading
        selectedModel = model
        UserDefaults.standard.set(model.id, forKey: "selectedASRModelId")
        modelState = .notStarted
        preload()
    }

    // MARK: - Recording

    public func clearIssue() { issue = nil }

    public func clearTranscript() {
        transcript = ""
        committedText = ""
        batchBuffer = []
    }

    public func toggle() async {
        if status == .idle { await start() } else { stop() }
    }

    public var micPermission: AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    public func start() async {
        guard status == .idle else { return }
        issue = nil
        transcript = ""
        committedText = ""
        status = .preparing

        guard await requestMicPermission() else {
            issue = .permissionDenied
            status = .idle
            return
        }

        if let task = preloadTask { await task.value }

        // Ensure streaming sessions exist
        if let model = parakeetModel, parakeetActor == nil {
            parakeetActor = try? ParakeetSessionActor(model: model)
        }
        if let model = nemotronModel, nemotronActor == nil {
            nemotronActor = try? NemotronSessionActor(model: model)
        }

        guard engine != .unavailable else {
            if case .failed(let reason) = modelState { issue = .modelUnavailable(reason) }
            status = .idle
            return
        }

        guard startAudioEngine() else { status = .idle; return }

        batchBuffer = []
        status = .recording
        log.notice("recording started (engine=\(String(describing: self.engine)))")
    }

    public func stop() {
        stopAudioEngine()

        switch engine {
        case .parakeet:
            if let actor = parakeetActor {
                Task {
                    if let finals = try? await actor.finalize(), let last = finals.last {
                        let full = committedText.isEmpty ? last.text : committedText + " " + last.text
                        transcript = full.trimmingCharacters(in: .whitespaces)
                    }
                    try? await actor.reset()
                    committedText = ""
                }
            }
        case .nemotron:
            if let actor = nemotronActor {
                Task {
                    if let finals = try? await actor.finalize(), let last = finals.last {
                        let full = committedText.isEmpty ? last.text : committedText + " " + last.text
                        transcript = full.trimmingCharacters(in: .whitespaces)
                    }
                    try? await actor.reset()
                    committedText = ""
                }
            }
        case .parakeetTDT:  Task { await transcribeWithParakeetTDT() }
        case .qwen3:        Task { await transcribeWithQwen3() }
        case .omnilingual:  Task { await transcribeWithOmnilingual() }
        case .whiskerKit:   Task { await transcribeWithWhisper() }
        case .unavailable:  break
        }

        if status != .idle { status = .idle }
        log.notice("recording stopped (chars=\(self.transcript.count))")
    }

    // MARK: - Engine loading

    private func loadEngine(for model: ASRModel) async {
        switch model.kind {
        case .parakeet:     await loadParakeet()
        case .nemotron:     await loadNemotron()
        case .parakeetTDT:  await loadParakeetTDT()
        case .qwen3:        await loadQwen3()
        case .omnilingual:  await loadOmnilingual()
        case .whisper:      await loadWhisper(model.whisperModelName ?? "openai_whisper-base.en")
        }
    }

    private func loadParakeet() async {
        modelState = .downloading(0)
        do {
            log.notice("loading Parakeet EOU 120M…")
            let model = try await ParakeetStreamingASRModel.fromPretrained { [weak self] progress, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if progress < 0.70 { self.modelState = .downloading(progress) }
                    else { self.modelState = .loading }
                }
            }
            parakeetModel = model
            parakeetActor = try? ParakeetSessionActor(model: model)
            engine = .parakeet
            engineLabel = "Parakeet EOU 120M INT8"
            modelState = .ready
            log.notice("Parakeet EOU loaded")
        } catch {
            log.error("Parakeet EOU load failed: \(error.localizedDescription)")
            engine = .unavailable; engineLabel = ""
            modelState = .failed(error.localizedDescription)
        }
    }

    private func loadNemotron() async {
        modelState = .downloading(0)
        do {
            log.notice("loading Nemotron 3.5 0.6B…")
            let model = try await NemotronStreamingASRModel.fromPretrained { [weak self] progress, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if progress < 0.70 { self.modelState = .downloading(progress) }
                    else { self.modelState = .loading }
                }
            }
            nemotronModel = model
            nemotronActor = try? NemotronSessionActor(model: model)
            engine = .nemotron
            engineLabel = "Nemotron 3.5 ASR 0.6B INT8"
            modelState = .ready
            log.notice("Nemotron loaded")
        } catch {
            log.error("Nemotron load failed: \(error.localizedDescription)")
            engine = .unavailable; engineLabel = ""
            modelState = .failed(error.localizedDescription)
        }
    }

    private func loadParakeetTDT() async {
        modelState = .downloading(0)
        do {
            log.notice("loading Parakeet TDT v3…")
            let model = try await ParakeetASRModel.fromPretrained { [weak self] progress, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if progress < 0.80 { self.modelState = .downloading(progress) }
                    else { self.modelState = .loading }
                }
            }
            parakeetTDTActor = ParakeetTDTActor(model: model)
            engine = .parakeetTDT
            engineLabel = "Parakeet TDT v3"
            modelState = .ready
            log.notice("Parakeet TDT loaded")
        } catch {
            log.error("Parakeet TDT load failed: \(error.localizedDescription)")
            engine = .unavailable; engineLabel = ""
            modelState = .failed(error.localizedDescription)
        }
    }

    private func loadQwen3() async {
        modelState = .downloading(0)
        do {
            log.notice("loading Qwen3-ASR 0.6B…")
            let model = try await Qwen3ASR.StreamingASR.fromPretrained { [weak self] progress, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if progress < 0.85 { self.modelState = .downloading(progress) }
                    else { self.modelState = .loading }
                }
            }
            qwen3Actor = Qwen3Actor(model: model)
            engine = .qwen3
            engineLabel = "Qwen3-ASR 0.6B"
            modelState = .ready
            log.notice("Qwen3-ASR loaded")
        } catch {
            log.error("Qwen3-ASR load failed: \(error.localizedDescription)")
            engine = .unavailable; engineLabel = ""
            modelState = .failed(error.localizedDescription)
        }
    }

    private func loadOmnilingual() async {
        modelState = .downloading(0)
        do {
            log.notice("loading Omnilingual ASR 300M…")
            let model = try await OmnilingualASRModel.fromPretrained { [weak self] progress, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if progress < 0.80 { self.modelState = .downloading(progress) }
                    else { self.modelState = .loading }
                }
            }
            omnilingualActor = OmnilingualActor(model: model)
            engine = .omnilingual
            engineLabel = "Omnilingual 300M"
            modelState = .ready
            log.notice("Omnilingual ASR loaded")
        } catch {
            log.error("Omnilingual load failed: \(error.localizedDescription)")
            engine = .unavailable; engineLabel = ""
            modelState = .failed(error.localizedDescription)
        }
    }

    private func loadWhisper(_ modelName: String) async {
        modelState = .downloading(0)
        do {
            log.notice("loading WhisperKit \(modelName)…")
            let wk = try await WhisperKit(model: modelName)
            whisperKit = wk
            engine = .whiskerKit
            engineLabel = modelName.replacingOccurrences(of: "openai_", with: "")
            modelState = .ready
            log.notice("WhisperKit loaded (\(modelName))")
        } catch {
            log.error("WhisperKit load failed: \(error.localizedDescription)")
            engine = .unavailable; engineLabel = ""
            modelState = .failed(error.localizedDescription)
        }
    }

    // MARK: - Audio engine

    private func startAudioEngine() -> Bool {
        let input = audioEngine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            issue = .modelUnavailable("No usable microphone input.")
            return false
        }
        guard let conv = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            issue = .modelUnavailable("Cannot convert mic audio to 16 kHz.")
            return false
        }
        converter = conv

        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            guard let self, let converter = self.converter else { return }
            guard let converted = Self.resample(buffer, using: converter, to: self.targetFormat) else { return }
            let samples = Self.extractFloats(from: converted)
            guard !samples.isEmpty else { return }
            Task { [weak self] in
                guard let self else { return }
                switch self.engine {
                case .parakeet:
                    await self.pushToParakeet(samples)
                case .nemotron:
                    await self.pushToNemotron(samples)
                case .parakeetTDT, .qwen3, .omnilingual, .whiskerKit:
                    await MainActor.run { self.batchBuffer.append(contentsOf: samples) }
                case .unavailable:
                    break
                }
            }
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
            return true
        } catch {
            log.error("audio engine start failed: \(error.localizedDescription)")
            issue = .failed("Audio engine failed to start: \(error.localizedDescription)")
            return false
        }
    }

    private func stopAudioEngine() {
        audioEngine.inputNode.removeTap(onBus: 0)
        if audioEngine.isRunning { audioEngine.stop() }
    }

    // MARK: - Parakeet streaming

    private func pushToParakeet(_ samples: [Float]) async {
        guard let actor = parakeetActor else { return }
        do {
            for partial in try await actor.push(samples) {
                if partial.eouDetected || partial.isFinal {
                    committedText = committedText.isEmpty ? partial.text : committedText + " " + partial.text
                    transcript = committedText.trimmingCharacters(in: .whitespaces)
                    try? await actor.reset()
                } else {
                    transcript = (committedText.isEmpty ? partial.text : committedText + " " + partial.text)
                        .trimmingCharacters(in: .whitespaces)
                }
            }
        } catch {
            log.error("Parakeet pushAudio error: \(error.localizedDescription)")
        }
    }

    // MARK: - Nemotron streaming

    private func pushToNemotron(_ samples: [Float]) async {
        guard let actor = nemotronActor else { return }
        do {
            for partial in try await actor.push(samples) {
                if partial.isFinal {
                    committedText = committedText.isEmpty ? partial.text : committedText + " " + partial.text
                    transcript = committedText.trimmingCharacters(in: .whitespaces)
                    try? await actor.reset()
                } else {
                    transcript = (committedText.isEmpty ? partial.text : committedText + " " + partial.text)
                        .trimmingCharacters(in: .whitespaces)
                }
            }
        } catch {
            log.error("Nemotron pushAudio error: \(error.localizedDescription)")
        }
    }

    // MARK: - Batch transcription (runs after stop())

    private func transcribeWithParakeetTDT() async {
        guard let actor = parakeetTDTActor, !batchBuffer.isEmpty else { return }
        let captured = batchBuffer
        batchBuffer = []
        do {
            let text = try await actor.transcribe(captured)
            transcript = text
        } catch {
            log.error("ParakeetTDT transcribe error: \(error.localizedDescription)")
            issue = .failed(error.localizedDescription)
        }
    }

    private func transcribeWithQwen3() async {
        guard let actor = qwen3Actor, !batchBuffer.isEmpty else { return }
        let captured = batchBuffer
        batchBuffer = []
        do {
            let text = try await actor.transcribe(captured)
            transcript = text
        } catch {
            log.error("Qwen3 transcribe error: \(error.localizedDescription)")
            issue = .failed(error.localizedDescription)
        }
    }

    private func transcribeWithOmnilingual() async {
        guard let actor = omnilingualActor, !batchBuffer.isEmpty else { return }
        let captured = batchBuffer
        batchBuffer = []
        do {
            let text = try await actor.transcribe(captured)
            transcript = text
        } catch {
            log.error("Omnilingual transcribe error: \(error.localizedDescription)")
            issue = .failed(error.localizedDescription)
        }
    }

    private func transcribeWithWhisper() async {
        guard let wk = whisperKit, !batchBuffer.isEmpty else { return }
        let captured = batchBuffer
        batchBuffer = []
        do {
            let results: [TranscriptionResult] = try await wk.transcribe(audioArray: captured)
            transcript = results.map(\.text).joined(separator: " ")
        } catch {
            log.error("WhisperKit transcribe error: \(error.localizedDescription)")
            issue = .failed(error.localizedDescription)
        }
    }

    // MARK: - Permissions

    private func requestMicPermission() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .authorized { return true }
        return await AVCaptureDevice.requestAccess(for: .audio)
    }

    // MARK: - Audio helpers (nonisolated — called from the audio tap thread)

    nonisolated private static func resample(
        _ buffer: AVAudioPCMBuffer,
        using converter: AVAudioConverter,
        to format: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 1)
        guard capacity > 0,
              let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity)
        else { return nil }
        var consumed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if consumed { status.pointee = .noDataNow; return nil }
            consumed = true; status.pointee = .haveData; return buffer
        }
        guard error == nil, out.frameLength > 0 else { return nil }
        return out
    }

    nonisolated private static func extractFloats(from buffer: AVAudioPCMBuffer) -> [Float] {
        guard let data = buffer.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)))
    }
}
