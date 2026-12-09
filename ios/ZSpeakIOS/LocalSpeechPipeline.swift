import Foundation

/// Valida PCM Float32 preservando os bits das amostras válidas.
public enum LocalAudioSampleSanitizer {
    public static func sanitize(_ samples: [Float]) -> [Float] {
        guard let firstInvalid = samples.firstIndex(where: { !$0.isFinite || $0 < -1 || $0 > 1 }) else {
            return samples
        }
        var result = samples
        for index in firstInvalid..<result.count {
            let sample = result[index]
            result[index] = sample.isFinite ? min(1, max(-1, sample)) : 0
        }
        return result
    }
}

/// Preenche silêncio e copia a fala uma única vez, preservando cada bit do sinal.
public enum LocalAudioSamplePadding {
    public static func addingSilence(
        to samples: [Float],
        leading: Int = 0,
        trailing: Int = 0,
        minimumCount: Int = 0
    ) -> [Float] {
        let leading = max(0, leading)
        let trailing = max(0, trailing)
        let count = max(minimumCount, samples.count + leading + trailing)
        guard count > samples.count else { return samples }
        return samples.withUnsafeBufferPointer { source in
            padded(source, leading: leading, count: count)
        }
    }

    public static func addingSilence(
        to samples: ArraySlice<Float>,
        leading: Int = 0,
        trailing: Int = 0,
        minimumCount: Int = 0
    ) -> [Float] {
        let leading = max(0, leading)
        let count = max(minimumCount, samples.count + leading + max(0, trailing))
        guard count > 0 else { return [] }
        return samples.withUnsafeBufferPointer { source in
            padded(source, leading: leading, count: count)
        }
    }

    private static func padded(_ source: UnsafeBufferPointer<Float>, leading: Int, count: Int) -> [Float] {
        [Float](unsafeUninitializedCapacity: count) { destination, initializedCount in
            let base = destination.baseAddress!
            base.initialize(repeating: 0, count: leading)
            if let sourceBase = source.baseAddress {
                base.advanced(by: leading).initialize(from: sourceBase, count: source.count)
            }
            let end = leading + source.count
            base.advanced(by: end).initialize(repeating: 0, count: count - end)
            initializedCount = count
        }
    }
}

public struct LocalSpeechTrimResult: Equatable, Sendable {
    public let samples: [Float]
    public let originalSampleCount: Int
    public let startSampleIndex: Int
    public let endSampleIndex: Int

    public var removedSampleCount: Int {
        max(0, originalSampleCount - samples.count)
    }

    public init(
        samples: [Float],
        originalSampleCount: Int,
        startSampleIndex: Int,
        endSampleIndex: Int
    ) {
        self.samples = samples
        self.originalSampleCount = originalSampleCount
        self.startSampleIndex = startSampleIndex
        self.endSampleIndex = endSampleIndex
    }
}

/// Remove silêncio óbvio antes de mandar áudio ao ASR local.
public enum LocalSpeechSampleTrimmer {
    public static func trimForASR(_ samples: [Float], sampleRate: Int = 16_000) -> LocalSpeechTrimResult {
        guard sampleRate > 0 else {
            return LocalSpeechTrimResult(
                samples: samples,
                originalSampleCount: samples.count,
                startSampleIndex: 0,
                endSampleIndex: samples.count
            )
        }

        let windowSize = max(1, Int(Double(sampleRate) * 0.020))
        let hopSize = max(1, Int(Double(sampleRate) * 0.010))
        let leadingPadding = Int(Double(sampleRate) * 0.120)
        let trailingPadding = Int(Double(sampleRate) * 0.180)

        guard samples.count >= windowSize else {
            return LocalSpeechTrimResult(
                samples: samples,
                originalSampleCount: samples.count,
                startSampleIndex: 0,
                endSampleIndex: samples.count
            )
        }

        let frames = rmsFrames(samples: samples, windowSize: windowSize, hopSize: hopSize)
        guard let maxRMS = frames.map(\.rms).max(), maxRMS >= 0.002 else {
            return LocalSpeechTrimResult(
                samples: [],
                originalSampleCount: samples.count,
                startSampleIndex: samples.count,
                endSampleIndex: samples.count
            )
        }

        let threshold = speechThreshold(for: frames.map(\.rms), maxRMS: maxRMS)
        guard let firstActive = firstSustainedActiveFrame(frames, threshold: threshold),
              let lastActive = lastSustainedActiveFrame(frames, threshold: threshold) else {
            return LocalSpeechTrimResult(
                samples: [],
                originalSampleCount: samples.count,
                startSampleIndex: samples.count,
                endSampleIndex: samples.count
            )
        }

        let start = max(0, frames[firstActive].startSample - leadingPadding)
        let end = min(samples.count, frames[lastActive].endSample + trailingPadding)
        guard start < end else {
            return LocalSpeechTrimResult(
                samples: [],
                originalSampleCount: samples.count,
                startSampleIndex: samples.count,
                endSampleIndex: samples.count
            )
        }

        if start == 0 && end == samples.count {
            return LocalSpeechTrimResult(
                samples: samples,
                originalSampleCount: samples.count,
                startSampleIndex: start,
                endSampleIndex: end
            )
        }

        return LocalSpeechTrimResult(
            samples: Array(samples[start..<end]),
            originalSampleCount: samples.count,
            startSampleIndex: start,
            endSampleIndex: end
        )
    }

    private struct RMSFrame {
        let startSample: Int
        let endSample: Int
        let rms: Float
    }

    private static func rmsFrames(samples: [Float], windowSize: Int, hopSize: Int) -> [RMSFrame] {
        var frames: [RMSFrame] = []
        var start = 0

        while start + windowSize <= samples.count {
            var sumOfSquares: Float = 0
            for sample in samples[start..<(start + windowSize)] {
                sumOfSquares += sample * sample
            }
            frames.append(
                RMSFrame(
                    startSample: start,
                    endSample: start + windowSize,
                    rms: sqrt(sumOfSquares / Float(windowSize))
                )
            )
            start += hopSize
        }
        return frames
    }

    private static func speechThreshold(for rmsValues: [Float], maxRMS: Float) -> Float {
        let sorted = rmsValues.sorted()
        let noiseIndex = min(sorted.count - 1, max(0, Int(Double(sorted.count) * 0.20)))
        let noiseFloor = sorted[noiseIndex]
        return min(max(0.002, noiseFloor * 3.5), maxRMS * 0.35)
    }

    private static func firstSustainedActiveFrame(_ frames: [RMSFrame], threshold: Float) -> Int? {
        for index in frames.indices {
            if activeCount(in: frames, range: index..<min(index + 3, frames.count), threshold: threshold) >= 2 {
                return index
            }
        }
        return nil
    }

    private static func lastSustainedActiveFrame(_ frames: [RMSFrame], threshold: Float) -> Int? {
        for index in frames.indices.reversed() {
            let lowerBound = max(frames.startIndex, index - 2)
            if activeCount(in: frames, range: lowerBound..<(index + 1), threshold: threshold) >= 2 {
                return index
            }
        }
        return nil
    }

    private static func activeCount(in frames: [RMSFrame], range: Range<Int>, threshold: Float) -> Int {
        var count = 0
        for index in range where frames[index].rms >= threshold {
            count += 1
        }
        return count
    }
}

/// Condicionamento determinístico de sinal antes do Parakeet Ultra no iPhone.
public enum LocalSpeechSignalConditioner {
    public static let targetRMS: Float = 0.1
    public static let maximumGain: Float = 8
    public static let peakCeiling: Float = 0.95
    public static let minimumSignalRMS: Float = 0.001
    public static let highPassCutoffHz: Float = 90
    public static let sampleRate: Float = 16_000

    public static func highPassFiltered(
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

    public static func normalizedLoudness(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty else { return samples }

        var sumOfSquares: Float = 0
        var peak: Float = 0
        for sample in samples {
            sumOfSquares += sample * sample
            peak = max(peak, abs(sample))
        }
        let rms = sqrt(sumOfSquares / Float(samples.count))
        guard rms >= minimumSignalRMS else { return samples }

        var gain = min(targetRMS / rms, maximumGain)
        if peak * gain > peakCeiling {
            gain = peakCeiling / peak
        }
        guard abs(gain - 1) > 0.01 else { return samples }

        return samples.map { max(-1, min(1, $0 * gain)) }
    }
}

/// Prepara áudio de fala (prévia e final) replicando o mesmo fluxo de fidelidade do Mac.
public enum LocalASRAudioPreparer {
    public static let sampleRate = 16_000
    public static let boundaryPaddingSeconds: Double = 0.25
    public static let plainBoundaryPaddingMaxDurationSeconds: Double = 8.0
    public static let minimumFinalSpeechSamples = 2_400
    public static let minimumPreviewSpeechSamples = 4_800

    public static func preparePreview(_ samples: [Float]) -> [Float] {
        let sanitized = LocalAudioSampleSanitizer.sanitize(samples)
        let filtered = LocalSpeechSignalConditioner.highPassFiltered(sanitized)
        return LocalAudioSamplePadding.addingSilence(
            to: filtered,
            leading: Int(boundaryPaddingSeconds * Double(sampleRate)),
            trailing: Int(boundaryPaddingSeconds * Double(sampleRate)),
            minimumCount: sampleRate
        )
    }

    public static func prepareFinal(_ samples: [Float]) -> [Float]? {
        let sanitized = LocalAudioSampleSanitizer.sanitize(samples)
        guard !sanitized.isEmpty else { return nil }

        let filtered = LocalSpeechSignalConditioner.highPassFiltered(sanitized)
        let trimmed = LocalSpeechSampleTrimmer.trimForASR(filtered, sampleRate: sampleRate)
        let conditioned = LocalSpeechSignalConditioner.normalizedLoudness(trimmed.samples)

        guard conditioned.count >= minimumFinalSpeechSamples else {
            return nil
        }

        let shouldPadBoundaries = Double(conditioned.count) / Double(sampleRate) <= plainBoundaryPaddingMaxDurationSeconds
        let boundarySamples = shouldPadBoundaries ? Int(boundaryPaddingSeconds * Double(sampleRate)) : 0
        return LocalAudioSamplePadding.addingSilence(
            to: conditioned,
            leading: boundarySamples,
            trailing: boundarySamples,
            minimumCount: sampleRate
        )
    }
}
