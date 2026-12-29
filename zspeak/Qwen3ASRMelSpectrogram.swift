// Adaptado de mlx-audio-swift (MIT License, Copyright © 2026 Prince Canuma / Neywa Labs)
// para operar diretamente sobre o mlx-swift já empacotado no zspeak.

import Foundation
import MLX
import MLXFFT

/// Rotinas de espectrograma Mel (padrão Whisper/Slaney 128 bins) e fatiamento
/// de áudio em fronteiras de baixa energia usadas pelo Qwen3-ASR.
enum Qwen3ASRMelSpectrogram {
    /// Janela de Hann (`periodic: true` replica `torch.hann_window` do WhisperFeatureExtractor).
    static func hanningWindow(size: Int, periodic: Bool = true) -> MLXArray {
        guard size > 0 else { return MLXArray.zeros([0], type: Float.self) }
        if size == 1 { return MLXArray([Float(1.0)]) }

        let effectiveSize = periodic ? size + 1 : size
        let denom = Float(effectiveSize - 1)
        var window = [Float](repeating: 0, count: size)
        for n in 0..<size {
            window[n] = 0.5 * (1 - cos(2 * Float.pi * Float(n) / denom))
        }
        return MLXArray(window)
    }

    /// Banco de filtros Mel na escala Slaney com normalização Slaney (128 bins para Qwen3-ASR).
    static func slaneyMelFilters(
        sampleRate: Int = 16_000,
        nFft: Int = 400,
        nMels: Int = 128,
        fMin: Float = 0,
        fMax: Float? = nil
    ) -> MLXArray {
        let fMaxVal = fMax ?? Float(sampleRate) / 2.0
        let nFreqs = nFft / 2 + 1

        var allFreqs = [Float](repeating: 0, count: nFreqs)
        for i in 0..<nFreqs {
            allFreqs[i] = Float(i) * Float(sampleRate) / Float(nFft)
        }

        let fSp: Float = 200.0 / 3.0
        let minLogHz: Float = 1_000.0
        let minLogMel = (minLogHz - fMin) / fSp
        let logStep = log(Float(6.4)) / 27.0

        func hzToMel(_ freq: Float) -> Float {
            if freq < minLogHz {
                return (freq - fMin) / fSp
            }
            return minLogMel + log(freq / minLogHz) / logStep
        }

        func melToHz(_ mel: Float) -> Float {
            if mel < minLogMel {
                return fMin + fSp * mel
            }
            return minLogHz * exp(logStep * (mel - minLogMel))
        }

        let mMin = hzToMel(fMin)
        let mMax = hzToMel(fMaxVal)

        var mPts = [Float](repeating: 0, count: nMels + 2)
        for i in 0..<(nMels + 2) {
            mPts[i] = mMin + Float(i) * (mMax - mMin) / Float(nMels + 1)
        }
        let fPts = mPts.map(melToHz)

        var flatFilters = [Float](repeating: 0, count: nFreqs * nMels)
        for i in 0..<nFreqs {
            let freq = allFreqs[i]
            let rowBase = i * nMels
            for j in 0..<nMels {
                let low = fPts[j]
                let center = fPts[j + 1]
                let high = fPts[j + 2]
                let weight: Float
                if freq >= low && freq < center {
                    weight = (freq - low) / (center - low)
                } else if freq >= center && freq <= high {
                    weight = (high - freq) / (high - center)
                } else {
                    weight = 0
                }
                if weight != 0 {
                    let enorm = 2.0 / (high - low)
                    flatFilters[rowBase + j] = weight * enorm
                }
            }
        }

        return MLXArray(flatFilters).reshaped([nFreqs, nMels])
    }

    private static func reverseArray(_ arr: MLXArray) -> MLXArray {
        let len = arr.shape[0]
        guard len > 1 else { return arr }
        var indices = [Int32](repeating: 0, count: len)
        for i in 0..<len {
            indices[i] = Int32(len - 1 - i)
        }
        return arr[MLXArray(indices)]
    }

    /// STFT com padding por reflexão (padrão Whisper/librosa) usando `asStrided` sem cópia.
    static func stft(
        audio: MLXArray,
        window: MLXArray,
        nFft: Int = 400,
        hopLength: Int = 160
    ) -> MLXArray {
        let padding = nFft / 2
        let audioLen = audio.shape[0]

        let padded: MLXArray
        if audioLen > padding + 1 {
            let prefixSlice = audio[1..<(padding + 1)]
            let prefix = reverseArray(prefixSlice)

            let suffixStart = audioLen - padding - 1
            let suffixEnd = audioLen - 1
            let suffixSlice = audio[suffixStart..<suffixEnd]
            let suffix = reverseArray(suffixSlice)

            padded = MLX.concatenated([prefix, audio, suffix])
        } else {
            // Fallback seguro para áudios extremamente curtos (< 201 samples).
            let zeros = MLXArray.zeros([padding], type: Float.self)
            padded = MLX.concatenated([zeros, audio, zeros])
        }

        let paddedLen = padded.shape[0]
        let numFrames = max(1, 1 + (paddedLen - nFft) / hopLength)
        let framesStacked = asStrided(padded, [numFrames, nFft], strides: [hopLength, 1], offset: 0)
        let windowed = framesStacked * window
        return MLXFFT.rfft(windowed, axis: 1)
    }

    /// Calcula espectrograma log-Mel `[numFrames, nMels]` compatível com `WhisperFeatureExtractor`.
    static func computeMelSpectrogram(
        audio: MLXArray,
        sampleRate: Int = 16_000,
        nFft: Int = 400,
        hopLength: Int = 160,
        nMels: Int = 128,
        cachedWindow: MLXArray? = nil,
        cachedFilters: MLXArray? = nil
    ) -> MLXArray {
        guard audio.ndim == 1 else { return audio }

        let window = cachedWindow ?? hanningWindow(size: nFft, periodic: true)
        let freqs = stft(audio: audio, window: window, nFft: nFft, hopLength: hopLength)

        // Descarta o último frame centrado para coincidir com WhisperFeatureExtractor.
        let numFrames = freqs.dim(0)
        let kept = numFrames > 1 ? freqs[0..<(numFrames - 1)] : freqs
        let magnitudes = MLX.abs(kept).square()
        eval(magnitudes)

        let filters = cachedFilters ?? slaneyMelFilters(
            sampleRate: sampleRate,
            nFft: nFft,
            nMels: nMels
        )

        var melSpec = MLX.matmul(magnitudes, filters)
        eval(melSpec)

        melSpec = MLX.maximum(melSpec, MLXArray(Float(1e-10)))
        melSpec = MLX.log10(melSpec)
        let maxVal = melSpec.max()
        melSpec = MLX.maximum(melSpec, maxVal - MLXArray(Float(8.0)))
        melSpec = (melSpec + MLXArray(Float(4.0))) / MLXArray(Float(4.0))
        return melSpec
    }

    /// Divide áudios longos em blocos procurando o ponto de menor energia perto do limite.
    /// Retorna pares `(samplesDoBloco, offsetEmSegundos)` com padding mínimo até `minChunkDuration`.
    static func splitSamplesIntoChunks(
        _ samples: [Float],
        sampleRate: Int = 16_000,
        chunkDuration: Float = 120.0,
        minChunkDuration: Float = 1.0,
        searchExpandSec: Float = 5.0,
        minWindowMs: Float = 100.0
    ) -> [(samples: [Float], offsetSeconds: Float)] {
        let totalSamples = samples.count
        guard totalSamples > 0 else { return [] }

        let minSamples = max(1, Int(minChunkDuration * Float(sampleRate)))
        let maxChunkSamples = max(minSamples, Int(chunkDuration * Float(sampleRate)))
        let totalSec = Float(totalSamples) / Float(sampleRate)

        if totalSec <= chunkDuration {
            if totalSamples < minSamples {
                var padded = samples
                padded.append(contentsOf: repeatElement(Float(0), count: minSamples - totalSamples))
                return [(padded, 0.0)]
            }
            return [(samples, 0.0)]
        }

        let searchSamples = Int(searchExpandSec * Float(sampleRate))
        let minWindowSamples = max(1, Int(minWindowMs * Float(sampleRate) / 1000.0))

        var chunks: [([Float], Float)] = []
        var startSample = 0

        while startSample < totalSamples {
            let endSample = min(startSample + maxChunkSamples, totalSamples)
            if endSample >= totalSamples {
                var tail = Array(samples[startSample..<totalSamples])
                let offset = Float(startSample) / Float(sampleRate)
                if tail.count < minSamples {
                    tail.append(contentsOf: repeatElement(Float(0), count: minSamples - tail.count))
                }
                chunks.append((tail, offset))
                break
            }

            let searchStart = max(startSample, endSample - searchSamples)
            let searchEnd = min(totalSamples, endSample + searchSamples)
            let searchLen = searchEnd - searchStart

            var cutSample = endSample
            if searchLen > minWindowSamples {
                let energyLen = searchLen - minWindowSamples + 1
                var windowSum: Float = 0
                for i in 0..<minWindowSamples {
                    let s = samples[searchStart + i]
                    windowSum += s * s
                }
                var minEnergy = windowSum
                var minIdx = 0

                if energyLen > 1 {
                    for i in 1..<energyLen {
                        let oldVal = samples[searchStart + i - 1]
                        let newVal = samples[searchStart + i + minWindowSamples - 1]
                        windowSum += newVal * newVal - oldVal * oldVal
                        if windowSum < minEnergy {
                            minEnergy = windowSum
                            minIdx = i
                        }
                    }
                }
                cutSample = searchStart + minIdx + minWindowSamples / 2
            }

            cutSample = max(cutSample, startSample + sampleRate)
            let actualEnd = min(cutSample, totalSamples)
            var slice = Array(samples[startSample..<actualEnd])
            let offset = Float(startSample) / Float(sampleRate)
            if slice.count < minSamples {
                slice.append(contentsOf: repeatElement(Float(0), count: minSamples - slice.count))
            }
            chunks.append((slice, offset))
            startSample = actualEnd
        }

        return chunks
    }
}
