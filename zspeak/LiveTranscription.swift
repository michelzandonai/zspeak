import Accelerate
import Foundation

struct LiveTranscriptionUpdate: Sendable, Equatable {
    let text: String
    let isConfirmed: Bool
    let confidence: Float
}

protocol LiveTranscriptionSession: Sendable {
    func append(_ samples: [Float]) async
    func finish() async throws -> String
    func cancel() async
    /// Encerra a sessão cancelando o backlog pendente imediatamente e aguardando
    /// apenas a inferência CoreML em voo antes de retornar, evitando concorrência
    /// nos mesmos `MLModel`s quando o batch final iniciar.
    func cancelImmediately() async
}

extension LiveTranscriptionSession {
    func cancelImmediately() async {
        await cancel()
    }
}

actor CumulativeLiveTranscriptionSession: LiveTranscriptionSession {
    typealias PreviewTranscriber = @Sendable ([Float]) async throws -> String

    private static let sampleRate = 16_000
    private static let minimumPreviewSamples = sampleRate
    private static let previewStrideSamples = 12_000
    /// Silêncio curto à esquerda (100 ms) para evitar corte do primeiro fonema no preview.
    static let leadingPaddingSamples = 1_600
    /// Silêncio curto à direita (200 ms) para estabilidade de borda do encoder.
    static let trailingPaddingSamples = 3_200
    /// Janela máxima re-transcrita por preview. Acima disso, o trecho mais
    /// antigo é "commitado" (transcrito uma última vez e congelado como texto
    /// confirmado) e sai da janela. Sem o commit, cada preview re-transcrevia
    /// a sessão INTEIRA desde t=0 — custo quadrático que, em ditados longos,
    /// fazia o preview atrasar segundos e competir com o batch final no ANE.
    private static let commitWindowSamples = 12 * sampleRate
    /// Início da região onde procuramos o ponto de corte (mais silencioso).
    private static let commitSearchStartSamples = 8 * sampleRate
    /// Tamanho da janela de energia usada para achar o corte (240 ms).
    private static let commitCutWindowSamples = Int(0.240 * Double(sampleRate))

    private let transcribePreview: PreviewTranscriber
    private let onUpdate: @Sendable (LiveTranscriptionUpdate) -> Void
    private let conditionAudio: Bool

    /// Janela corrente de áudio (o prefixo já commitado é descartado).
    private var samples: [Float] = []
    /// Buffers reutilizáveis para evitar realocações repetidas a cada prévia/commit.
    private var reusableWorkBuffer: [Float] = []
    private var reusablePaddedBuffer: [Float] = []
    /// Texto dos trechos já commitados — prefixo estável do preview.
    private var confirmedText = ""
    private var lastRequestedSampleCount = 0
    private var lastPublishedText = ""
    private var isProcessing = false
    private var pendingPreview = false
    private var isClosed = false
    private var processingTask: Task<Void, Never>?

    init(
        transcribePreview: @escaping PreviewTranscriber,
        onUpdate: @escaping @Sendable (LiveTranscriptionUpdate) -> Void,
        conditionAudio: Bool = true
    ) {
        self.transcribePreview = transcribePreview
        self.onUpdate = onUpdate
        self.conditionAudio = conditionAudio
    }

    func append(_ newSamples: [Float]) async {
        guard !isClosed, !newSamples.isEmpty else { return }
        samples.append(contentsOf: newSamples)
        requestPreviewIfNeeded(force: false)
    }

    func finish() async throws -> String {
        await closeProcessing(waitForInFlight: true)
        return lastPublishedText
    }

    func cancel() async {
        await closeProcessing(waitForInFlight: true)
    }

    /// Encerra a sessão cancelando o backlog pendente imediatamente e aguarda a
    /// predição CoreML em voo terminar para não concorrer com o ASR final no ANE/GPU.
    func cancelImmediately() async {
        await closeProcessing(waitForInFlight: true)
    }

    private func closeProcessing(waitForInFlight: Bool) async {
        isClosed = true
        pendingPreview = false
        let task = processingTask
        task?.cancel()
        if waitForInFlight {
            // CoreML pode estar dentro de uma prediction não cancelável. Espera
            // esse trabalho terminar antes do batch final usar o mesmo ANE.
            await task?.value
        }
        processingTask = nil
        samples = []
        reusableWorkBuffer = []
        reusablePaddedBuffer = []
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

        // Janela estourou: commita o trecho mais antigo (até o ponto mais
        // silencioso, para não cortar palavra ao meio) e o remove da janela.
        // O preview seguinte cobre o restante via `pendingPreview`.
        if samples.count >= Self.commitWindowSamples {
            let cut = Self.commitCutIndex(
                samples: samples,
                searchStart: Self.commitSearchStartSamples,
                windowSize: Self.commitCutWindowSamples,
                searchEnd: Self.commitWindowSamples
            )
            let commitChunk = takePreparedBuffer(from: samples[0..<cut])
            samples.removeFirst(cut)
            lastRequestedSampleCount = samples.count
            pendingPreview = true
            processingTask = Task { [weak self] in
                await self?.processCommit(commitChunk)
            }
            return
        }

        lastRequestedSampleCount = samples.count
        // Reutiliza buffer único padded e devolve após a inferência (COW protege leitores externos).
        let snapshot = takePreparedBuffer(from: samples[...])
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
            // Cancelamento esperado ao parar a gravação; o batch final assume.
        } catch {
            // Preview ao vivo é best-effort. A transcrição final continua intacta.
        }

        reclaimPreviewBuffer(snapshot)
        completePreview()
    }

    /// Transcreve o trecho que saiu da janela e o congela em `confirmedText`.
    private func processCommit(_ chunk: [Float]) async {
        do {
            try Task.checkCancellation()
            let text = try await transcribePreview(chunk)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !Task.isCancelled, !text.isEmpty {
                // Só acumula — publicar aqui encolheria o texto na tela (a
                // janela corrente sumiria até o próximo preview), causando o
                // efeito "apaga tudo e reescreve" no overlay. O preview
                // pendente publica confirmado + janela de uma vez.
                confirmedText = Self.joined(confirmedText, text)
            }
        } catch is CancellationError {
            // Sem problema: o batch final cobre o áudio completo.
        } catch {
            // Best-effort — o trecho some do preview mas não da transcrição final.
        }

        reclaimPreviewBuffer(chunk)
        completePreview()
    }

    private func publish(windowText: String) {
        let text = Self.joined(confirmedText, windowText)
        guard !isClosed, !text.isEmpty, text != lastPublishedText else { return }
        lastPublishedText = text
        onUpdate(LiveTranscriptionUpdate(
            text: text,
            isConfirmed: false,
            confidence: 1
        ))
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

    private func takePreparedBuffer(from slice: ArraySlice<Float>) -> [Float] {
        var destination: [Float] = []
        swap(&destination, &reusablePaddedBuffer)

        if conditionAudio {
            reusableWorkBuffer.removeAll(keepingCapacity: true)
            reusableWorkBuffer.append(contentsOf: slice)
            SpeechSignalConditioner.conditionAudioInPlaceIfEnabled(&reusableWorkBuffer)
            Self.writePadded(
                from: reusableWorkBuffer[...],
                into: &destination,
                leading: Self.leadingPaddingSamples,
                trailing: Self.trailingPaddingSamples,
                minimumCount: Self.minimumPreviewSamples
            )
        } else {
            Self.writePadded(
                from: slice,
                into: &destination,
                leading: 0,
                trailing: Self.trailingPaddingSamples,
                minimumCount: Self.minimumPreviewSamples
            )
        }
        return destination
    }

    private func reclaimPreviewBuffer(_ buffer: [Float]) {
        guard !isClosed else { return }
        reusablePaddedBuffer = buffer
    }

    private static func writePadded(
        from source: ArraySlice<Float>,
        into destination: inout [Float],
        leading: Int,
        trailing: Int,
        minimumCount: Int
    ) {
        let safeLeading = max(0, leading)
        let safeTrailing = max(0, trailing)
        let count = max(minimumCount, source.count + safeLeading + safeTrailing)
        destination.removeAll(keepingCapacity: true)
        destination.reserveCapacity(count)
        if safeLeading > 0 {
            destination.append(contentsOf: repeatElement(Float(0), count: safeLeading))
        }
        destination.append(contentsOf: source)
        let trailingZeros = count - destination.count
        if trailingZeros > 0 {
            destination.append(contentsOf: repeatElement(Float(0), count: trailingZeros))
        }
    }

    /// Encontra o índice de corte para o commit: o centro da janela de menor
    /// energia RMS entre `searchStart` e `searchEnd`. Cortar no trecho
    /// mais silencioso minimiza a chance de dividir uma palavra entre o texto
    /// confirmado e a janela seguinte. O limite evita que áudio acumulado
    /// durante uma inferência lenta transforme o commit em outra inferência
    /// de toda a sessão; o restante continua na fila, sem descartar amostras.
    static func commitCutIndex(
        samples: [Float], searchStart: Int, windowSize: Int, searchEnd: Int? = nil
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

        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            while index <= end - window {
                var sum: Float = 0
                vDSP_svesq(base.advanced(by: index), 1, &sum, vDSP_Length(window))
                if sum < quietestEnergy {
                    quietestEnergy = sum
                    quietestStart = index
                }
                index += hop
            }
        }

        return quietestStart + window / 2
    }
}

// Nota: a implementação alternativa `FluidLiveTranscriptionSession` (baseada no
// StreamingAsrManager do FluidAudio) foi removida por nunca ter sido adotada —
// o caminho em produção é o CumulativeLiveTranscriptionSession acima. Histórico
// completo no git, caso a abordagem de streaming nativo volte à mesa.
