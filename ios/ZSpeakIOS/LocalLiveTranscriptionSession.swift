import Foundation

/// Atualização incremental emitida pela sessão de prévia ao vivo local.
public struct LocalLiveTranscriptionUpdate: Sendable, Equatable {
    public let text: String
    public let isConfirmed: Bool
    public let confidence: Float

    public init(text: String, isConfirmed: Bool, confidence: Float) {
        self.text = text
        self.isConfirmed = isConfirmed
        self.confidence = confidence
    }
}

/// Pipe síncrono que encaminha blocos de áudio do tap para a task de prévia ao vivo sem bloquear `AURemoteIO`.
public final class LocalLiveAudioChunkPipe: @unchecked Sendable {
    public let stream: AsyncStream<[Float]>
    private let continuation: AsyncStream<[Float]>.Continuation

    public init() {
        let pair = AsyncStream<[Float]>.makeStream()
        self.stream = pair.stream
        self.continuation = pair.continuation
    }

    public func yield(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        continuation.yield(samples)
    }

    public func finish() {
        continuation.finish()
    }
}

/// Sessão de prévia ao vivo local idêntica à do MacBook (`CumulativeLiveTranscriptionSession`):
/// mínimo 1,0 s, stride 0,75 s, padding final 200 ms e commit no ponto mais silencioso entre 8 s e 12 s.
public actor LocalLiveTranscriptionSession {
    public typealias PreviewTranscriber = @Sendable ([Float]) async throws -> String

    public static let sampleRate = 16_000
    public static let minimumPreviewSamples = sampleRate
    public static let previewStrideSamples = 12_000
    public static let trailingPaddingSamples = 3_200
    public static let commitWindowSamples = 12 * sampleRate
    public static let commitSearchStartSamples = 8 * sampleRate
    public static let commitCutWindowSamples = Int(0.240 * Double(sampleRate))

    private let transcribePreview: PreviewTranscriber
    private let onUpdate: @Sendable (LocalLiveTranscriptionUpdate) -> Void

    private var samples: [Float] = []
    private var confirmedText = ""
    private var lastRequestedSampleCount = 0
    private var lastPublishedText = ""
    private var isProcessing = false
    private var pendingPreview = false
    private var isClosed = false
    private var processingTask: Task<Void, Never>?

    public init(
        transcribePreview: @escaping PreviewTranscriber,
        onUpdate: @escaping @Sendable (LocalLiveTranscriptionUpdate) -> Void
    ) {
        self.transcribePreview = transcribePreview
        self.onUpdate = onUpdate
    }

    public func append(_ newSamples: [Float]) async {
        guard !isClosed, !newSamples.isEmpty else { return }
        samples.append(contentsOf: newSamples)
        requestPreviewIfNeeded(force: false)
    }

    public func finish() async -> String {
        await closeProcessing()
        return lastPublishedText
    }

    public func cancel() async {
        await closeProcessing()
    }

    private func closeProcessing() async {
        isClosed = true
        pendingPreview = false
        let task = processingTask
        task?.cancel()
        // Core ML pode estar dentro de uma prediction não cancelável; aguarda drenar antes do batch final usar o ANE.
        await task?.value
        processingTask = nil
        samples = []
    }

    private func requestPreviewIfNeeded(force: Bool) {
        guard !isClosed else { return }
        guard samples.count >= Self.minimumPreviewSamples else { return }

        let hasEnoughNewAudio = samples.count - lastRequestedSampleCount >= Self.previewStrideSamples
        guard force || hasEnoughNewAudio else { return }

        if isProcessing {
            pendingPreview = true
            return
        }

        isProcessing = true

        if samples.count >= Self.commitWindowSamples {
            let cut = Self.commitCutIndex(
                samples: samples,
                searchStart: Self.commitSearchStartSamples,
                windowSize: Self.commitCutWindowSamples,
                searchEnd: Self.commitWindowSamples
            )
            let commitChunk = LocalAudioSamplePadding.addingSilence(
                to: samples[0..<cut],
                trailing: Self.trailingPaddingSamples,
                minimumCount: Self.minimumPreviewSamples
            )
            samples.removeFirst(cut)
            lastRequestedSampleCount = samples.count
            pendingPreview = true
            processingTask = Task { [weak self] in
                await self?.processCommit(commitChunk)
            }
            return
        }

        lastRequestedSampleCount = samples.count
        let snapshot = Self.prepareForPreview(samples)
        processingTask = Task { [weak self] in
            await self?.processPreview(snapshot)
        }
    }

    private func processPreview(_ snapshot: [Float]) async {
        do {
            try Task.checkCancellation()
            let text = try await transcribePreview(snapshot)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !Task.isCancelled {
                publish(windowText: text)
            }
        } catch is CancellationError {
            // Cancelamento esperado ao parar gravação.
        } catch {
            // Prévia é best-effort.
        }
        completePreview()
    }

    private func processCommit(_ chunk: [Float]) async {
        do {
            try Task.checkCancellation()
            let text = try await transcribePreview(chunk)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !Task.isCancelled, !text.isEmpty {
                confirmedText = Self.joined(confirmedText, text)
            }
        } catch is CancellationError {
            // Batch final cobre o áudio completo.
        } catch {
            // Best-effort.
        }
        completePreview()
    }

    private func publish(windowText: String) {
        let text = Self.joined(confirmedText, windowText)
        guard !isClosed, !text.isEmpty, text != lastPublishedText else { return }
        lastPublishedText = text
        onUpdate(
            LocalLiveTranscriptionUpdate(
                text: text,
                isConfirmed: false,
                confidence: 1
            )
        )
    }

    private func completePreview() {
        isProcessing = false
        processingTask = nil

        guard pendingPreview, !isClosed else {
            pendingPreview = false
            return
        }

        pendingPreview = false
        requestPreviewIfNeeded(force: true)
    }

    private static func joined(_ lhs: String, _ rhs: String) -> String {
        [lhs, rhs].filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static func prepareForPreview(_ samples: [Float]) -> [Float] {
        LocalAudioSamplePadding.addingSilence(
            to: samples,
            trailing: trailingPaddingSamples,
            minimumCount: minimumPreviewSamples
        )
    }

    /// Centro da janela de menor energia RMS entre `searchStart` e `searchEnd` (240 ms) para não cortar palavra ao meio.
    public static func commitCutIndex(
        samples: [Float],
        searchStart: Int,
        windowSize: Int,
        searchEnd: Int? = nil
    ) -> Int {
        let end = max(0, min(searchEnd ?? samples.count, samples.count))
        guard end > 0 else { return 0 }
        let start = max(0, min(searchStart, end - 1))
        let window = max(1, windowSize)
        guard end - start > window else {
            return max(1, min(searchStart, end))
        }

        let hop = max(1, window / 3)
        var quietestStart = start
        var quietestEnergy = Float.greatestFiniteMagnitude
        var index = start

        while index <= end - window {
            var sum: Float = 0
            for sample in samples[index..<(index + window)] {
                sum += sample * sample
            }
            if sum < quietestEnergy {
                quietestEnergy = sum
                quietestStart = index
            }
            index += hop
        }

        return quietestStart + window / 2
    }
}
