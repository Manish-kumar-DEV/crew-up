import AVFoundation
import Darwin
import Foundation
import NemotronStreamingASR
import OmnilingualASR
import ParakeetASR
import ParakeetStreamingASR
import Qwen3ASR
import WhisperKit

/// Runs one of the app's speech models over a manifest and writes JSONL.
///
///     crewup-asr-bench <manifest.jsonl> <model-id> <out.jsonl>
///
/// One model per process, so the peak-memory figure belongs to that model alone.
/// Each engine is driven the way `MicrophoneTranscriber` drives it.
@main
struct ASRBench {
    typealias Transcribe = ([Float]) async throws -> String

    struct Clip: Decodable {
        let id: String
        let path: String
    }

    struct BenchError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    /// Samples per push for the streaming engines: the app's 4096-frame tap at
    /// 48 kHz, after resampling to 16 kHz.
    static let tapSamples = 1365

    static func main() async {
        do {
            try await run()
        } catch {
            FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    static func run() async throws {
        let args = CommandLine.arguments
        guard args.count == 4 else {
            throw BenchError("usage: crewup-asr-bench <manifest.jsonl> <model-id> <out.jsonl>")
        }
        let clips = try String(contentsOfFile: args[1], encoding: .utf8)
            .split(separator: "\n")
            .map { try JSONDecoder().decode(Clip.self, from: Data($0.utf8)) }
        guard let first = clips.first else { throw BenchError("manifest is empty") }

        // Load time includes the download on a first run, so run twice if it matters.
        let loadStart = Date()
        let transcribe = try await loadModel(args[2])
        let loadSeconds = Date().timeIntervalSince(loadStart)

        // The first inference pays one-off Core ML setup costs, so discard it.
        _ = try? await transcribe(loadAudio(first.path))

        var lines: [String] = []
        for (index, clip) in clips.enumerated() {
            let audio = try loadAudio(clip.path)
            var text = ""
            var failure: Any = NSNull()
            let start = Date()
            do { text = try await transcribe(audio) } catch { failure = "\(error)" }
            lines.append(try json([
                "type": "clip", "id": clip.id, "text": text, "error": failure,
                "audio_seconds": Double(audio.count) / 16_000,
                "compute_seconds": Date().timeIntervalSince(start),
            ]))
            if (index + 1) % 50 == 0 { print("\(args[2]): \(index + 1)/\(clips.count)") }
        }
        lines.append(try json([
            "type": "model", "model": args[2], "load_seconds": loadSeconds,
            "peak_memory_mb": try peakMemoryMB(),
        ]))

        let out = URL(fileURLWithPath: args[3])
        try FileManager.default.createDirectory(
            at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (lines.joined(separator: "\n") + "\n").write(to: out, atomically: true, encoding: .utf8)
        print("\(args[2]): wrote \(clips.count) clips to \(args[3])")
    }

    // MARK: - Models (ids match ASRModel.catalog)

    static func loadModel(_ id: String) async throws -> Transcribe {
        switch id {
        case "parakeet-eou-120m":
            let model = try await ParakeetStreamingASRModel.fromPretrained()
            return { audio in
                var session = try model.createSession()
                var transcript = StreamingTranscript()
                for chunk in chunks(of: audio) {
                    for partial in try session.pushAudio(chunk) {
                        if transcript.add(partial.text, commit: partial.eouDetected || partial.isFinal) {
                            session = try model.createSession()
                        }
                    }
                }
                return transcript.finish(with: try session.finalize().last?.text)
            }
        case "nemotron-3.5-0.6b":
            let model = try await NemotronStreamingASRModel.fromPretrained()
            return { audio in
                var session = try model.createSession()
                var transcript = StreamingTranscript()
                for chunk in chunks(of: audio) {
                    for partial in try session.pushAudio(chunk) {
                        if transcript.add(partial.text, commit: partial.isFinal) {
                            session = try model.createSession()
                        }
                    }
                }
                return transcript.finish(with: try session.finalize().last?.text)
            }
        case "parakeet-tdt-v3":
            let model = try await ParakeetASRModel.fromPretrained()
            return { try model.transcribeAudio($0, sampleRate: 16_000) }
        case "qwen3-asr-0.6b":
            let model = try await Qwen3ASR.StreamingASR.fromPretrained()
            return { audio in
                var parts: [String] = []
                for try await segment in model.transcribeStream(audio: audio, sampleRate: 16_000)
                where segment.isFinal {
                    parts.append(segment.text)
                }
                return parts.joined(separator: " ")
            }
        case "omnilingual-300m":
            let model = try await OmnilingualASRModel.fromPretrained()
            return { try model.transcribeAudio($0, sampleRate: 16_000) }
        default:
            guard let variant = whisperVariants[id] else { throw BenchError("unknown model id: \(id)") }
            let kit = try await WhisperKit(model: variant)
            return { audio in
                let results: [TranscriptionResult] = try await kit.transcribe(audioArray: audio)
                return results.map(\.text).joined(separator: " ")
            }
        }
    }

    static let whisperVariants = [
        "whisper-tiny-en": "openai_whisper-tiny.en",
        "whisper-base-en": "openai_whisper-base.en",
        "whisper-small-en": "openai_whisper-small.en",
        "distil-whisper-large-v3": "distil-whisper_distil-large-v3_594MB",
        "whisper-large-v3-q": "openai_whisper-large-v3-v20240930_626MB",
        "whisper-large-v3-turbo": "openai_whisper-large-v3_turbo_954MB",
        "whisper-large-v3": "openai_whisper-large-v3_947MB",
    ]

    /// Same committed-plus-partial bookkeeping as `MicrophoneTranscriber`.
    struct StreamingTranscript {
        private var committed = ""
        private var shown = ""

        /// Returns true when the text was committed and the session must restart.
        mutating func add(_ text: String, commit: Bool) -> Bool {
            shown = committed.isEmpty ? text : committed + " " + text
            if commit { committed = shown }
            return commit
        }

        mutating func finish(with final: String?) -> String {
            if let final { _ = add(final, commit: true) }
            return shown.trimmingCharacters(in: .whitespaces)
        }
    }

    static func chunks(of audio: [Float]) -> [[Float]] {
        stride(from: 0, to: audio.count, by: tapSamples).map {
            Array(audio[$0..<min($0 + tapSamples, audio.count)])
        }
    }

    // MARK: - Audio, memory, output

    static func loadAudio(_ path: String) throws -> [Float] {
        let file = try AVAudioFile(
            forReading: URL(fileURLWithPath: path), commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        guard format.sampleRate == 16_000, format.channelCount == 1 else {
            throw BenchError("\(path) must be 16 kHz mono")
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw BenchError("cannot allocate a buffer for \(path)")
        }
        try file.read(into: buffer)
        guard let data = buffer.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)))
    }

    /// Peak physical footprint, the figure Activity Monitor calls "Memory".
    /// Memory that macOS charges to its own Neural Engine service is not included.
    static func peakMemoryMB() throws -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { throw BenchError("could not read memory usage") }
        return Double(info.ledger_phys_footprint_peak) / 1_048_576
    }

    static func json(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }
}
