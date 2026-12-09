import Foundation

/// Condicionamento do sinal de fala antes do ASR.
///
/// Duas etapas, ambas baratas e determinísticas:
/// 1. High-pass 1ª ordem em ~90 Hz — remove rumble/vibração de mesa que não é
///    voz mas contamina o VAD e o modelo (aplicado ANTES do trim).
/// 2. Normalização de loudness — leva o RMS da fala aparada a um alvo
///    saudável (~-20 dBFS): gravação com mic distante ou ganho baixo chega ao
///    Parakeet no mesmo nível de uma gravação bem captada (aplicada DEPOIS do
///    trim, para o RMS não ser diluído pelo silêncio do pre-roll).
///
/// Desligável sem rebuild: `defaults write com.zspeak.app signalConditioningEnabled -bool NO`.
enum SpeechSignalConditioner {
    static let defaultsEnabledKey = "signalConditioningEnabled"

    /// RMS alvo (~-20 dBFS em escala linear).
    static let targetRMS: Float = 0.1
    /// Ganho máximo — evita amplificar ruído de fundo em gravações quase mudas.
    static let maximumGain: Float = 8
    /// Teto de pico pós-ganho — o ganho nunca introduz clipping digital.
    static let peakCeiling: Float = 0.95
    /// Limiar de entrada do soft-clipping (`tanh`) acima do qual transientes
    /// isolados são comprimidos suavemente até `peakCeiling` (0.95).
    static let softClipThreshold: Float = 0.90
    /// Percentil usado pelo limitador de ganho para impedir que 1 clique de
    /// teclado ou plosiva isolada anule a amplificação da fala baixa.
    static let limiterPercentile: Double = 0.99
    /// RMS mínimo para considerar que há sinal; abaixo é silêncio e passa intacto.
    static let minimumSignalRMS: Float = 0.001
    /// Corte do high-pass em Hz — fala útil vive acima disso.
    static let highPassCutoffHz: Float = 90
    static let sampleRate: Float = 16_000

    /// Toggle em UserDefaults — ligado por default.
    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: defaultsEnabledKey) != nil else { return true }
        return defaults.bool(forKey: defaultsEnabledKey)
    }

    /// Etapa 1 (pré-VAD), respeitando o toggle.
    static func highPassIfEnabled(_ samples: [Float], defaults: UserDefaults = .standard) -> [Float] {
        guard isEnabled(defaults: defaults) else { return samples }
        return highPassFiltered(samples)
    }

    /// Etapa 2 (pós-trim), respeitando o toggle. Preserva os metadados do trim.
    static func normalizingLoudnessIfEnabled(
        _ result: SpeechTrimResult,
        defaults: UserDefaults = .standard
    ) -> SpeechTrimResult {
        guard isEnabled(defaults: defaults) else { return result }
        let normalized = normalizedLoudness(result.samples)
        return SpeechTrimResult(
            samples: normalized,
            originalSampleCount: result.originalSampleCount,
            startSampleIndex: result.startSampleIndex,
            endSampleIndex: result.endSampleIndex
        )
    }

    /// Condicionamento completo (high-pass + loudness) respeitando o toggle.
    /// Usado por transcrição de arquivos e prévia ao vivo.
    static func conditionAudioIfEnabled(
        _ samples: [Float],
        defaults: UserDefaults = .standard
    ) -> [Float] {
        guard isEnabled(defaults: defaults), !samples.isEmpty else { return samples }
        return normalizedLoudness(highPassFiltered(samples))
    }

    /// High-pass de 1ª ordem (6 dB/oitava). Suficiente para rumble sem alterar
    /// o timbre da voz — filtros agressivos podem prejudicar o ASR.
    static func highPassFiltered(
        _ samples: [Float],
        cutoffHz: Float = highPassCutoffHz,
        sampleRate: Float = sampleRate
    ) -> [Float] {
        guard samples.count > 1, cutoffHz > 0, sampleRate > 0 else { return samples }

        let rc = 1 / (2 * Float.pi * cutoffHz)
        let dt = 1 / sampleRate
        let alpha = rc / (rc + dt)

        var result = [Float](repeating: 0, count: samples.count)
        result[0] = samples[0]
        for index in 1..<samples.count {
            result[index] = alpha * (result[index - 1] + samples[index] - samples[index - 1])
        }
        return result
    }

    /// Soft-clipping suave (C¹-contínuo) baseado em `tanh` acima de `threshold` (0.90)
    /// convergindo assintoticamente para `ceiling` (0.95). Abaixo de `threshold`,
    /// a resposta é perfeitamente linear (zero distorção na fala normal).
    static func softClip(
        _ sample: Float,
        threshold: Float = softClipThreshold,
        ceiling: Float = peakCeiling
    ) -> Float {
        let magnitude = abs(sample)
        guard magnitude > threshold else { return sample }
        let headroom = max(0.001, ceiling - threshold)
        let compressed = threshold + headroom * tanh((magnitude - threshold) / headroom)
        return sample < 0 ? -compressed : compressed
    }

    /// Calcula o percentil de magnitude (`|amostra|`) em O(N) via histograma fino
    /// sobre `[0, 1]`, sem alocar nem ordenar todo o buffer de áudio.
    static func percentileMagnitude(
        _ samples: [Float],
        percentile: Double = limiterPercentile
    ) -> Float {
        guard !samples.isEmpty else { return 0 }
        let clampedP = min(1.0, max(0.0, percentile))
        let binCount = 4096
        var histogram = [Int](repeating: 0, count: binCount + 1)
        var overflowValues: [Float] = []

        for sample in samples {
            let mag = abs(sample)
            guard mag.isFinite else { continue }
            if mag >= 1.0 {
                histogram[binCount] += 1
                overflowValues.append(mag)
            } else {
                let bin = min(binCount - 1, Int(mag * Float(binCount)))
                histogram[bin] += 1
            }
        }

        let targetRank = Int(Double(samples.count - 1) * clampedP)
        var cumulative = 0
        for bin in 0..<binCount {
            cumulative += histogram[bin]
            if cumulative > targetRank {
                return (Float(bin) + 0.5) / Float(binCount)
            }
        }

        if !overflowValues.isEmpty {
            overflowValues.sort()
            let overflowRank = min(overflowValues.count - 1, max(0, targetRank - cumulative))
            return overflowValues[overflowRank]
        }
        return 1.0
    }

    /// Normalização de loudness com limitador no percentil 99 + soft-clipping (`tanh`)
    /// acima de `0.90`: um clique de teclado ou plosiva isolada não impede de amplificar
    /// fala baixa, e nenhum transiente sofre clipping digital acima de `peakCeiling`.
    static func normalizedLoudness(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty else { return samples }

        var sumOfSquares: Float = 0
        var peak: Float = 0
        for sample in samples {
            sumOfSquares += sample * sample
            peak = max(peak, abs(sample))
        }
        let rms = sqrt(sumOfSquares / Float(samples.count))
        guard rms >= minimumSignalRMS else { return samples }

        let p99 = percentileMagnitude(samples, percentile: limiterPercentile)
        var gain = min(targetRMS / rms, maximumGain)
        if p99 > 0, p99 * gain > softClipThreshold {
            gain = softClipThreshold / p99
        }
        guard abs(gain - 1) > 0.01 || peak > peakCeiling else { return samples }

        return samples.map { softClip($0 * gain) }
    }
}
