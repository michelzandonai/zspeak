import AVFoundation
import Foundation

/// Conversor de samples Float32 para PCM16 little-endian 16 kHz mono em RAM.
public enum PCM16AudioEncoder {
    public static let targetSampleRate: Double = 16_000

    /// Converte samples normalizados `[-1, 1]` para buffer PCM16 little-endian pronto para envio.
    public static func encodePCM16LE(_ samples: [Float]) -> Data {
        guard !samples.isEmpty else { return Data() }
        var data = Data(count: samples.count * 2)
        data.withUnsafeMutableBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            let out = base.assumingMemoryBound(to: UInt8.self)
            for i in samples.indices {
                let sample = samples[i]
                let clamped: Float
                if sample.isFinite {
                    clamped = max(-1.0, min(1.0, sample))
                } else {
                    clamped = 0
                }
                let scaled = Int16(clamped >= 1.0 ? 32767 : Int32((clamped * 32767.0).rounded()))
                let bits = UInt16(bitPattern: scaled)
                let offset = i * 2
                out[offset] = UInt8(bits & 0xFF)
                out[offset + 1] = UInt8((bits >> 8) & 0xFF)
            }
        }
        return data
    }

    /// Converte buffer PCM16 little-endian para samples Float32 normalizados `[-1, 1]`.
    public static func decodePCM16LE(_ data: Data) -> [Float] {
        let sampleCount = data.count / 2
        guard sampleCount > 0 else { return [] }
        var output = [Float](repeating: 0, count: sampleCount)
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            for i in 0..<sampleCount {
                let offset = i * 2
                let bits = UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
                let signed = Int16(bitPattern: bits)
                output[i] = max(-1.0, min(1.0, Float(signed) / 32767.0))
            }
        }
        return output
    }

    /// Aplica ganho adaptativo limitado (+15,5 dB máx.) em voz baixa sem amplificar ruído de fundo ou gerar clipping.
    public static func normalizeForSpeech(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty else { return samples }

        var peak: Float = 0
        var sumSquares: Double = 0
        for s in samples where s.isFinite {
            let absVal = abs(s)
            if absVal > peak { peak = absVal }
            sumSquares += Double(s) * Double(s)
        }
        let rms = Float(sqrt(sumSquares / Double(samples.count)))

        guard peak >= 0.006, rms >= 0.002 else {
            return samples
        }
        guard rms < 0.14, peak < 0.80 else {
            return samples
        }

        let gain = min(4.0, min(0.80 / peak, 0.14 / rms))
        guard gain > 1.05 else {
            return samples
        }

        return samples.map { s in
            guard s.isFinite else { return 0 }
            return max(-1.0, min(1.0, s * gain))
        }
    }

    /// Calcula nível RMS normalizado em curva logarítmica dBFS `[0, 1]` para voz à distância.
    public static func normalizedRMS(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Double = 0
        for s in samples where s.isFinite {
            let v = Double(s)
            sum += v * v
        }
        let rms = sqrt(sum / Double(samples.count))
        guard rms > 0.002 else { return 0 }
        let db = 20.0 * log10(rms)
        return Float(max(0.0, min(1.0, (db + 42.0) / 36.0)))
    }

    /// Reamostra linearmente para 16 kHz quando o hardware não usar `AVAudioConverter`.
    public static func resampleTo16kMono(_ samples: [Float], sourceSampleRate: Double) -> [Float] {
        guard !samples.isEmpty, sourceSampleRate > 0 else { return [] }
        if abs(sourceSampleRate - targetSampleRate) < 1.0 {
            return samples
        }

        let ratio = sourceSampleRate / targetSampleRate
        let outputCount = max(1, Int((Double(samples.count) / ratio).rounded(.down)))
        var output = [Float](repeating: 0, count: outputCount)

        for i in 0..<outputCount {
            let srcPos = Double(i) * ratio
            let idx = Int(srcPos)
            let frac = Float(srcPos - Double(idx))
            let a = samples[min(idx, samples.count - 1)]
            let b = samples[min(idx + 1, samples.count - 1)]
            output[i] = a + (b - a) * frac
        }
        return output
    }
}

/// Payload pronto para envio a `/v1/transcribe`.
/// Quando `.m4a` é selecionado, `audioFormatHeader` fica `nil` para o servidor decodificar o container.
public struct RemoteAudioUploadPayload: Sendable {
    public let data: Data
    public let contentType: String
    public let audioFormatHeader: String?

    public init(data: Data, contentType: String, audioFormatHeader: String?) {
        self.data = data
        self.contentType = contentType
        self.audioFormatHeader = audioFormatHeader
    }
}

/// Codificador AAC `.m4a` leve em chunks (evita pico de RAM) para reduzir banda no upload final.
public enum M4AAudioEncoder {
    public static let defaultBitRate: Int = 32_000

    /// Converte PCM16LE 16 kHz mono para `.m4a` (AAC-LC). Retorna `nil` em qualquer falha.
    public static func encodePCM16LE(
        _ pcmData: Data,
        sampleRate: Double = PCM16AudioEncoder.targetSampleRate,
        bitRate: Int = defaultBitRate
    ) -> Data? {
        let sampleCount = pcmData.count / 2
        guard sampleCount >= 1_600, sampleRate > 0 else { return nil }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("zspeak-upload-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        guard let inputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            return nil
        }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: bitRate,
        ]

        do {
            let chunkFrames = 4_096
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: inputFormat,
                frameCapacity: AVAudioFrameCount(chunkFrames)
            ) else {
                return nil
            }

            // Fecha o AVAudioFile antes de ler os bytes para finalizar o átomo `moov` do MP4.
            try autoreleasepool {
                let outputFile = try AVAudioFile(
                    forWriting: tempURL,
                    settings: settings,
                    commonFormat: .pcmFormatFloat32,
                    interleaved: false
                )
                try pcmData.withUnsafeBytes { rawBuffer in
                    guard let base = rawBuffer.baseAddress,
                          let channelData = buffer.floatChannelData?[0] else {
                        return
                    }
                    let bytes = base.assumingMemoryBound(to: UInt8.self)
                    var offset = 0
                    while offset < sampleCount {
                        let count = min(chunkFrames, sampleCount - offset)
                        for i in 0..<count {
                            let byteIdx = (offset + i) * 2
                            let bits = UInt16(bytes[byteIdx]) | (UInt16(bytes[byteIdx + 1]) << 8)
                            let signed = Int16(bitPattern: bits)
                            channelData[i] = max(-1.0, min(1.0, Float(signed) / 32767.0))
                        }
                        buffer.frameLength = AVAudioFrameCount(count)
                        try outputFile.write(from: buffer)
                        offset += count
                    }
                }
            }

            let data = try Data(contentsOf: tempURL)
            return data.isEmpty ? nil : data
        } catch {
            return nil
        }
    }

    /// Seleciona `.m4a` apenas se o arquivo for válido e menor que o PCM16 original.
    public static func chooseUploadPayload(
        pcmData: Data,
        encoder: (Data) -> Data? = { encodePCM16LE($0) }
    ) -> RemoteAudioUploadPayload {
        if let encoded = encoder(pcmData), !encoded.isEmpty, encoded.count < pcmData.count {
            return RemoteAudioUploadPayload(
                data: encoded,
                contentType: "audio/mp4",
                audioFormatHeader: nil
            )
        }
        return RemoteAudioUploadPayload(
            data: pcmData,
            contentType: "application/octet-stream",
            audioFormatHeader: "pcm16le-16000-mono"
        )
    }
}

/// Motivo pelo qual uma captura de áudio foi descartada antes do envio ao ASR.
public enum AccidentalCaptureReason: String, Equatable, Sendable {
    case tooShort
    case silenceOrAmbientNoise
}

/// Resultado da triagem anti-captura acidental aplicada antes de transcrever no iOS.
public enum AccidentalCaptureDecision: Equatable, Sendable {
    case valid
    case discarded(AccidentalCaptureReason)

    public var isValid: Bool {
        if case .valid = self { return true }
        return false
    }
}

/// Protege contra toques acidentais muito curtos, cliques impulsivos ou ruído ambiente contínuo
/// antes de acionar o modelo local ou enviar áudio para o Mac/VPS.
public enum AccidentalCaptureGuard {
    public static let minimumDurationSeconds: Double = 0.35
    public static let minimumPeakAmplitude: Float = 0.015
    public static let minimumActiveFrameRMS: Float = 0.006
    public static let minimumActiveFramesCount: Int = 3

    public static func evaluate(
        samples: [Float],
        sampleRate: Double = PCM16AudioEncoder.targetSampleRate
    ) -> AccidentalCaptureDecision {
        guard sampleRate > 0 else { return .discarded(.tooShort) }
        let durationSeconds = Double(samples.count) / sampleRate
        guard durationSeconds >= minimumDurationSeconds else {
            return .discarded(.tooShort)
        }

        let windowSize = max(1, Int(sampleRate * 0.020))
        let hopSize = max(1, Int(sampleRate * 0.010))
        guard samples.count >= windowSize else {
            return .discarded(.tooShort)
        }

        var globalPeak: Float = 0
        var frameRMSValues: [Float] = []
        frameRMSValues.reserveCapacity(max(1, samples.count / hopSize))

        var start = 0
        while start + windowSize <= samples.count {
            var sumSquares: Float = 0
            for idx in start..<(start + windowSize) {
                let s = samples[idx]
                if s.isFinite {
                    let absVal = abs(s)
                    if absVal > globalPeak { globalPeak = absVal }
                    sumSquares += s * s
                }
            }
            frameRMSValues.append(sqrt(sumSquares / Float(windowSize)))
            start += hopSize
        }

        guard globalPeak >= minimumPeakAmplitude, !frameRMSValues.isEmpty else {
            return .discarded(.silenceOrAmbientNoise)
        }

        // Estima piso de ruído (20º percentil) para distinguir voz real de ruído ambiente constante.
        let sorted = frameRMSValues.sorted()
        let noiseFloor = sorted[min(sorted.count - 1, max(0, Int(Double(sorted.count) * 0.20)))]
        let dynamicThreshold = max(minimumActiveFrameRMS, noiseFloor * 1.65)
        let activeFrames = frameRMSValues.reduce(0) { count, rms in
            count + (rms >= dynamicThreshold ? 1 : 0)
        }

        if activeFrames >= minimumActiveFramesCount {
            return .valid
        }
        // Permite voz sustentada e estável (ex.: tom contínuo em ambiente silencioso) onde quase todos os frames superam o piso mínimo.
        let strongFrames = frameRMSValues.reduce(0) { count, rms in
            count + (rms >= max(minimumActiveFrameRMS * 2.5, 0.018) ? 1 : 0)
        }
        if strongFrames >= minimumActiveFramesCount {
            return .valid
        }
        return .discarded(.silenceOrAmbientNoise)
    }
}
