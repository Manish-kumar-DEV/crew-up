import AVFoundation

/// Shared audio-resampling helper — both `AudioAnomalyMonitor` (continuous
/// voice-identity checking during the interview) and `VoiceEnrollmentRecorder`
/// (the one-shot baseline capture during setup) need to convert a tap buffer
/// at the hardware's native format to `SpeakerEmbedder`'s fixed 16 kHz mono
/// input, so the conversion lives here once.
enum AudioResampling {
    /// Resamples one tap buffer to `targetFormat` using AVAudioConverter's
    /// block-based API. Each call supplies exactly one buffer, so the input
    /// block hands it over once and signals `.noDataNow` on any further pull
    /// within the same conversion. `nonisolated` — safe to call from the
    /// real-time audio thread a tap callback runs on.
    nonisolated static func resampleMono(
        _ buffer: AVAudioPCMBuffer, converter: AVAudioConverter, targetFormat: AVAudioFormat
    ) -> [Float]? {
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 16
        guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return nil }

        var provided = false
        var conversionError: NSError?
        let status = converter.convert(to: out, error: &conversionError) { _, inputStatus in
            if provided {
                inputStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, conversionError == nil, let data = out.floatChannelData?[0] else { return nil }
        return Array(UnsafeBufferPointer(start: data, count: Int(out.frameLength)))
    }
}
