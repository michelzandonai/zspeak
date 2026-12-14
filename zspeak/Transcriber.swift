import CoreML
import Foundation
import FluidAudio
import os

/// Reconhecimento local com Parakeet Ultra via FluidAudio e Core ML.
actor Transcriber {
    static let modelName = "Parakeet Ultra"
    /// Duração a partir da qual arquivos usam o caminho long-form (`dualDecodeArbitration` + `transcribeDiskBacked`).
    static let longAudioThresholdSeconds: Double = 30.0
    /// No macOS (Apple Silicon desktop), o encoder Conformer em `.cpuAndGPU` é
    /// ~24% mais rápido e neutro em WER segundo o benchmark do FluidAudio 0.18.3.
    #if os(macOS)
    static let preferredEncoderComputeUnits: MLComputeUnits = .cpuAndGPU
    #else
    static let preferredEncoderComputeUnits: MLComputeUnits = .cpuAndNeuralEngine
    #endif

    private static let logger = Logger(subsystem: "com.zspeak", category: "Transcriber")

    private struct PreparedVocabulary {
        let signature: Data
        let session: VocabularyBoostingSession
    }

    private var asrManager: AsrManager?
    /// Instância dedicada para prévia ao vivo — reutilizada entre gravações
    /// para evitar recriar `AsrManager` e re-aquecer `sharedMLArrayCache` a cada ditado.
    private var previewAsrManager: AsrManager?
    /// Instância dedicada para arquivos longos (`> 30s`) com `dualDecodeArbitration: true`.
    private var longFormAsrManager: AsrManager?
    private var asrModels: AsrModels?
    private var ctcModels: CtcModels?
    private var ctcLoadTask: Task<CtcModels, Error>?
    private var vocabularySessions: [VocabularyEntryContext: PreparedVocabulary] = [:]
    private var vocabularyRevision = 0
    var isReady: Bool { asrManager != nil }

    /// Cache exclusivo do zspeak. Cada modelo tem seu próprio subdiretório.
    private static let modelsDirectory: URL = {
        SafePath.firstURL(for: .applicationSupportDirectory)
            .appendingPathComponent("zspeak", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
    }()

    private static let ctcModelsDirectory = modelsDirectory
        .appendingPathComponent(Repo.parakeetCtc110m.folderName, isDirectory: true)

    func initialize() async throws {
        guard asrManager == nil else { return }

        let models = try await AsrModels.downloadAndLoad(
            to: Self.modelsDirectory.appendingPathComponent(Repo.parakeetUltra.folderName, isDirectory: true),
            version: .ultra,
            encoderComputeUnits: Self.preferredEncoderComputeUnits
        )
        // Carregar os pesos não executa o grafo Core ML. Faz a primeira predição
        // antes de anunciar o modelo pronto, com a mesma janela da primeira prévia.
        // A entrada é silêncio sintético e o decoder é descartado ao fim da chamada.
        let previewManager = AsrManager(config: .default, models: models)
        let warmupStarted = ContinuousClock.now
        let warmupSamples = 16_000 + CumulativeLiveTranscriptionSession.leadingPaddingSamples
            + CumulativeLiveTranscriptionSession.trailingPaddingSamples
        _ = try await Self.decode([Float](repeating: 0, count: warmupSamples), using: previewManager)
        try Task.checkCancellation()
        Self.logger.info("Prévia preparada em \(String(describing: warmupStarted.duration(to: .now)), privacy: .public)")
        asrManager = AsrManager(config: .default, models: models)
        previewAsrManager = previewManager
        longFormAsrManager = AsrManager(
            config: ASRConfig(dualDecodeArbitration: true),
            models: models
        )
        asrModels = models
        Self.logger.info("Modelo ASR pronto: \(Self.modelName, privacy: .public) (encoder=.cpuAndGPU)")
    }

    /// Prepara o vocabulário fora da gravação e preserva o contexto por destino.
    /// O perfil de desenvolvimento inclui as entradas globais.
    func configureVocabulary(
        global: CustomVocabularyContext?, development: CustomVocabularyContext?
    ) async throws {
        guard asrManager != nil else { throw TranscriberError.notInitialized }

        vocabularyRevision += 1
        let revision = vocabularyRevision
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var pending: [(scope: VocabularyEntryContext, context: CustomVocabularyContext, signature: Data)] = []
        var ready: [VocabularyEntryContext: PreparedVocabulary] = [:]

        let scopes: [(VocabularyEntryContext, CustomVocabularyContext?)] = [
            (.global, global), (.dev, development)
        ]
        for (scope, context) in scopes {
            guard let context, !context.terms.isEmpty else { continue }
            // Os parâmetros ficam no perfil central. A assinatura inclui os termos
            // na ordem original, com pesos, aliases, minSimilarity e tokens.
            let signature = try encoder.encode(context.terms)
            if let cached = vocabularySessions[scope], cached.signature == signature {
                ready[scope] = cached
            } else {
                pending.append((scope, context, signature))
            }
        }

        // Mudanças removem o contexto obsoleto antes de qualquer suspensão.
        // Se o CTC falhar, a transcrição continua com os aliases no pós-processamento.
        vocabularySessions = ready
        guard !pending.isEmpty else { return }
        let ctc = try await loadCtcModelsIfNeeded()
        for item in pending {
            guard revision == vocabularyRevision else { return }
            if let identical = ready.values.first(where: { $0.signature == item.signature }) {
                ready[item.scope] = identical
                continue
            }
            let session = try await VocabularyBoostingSession(
                vocabulary: item.context,
                ctcModels: ctc,
                config: VocabularyBiasingProfile.rescorerConfig,
                thresholds: VocabularyBiasingProfile.thresholds
            )
            ready[item.scope] = PreparedVocabulary(signature: item.signature, session: session)
        }
        guard revision == vocabularyRevision else { return }
        vocabularySessions = ready
    }

    func transcribe(_ samples: [Float]) async throws -> String {
        try await transcribe(samples, vocabularyScope: .global)
    }

    func transcribe(_ samples: [Float], vocabularyScope: VocabularyEntryContext) async throws -> String {
        guard let manager = asrManager else { throw TranscriberError.notInitialized }

        let result = try await Self.decode(samples, using: manager)
        return await applyCTCRescoringIfEligible(
            result: result,
            samples: samples,
            vocabularyScope: vocabularyScope
        )
    }

    /// Transcrição de arquivos longos em memória usando `dualDecodeArbitration: true`
    /// e acompanhamento de progresso via `AsrManager.transcriptionProgressStream`.
    func transcribeLongForm(
        _ samples: [Float],
        vocabularyScope: VocabularyEntryContext = .dev,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> String {
        guard let manager = resolvedLongFormManager() else { throw TranscriberError.notInitialized }

        let progressTask = await startProgressForwarding(for: manager, onProgress: onProgress)
        defer { progressTask?.cancel() }

        let result = try await Self.decode(samples, using: manager)
        progressTask?.cancel()
        onProgress?(1.0)
        return await applyCTCRescoringIfEligible(
            result: result,
            samples: samples,
            vocabularyScope: vocabularyScope
        )
    }

    /// Transcrição disk-backed para arquivos longos (`> 30s`) mantendo uso constante
    /// de memória, com `dualDecodeArbitration: true` e progresso real via
    /// `AsrManager.transcriptionProgressStream`.
    ///
    /// Nota: o modo disk-backed não mantém `[Float]` em RAM para o rescorer CTC;
    /// o vocabulário em arquivos longos é aplicado pelo pós-processamento determinístico
    /// em `FileTranscriptionCoordinator`. `vocabularyScope` é preservado na assinatura
    /// para simetria de API e futura compatibilidade com CTC em streaming.
    func transcribeFileDiskBacked(
        url: URL,
        vocabularyScope: VocabularyEntryContext = .dev,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> String {
        _ = vocabularyScope
        guard let manager = resolvedLongFormManager() else { throw TranscriberError.notInitialized }

        let progressTask = await startProgressForwarding(for: manager, onProgress: onProgress)
        defer { progressTask?.cancel() }

        var decoder = try TdtDecoderState(decoderLayers: await manager.decoderLayerCount)
        let result = try await manager.transcribeDiskBacked(url, decoderState: &decoder)
        progressTask?.cancel()
        onProgress?(1.0)
        return result.text
    }

    /// Prévia ao vivo sem rescoring CTC para manter latência mínima durante a fala.
    func transcribePreview(_ samples: [Float]) async throws -> String {
        guard let manager = resolvedPreviewManager() else { throw TranscriberError.notInitialized }
        return try await Self.decode(samples, using: manager).text
    }

    func startLiveTranscription(
        onUpdate: @escaping @Sendable (LiveTranscriptionUpdate) -> Void
    ) async throws -> any LiveTranscriptionSession {
        guard let manager = resolvedPreviewManager() else { throw TranscriberError.notInitialized }

        // Reutiliza o mesmo `AsrManager` entre gravações (evita re-prewarm a cada ditado).
        // Cada prévia reprocessa a janela ativa; o CTC roda uma vez no resultado final.
        return CumulativeLiveTranscriptionSession(
            transcribePreview: { samples in
                try await Self.decode(samples, using: manager).text
            },
            onUpdate: onUpdate
        )
    }

    enum TranscriberError: LocalizedError {
        case notInitialized

        var errorDescription: String? {
            "Modelo de transcrição não foi inicializado"
        }
    }

    // MARK: - Rescoring CTC com guarda PT-BR

    private func applyCTCRescoringIfEligible(
        result: ASRResult,
        samples: [Float],
        vocabularyScope: VocabularyEntryContext
    ) async -> String {
        let timings = result.tokenTimings ?? []
        guard let vocabulary = vocabularySessions[vocabularyScope]?.session, !timings.isEmpty else {
            return result.text
        }

        // Remove spans com acentos PT-BR ou stopwords PT-BR antes de checar candidatos:
        // evita disparar inferência CTC quando a única semelhança era português comum.
        let eligibleTimings = Self.filterTokenTimingsForEnglishCTC(timings)
        guard !eligibleTimings.isEmpty,
              vocabulary.hasCTCRescoringCandidates(text: result.text, tokenTimings: eligibleTimings)
        else { return result.text }

        guard let rescored = await vocabulary.rescore(
            text: result.text,
            tokenTimings: timings,
            audioSamples: samples
        ) else {
            return result.text
        }

        let resolution = Self.resolveCTCRescoring(
            originalText: result.text,
            rescoredText: rescored.text,
            replacements: rescored.replacements
        )
        if !resolution.accepted.isEmpty || !resolution.blocked.isEmpty {
            Self.logger.info(
                "CTC: \(resolution.accepted.count, privacy: .public) substituições aplicadas, \(resolution.blocked.count, privacy: .public) bloqueadas pela guarda PT-BR."
            )
        }
        return resolution.text
    }

    struct CTCRescoringResolution: Sendable {
        let text: String
        let accepted: [VocabularyRescorer.RescoringResult]
        let blocked: [VocabularyRescorer.RescoringResult]
    }

    /// Filtra `TokenTiming` agrupados por palavra (marcador SentencePiece `▁` ou espaço)
    /// descartando palavras com acentos PT-BR ou stopwords/palavras comuns protegidas em PT-BR.
    nonisolated static func filterTokenTimingsForEnglishCTC(_ tokenTimings: [TokenTiming]) -> [TokenTiming] {
        guard !tokenTimings.isEmpty else { return [] }

        var groups: [[TokenTiming]] = []
        var current: [TokenTiming] = []
        for timing in tokenTimings {
            let token = timing.token
            if token.isEmpty || token == "<blank>" || token == "<pad>" { continue }
            let startsWord = token.hasPrefix("▁") || token.hasPrefix(" ") || current.isEmpty
            if startsWord, !current.isEmpty {
                groups.append(current)
                current = []
            }
            current.append(timing)
        }
        if !current.isEmpty {
            groups.append(current)
        }

        var filtered: [TokenTiming] = []
        filtered.reserveCapacity(tokenTimings.count)
        for group in groups {
            let word = group
                .map { $0.token.replacingOccurrences(of: "▁", with: "") }
                .joined()
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !PTBRVocabularyGuard.shouldExcludeSpanFromEnglishCTC(word) {
                filtered.append(contentsOf: group)
            }
        }
        return filtered
    }

    /// Reconcilia o resultado do CTC bloqueando substituições sobre palavras
    /// protegidas em PT-BR (acentos ou stopwords/palavras comuns) e preservando
    /// as substituições legítimas.
    nonisolated static func resolveCTCRescoring(
        originalText: String,
        rescoredText: String,
        replacements: [VocabularyRescorer.RescoringResult]
    ) -> CTCRescoringResolution {
        let applied = replacements.filter { $0.shouldReplace && $0.replacementWord != nil }
        guard !applied.isEmpty else {
            return CTCRescoringResolution(text: originalText, accepted: [], blocked: [])
        }

        var accepted: [VocabularyRescorer.RescoringResult] = []
        var blocked: [VocabularyRescorer.RescoringResult] = []
        for item in applied {
            if PTBRVocabularyGuard.shouldExcludeSpanFromEnglishCTC(item.originalWord) {
                blocked.append(item)
            } else {
                accepted.append(item)
            }
        }

        if blocked.isEmpty {
            return CTCRescoringResolution(text: rescoredText, accepted: accepted, blocked: [])
        }
        if accepted.isEmpty {
            return CTCRescoringResolution(text: originalText, accepted: [], blocked: blocked)
        }

        // Caso misto: aplica apenas as substituições aceitas sobre o texto original.
        var reconstructed = originalText
        for item in accepted {
            guard let replacement = item.replacementWord, !item.originalWord.isEmpty else { continue }
            let escaped = NSRegularExpression.escapedPattern(for: item.originalWord)
            let pattern = "(?<![\\p{L}\\p{N}\\p{M}])\(escaped)(?![\\p{L}\\p{N}\\p{M}])"
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
               let match = regex.firstMatch(in: reconstructed, range: NSRange(reconstructed.startIndex..., in: reconstructed)),
               let range = Range(match.range, in: reconstructed) {
                reconstructed.replaceSubrange(range, with: replacement)
            }
        }
        return CTCRescoringResolution(text: reconstructed, accepted: accepted, blocked: blocked)
    }

    // MARK: - Helpers internos

    private func resolvedPreviewManager() -> AsrManager? {
        if let previewAsrManager { return previewAsrManager }
        if let asrModels {
            let manager = AsrManager(config: .default, models: asrModels)
            previewAsrManager = manager
            return manager
        }
        return asrManager
    }

    private func resolvedLongFormManager() -> AsrManager? {
        if let longFormAsrManager { return longFormAsrManager }
        if let asrModels {
            let manager = AsrManager(config: ASRConfig(dualDecodeArbitration: true), models: asrModels)
            longFormAsrManager = manager
            return manager
        }
        return asrManager
    }

    private func startProgressForwarding(
        for manager: AsrManager,
        onProgress: (@Sendable (Double) -> Void)?
    ) async -> Task<Void, Never>? {
        guard let onProgress else { return nil }
        let stream = await manager.transcriptionProgressStream
        return Task.detached {
            do {
                for try await value in stream {
                    guard !Task.isCancelled else { break }
                    onProgress(min(1.0, max(0.0, value)))
                }
            } catch {
                // O erro da transcrição é propagado pelo método principal.
            }
        }
    }

    private static func decode(_ samples: [Float], using manager: AsrManager) async throws -> ASRResult {
        var decoder = try TdtDecoderState(decoderLayers: await manager.decoderLayerCount)
        return try await manager.transcribe(samples, decoderState: &decoder)
    }

    private func loadCtcModelsIfNeeded() async throws -> CtcModels {
        if let ctcModels { return ctcModels }
        if let ctcLoadTask { return try await ctcLoadTask.value }

        let task = Task {
            try await CtcModels.downloadAndLoad(to: Self.ctcModelsDirectory, variant: .ctc110m)
        }
        ctcLoadTask = task
        defer { ctcLoadTask = nil }

        let models = try await task.value
        ctcModels = models
        return models
    }
}
