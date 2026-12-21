import AVFoundation

enum StreamingResamplerError: LocalizedError {
    case converterUnavailable
    case conversionFailed

    var errorDescription: String? {
        switch self {
        case .converterUnavailable:
            return "Não foi possível criar o conversor de sample rate"
        case .conversionFailed:
            return "Falha na conversão de sample rate"
        }
    }
}

/// Resampler streaming para o tap de captura: mantém UM `AVAudioConverter`
/// vivo durante toda a sessão do engine, preservando o estado interno do
/// filtro de decimação entre callbacks.
///
/// Motivação: o `AudioConverter` do FluidAudio é stateless por chamada — cria
/// um conversor novo e finaliza com `.endOfStream` a cada buffer. Com tap de
/// 512 frames (~10,7 ms @ 48 kHz), isso "prima" e "flusha" o filtro ~94×/s,
/// injetando transientes de borda periódicos no áudio 16 kHz entregue ao
/// Parakeet (ruído espectral que degrada WER) além de pagar alocação e
/// negociação de formato por callback.
final class StreamingResampler: @unchecked Sendable {
    private var lock = os_unfair_lock()
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private var outputBuffer: AVAudioPCMBuffer?
    private var _resetCount: Int = 0
    private let outputFormat: AVAudioFormat?
    private let targetSampleRate: Double

    /// Contagem de chamadas a `reset()` (útil para diagnóstico e testes).
    var resetCount: Int {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return _resetCount
    }

    init(targetSampleRate: Double = 16_000) {
        self.targetSampleRate = targetSampleRate
        outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: targetSampleRate,
            channels: 1, interleaved: false
        )
    }

    /// Converte um buffer do tap para 16 kHz mono float32 devolvendo uma cópia própria.
    /// Seguro para chamar da render thread — sem I/O, lock apenas contra
    /// `reset()` (que roda fora do hotpath).
    func process(_ buffer: AVAudioPCMBuffer) throws -> [Float] {
        try process(buffer) { span in
            Array(span)
        }
    }

    /// Converte o buffer do tap para 16 kHz mono float32 e empresta os samples
    /// diretamente do storage nativo reutilizado durante o escopo de `body`.
    /// Evita alocar um `[Float]` temporário por callback (~94 Hz).
    /// Atenção: não invoque `reset()` nem callbacks externos reentrantes dentro de `body`.
    func process<R>(
        _ buffer: AVAudioPCMBuffer,
        consuming body: (UnsafeBufferPointer<Float>) -> R
    ) throws -> R {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }

        let format = buffer.format

        // Passthrough: hardware já entrega o formato alvo.
        if format.sampleRate == targetSampleRate,
           format.channelCount == 1,
           format.commonFormat == .pcmFormatFloat32,
           let channel = buffer.floatChannelData?[0] {
            return body(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }

        guard let outputFormat else {
            throw StreamingResamplerError.converterUnavailable
        }

        if converter == nil || inputFormat != format {
            guard let newConverter = AVAudioConverter(from: format, to: outputFormat) else {
                throw StreamingResamplerError.converterUnavailable
            }
            newConverter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
            converter = newConverter
            inputFormat = format
        }

        guard let converter else {
            throw StreamingResamplerError.converterUnavailable
        }

        let ratio = targetSampleRate / format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        // O tap chama este método ~94 vezes/s a 48 kHz. Reaproveita o buffer
        // nativo sem recriar formato/storage a cada callback.
        if outputBuffer == nil || outputBuffer!.frameCapacity < capacity {
            outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity)
        }
        guard let outBuffer = outputBuffer else {
            throw StreamingResamplerError.conversionFailed
        }
        outBuffer.frameLength = 0

        // Entrega o buffer uma única vez; `.noDataNow` sinaliza streaming —
        // o conversor devolve o que tem e retém o estado do filtro para o
        // próximo callback (sem flush de fim de stream).
        var consumed = false
        var conversionError: NSError?
        let status = converter.convert(to: outBuffer, error: &conversionError) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }

        if status == .error {
            throw conversionError ?? StreamingResamplerError.conversionFailed
        }

        guard let channel = outBuffer.floatChannelData?[0] else {
            return body(UnsafeBufferPointer(start: nil, count: 0))
        }
        return body(UnsafeBufferPointer(start: channel, count: Int(outBuffer.frameLength)))
    }

    /// Descarta o estado do filtro. Chamado quando o engine é desmontado para
    /// que a próxima sessão não herde a cauda da anterior.
    func reset() {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        converter?.reset()
        converter = nil
        inputFormat = nil
        outputBuffer = nil
        _resetCount &+= 1
    }
}
