import CoreML
import Foundation
import FluidAudio
import os

/// Reconhecimento local no macOS: Parakeet Ultra (Core ML / ANE via FluidAudio)
/// e Qwen3-ASR 1.7B opcional (MLX Swift / Metal GPU com vocabulário por contexto).
actor Transcriber {
    static let modelName = ASRModelOption.parakeetUltra.displayName
    /// Duração a partir da qual arquivos usam o caminho long-form (`dualDecodeArbitration` + `transcribeDiskBacked`).
    static let longAudioThresholdSeconds: Double = 30.0
    /// Chave em UserDefaults para sobrescrever as compute units do encoder do
    /// Parakeet Ultra sem rebuild (`all`, `ane`, `gpu`).
    static let encoderComputeUnitsDefaultsKey = "asrEncoderComputeUnits"
    /// No macOS, `.all` permite ao Core ML combinar Neural Engine, GPU e CPU
    /// conforme a geração de Apple Silicon. Em Apple M3 Pro com Parakeet Ultra
    /// (int8), forçar `.cpuAndGPU` elevou cada janela para ~425 ms vs. 51–99 ms
    /// em `.all` (e 80–106 ms em `.cpuAndNeuralEngine`), com texto idêntico.
    #if os(macOS)
    static let preferredEncoderComputeUnits: MLComputeUnits = .all
    #else
    static let preferredEncoderComputeUnits: MLComputeUnits = .cpuAndNeuralEngine
    #endif

    nonisolated static func resolvedEncoderComputeUnits(
        defaults: UserDefaults = .standard
    ) -> MLComputeUnits {
        let raw = defaults.string(forKey: encoderComputeUnitsDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        switch raw {
        case "all", "auto":
            return .all
        case "ane", "cpuandneuralengine":
            return .cpuAndNeuralEngine
        case "gpu", "cpuandgpu":
            return .cpuAndGPU
        default:
            return preferredEncoderComputeUnits
        }
    }

    nonisolated static func describeComputeUnits(_ units: MLComputeUnits) -> String {
        switch units {
        case .all: return ".all"
        case .cpuAndNeuralEngine: return ".cpuAndNeuralEngine"
        case .cpuAndGPU: return ".cpuAndGPU"
        case .cpuOnly: return ".cpuOnly"
        @unknown default: return "unknown(\(units.rawValue))"
        }
    }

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
    /// Serializa o uso dos `MLModel`s compartilhados entre preview, batch e long-form,
    /// priorizando requisições finais sobre prévias enfileiradas.
    private let modelGate = ModelExecutionGate()
    private var asrModels: AsrModels?
    private var ctcModels: CtcModels?
    private var ctcLoadTask: Task<CtcModels, Error>?
    private var vocabularySessions: [VocabularyEntryContext: PreparedVocabulary] = [:]
    private var pendingVocabularyContexts: [VocabularyEntryContext: (signature: Data, context: CustomVocabularyContext)] = [:]
    private var vocabularyRevision = 0
    private var qwenVocabularyTerms: [VocabularyEntryContext: [String]] = [:]
    private(set) var activeModel: ASRModelOption
    private let qwen3Manager: Qwen3ASRManager
    private let persistSelectedModel: @Sendable (ASRModelOption) -> Void
    var isReady: Bool { asrManager != nil }
    var activeModelName: String { activeModel.displayName }
    var supportsIncrementalLiveCommit: Bool { activeModel.supportsIncrementalLiveCommit }
    var hasLoadedCTCModels: Bool { ctcModels != nil }
    var pendingVocabularyScopes: Set<VocabularyEntryContext> { Set(pendingVocabularyContexts.keys) }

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

        let encoderUnits = encoderComputeUnitsProvider()
        let models = try await AsrModels.downloadAndLoad(
            to: Self.modelsDirectory.appendingPathComponent(Repo.parakeetUltra.folderName, isDirectory: true),
            version: .ultra,
            encoderComputeUnits: encoderUnits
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
        Self.logger.info("Modelo ASR pronto: \(Self.modelName, privacy: .public) (encoder=\(Self.describeComputeUnits(encoderUnits), privacy: .public))")

        // Se o usuário havia deixado Qwen3-ASR 1.7B ativo e o cache existe em disco,
        // carrega também no boot; se ausente ou falhar, volta de forma segura ao Parakeet Ultra.
        if activeModel == .qwen3ASR1_7B {
            if await qwen3Manager.isDownloadedOnDisk() {
                do {
                    try await qwen3Manager.loadModel()
                    Self.logger.info("Modelo ASR ativo restaurado: \(self.activeModel.displayName, privacy: .public)")
                } catch {
                    Self.logger.warning("Falha ao restaurar Qwen3-ASR 1.7B no boot (\(error.localizedDescription, privacy: .public)); voltando para Parakeet Ultra.")
                    activeModel = .parakeetUltra
                    persistSelectedModel(.parakeetUltra)
                }
            } else {
                activeModel = .parakeetUltra
                persistSelectedModel(.parakeetUltra)
            }
        }
    }

    // MARK: - Seleção e ciclo de vida do Qwen3-ASR 1.7B

    func setQwen3StateChangeHandler(_ handler: Qwen3ASRManager.StateChangeHandler?) async {
        await qwen3Manager.setOnStateChange(handler)
    }

    func qwen3ModelState() async -> ASRModelState {
        await qwen3Manager.modelState
    }

    func qwen3DownloadProgress() async -> LLMDownloadProgressSnapshot? {
        await qwen3Manager.downloadProgressSnapshot()
    }

    func qwen3ModelSizeOnDisk() async -> Int64? {
        await qwen3Manager.modelSizeOnDisk()
    }

    func downloadQwen3Model() async throws {
        try await qwen3Manager.downloadModel()
    }

    func cancelQwen3Download() async throws {
        try await qwen3Manager.cancelDownloadAndCleanup()
    }

    func unloadQwen3Model() async {
        await qwen3Manager.unloadModel()
    }

    func deleteQwen3Model() async throws {
        if activeModel == .qwen3ASR1_7B {
            activeModel = .parakeetUltra
            persistSelectedModel(.parakeetUltra)
        }
        try await qwen3Manager.deleteModel()
    }

    /// Alterna o modelo ASR ativo no macOS.
    /// Ao voltar para `Parakeet Ultra`, libera o Qwen3-ASR 1.7B da memória da GPU.
    func selectModel(_ option: ASRModelOption) async throws {
        switch option {
        case .parakeetUltra:
            activeModel = .parakeetUltra
            persistSelectedModel(.parakeetUltra)
            await qwen3Manager.unloadModel()
            Self.logger.info("Modelo ASR alternado para \(option.displayName, privacy: .public)")

        case .qwen3ASR1_7B:
            try await qwen3Manager.loadModel()
            activeModel = .qwen3ASR1_7B
            persistSelectedModel(.qwen3ASR1_7B)
            Self.logger.info("Modelo ASR alternado para \(option.displayName, privacy: .public)")
        }
    }

    /// Registra os termos de vocabulário por escopo para o glossário nativo do Qwen3-ASR.
    func configureQwenVocabularyTerms(global: [String], development: [String]) {
        qwenVocabularyTerms[.global] = global
        qwenVocabularyTerms[.dev] = development
    }

    private func resolvedQwenVocabularyTerms(for scope: VocabularyEntryContext) -> [String] {
        if let explicit = qwenVocabularyTerms[scope] {
            return explicit
        }
        if let prepared = vocabularySessions[scope] {
            return prepared.session.vocabulary.terms.map(\.text)
        }
        if let pending = pendingVocabularyContexts[scope] {
            return pending.context.terms.map(\.text)
        }
        return []
    }

    /// Prepara o vocabulário fora da gravação e preserva o contexto por destino.
    /// O perfil de desenvolvimento inclui as entradas globais.
    /// Por padrão (`preloadCTC: false`), apenas registra os escopos pendentes e
    /// adia a carga do modelo Parakeet CTC 110M (~98 MB) para o primeiro ditado
    /// elegível, reduzindo RAM e tempo de boot em máquinas mais modestas.
    func configureVocabulary(
        global: CustomVocabularyContext?,
        development: CustomVocabularyContext?,
        preloadCTC: Bool = false
    ) async throws {
        guard asrManager != nil else { throw TranscriberError.notInitialized }

        vocabularyRevision += 1
        let revision = vocabularyRevision
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var pending: [VocabularyEntryContext: (signature: Data, context: CustomVocabularyContext)] = [:]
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
                pending[scope] = (signature, context)
            }
        }

        // Mudanças removem o contexto obsoleto antes de qualquer suspensão.
        // Se o CTC falhar, a transcrição continua com os aliases no pós-processamento.
        vocabularySessions = ready
        pendingVocabularyContexts = pending
        guard preloadCTC, !pending.isEmpty else { return }
        let ctc = try await loadCtcModelsIfNeeded()
        for (scope, item) in pending {
            guard revision == vocabularyRevision else { return }
            if let identical = ready.values.first(where: { $0.signature == item.signature }) {
                ready[scope] = identical
                pending.removeValue(forKey: scope)
                continue
            }
            let session = try await VocabularyBoostingSession(
                vocabulary: item.context,
                ctcModels: ctc,
                config: VocabularyBiasingProfile.rescorerConfig,
                thresholds: VocabularyBiasingProfile.thresholds
            )
            ready[scope] = PreparedVocabulary(signature: item.signature, session: session)
            pending.removeValue(forKey: scope)
        }
        guard revision == vocabularyRevision else { return }
        vocabularySessions = ready
        pendingVocabularyContexts = pending
    }

    private func ensureVocabularySession(for scope: VocabularyEntryContext) async -> VocabularyBoostingSession? {
        guard ctcEnabledProvider() else { return nil }
        if let existing = vocabularySessions[scope] {
            return existing.session
        }
        guard let item = pendingVocabularyContexts[scope] else { return nil }
        if let identical = vocabularySessions.values.first(where: { $0.signature == item.signature }) {
            vocabularySessions[scope] = identical
            pendingVocabularyContexts.removeValue(forKey: scope)
            return identical.session
        }
        let revision = vocabularyRevision
        do {
            let ctc = try await loadCtcModelsIfNeeded()
            guard revision == vocabularyRevision else { return nil }
            let session = try await VocabularyBoostingSession(
                vocabulary: item.context,
                ctcModels: ctc,
                config: VocabularyBiasingProfile.rescorerConfig,
                thresholds: VocabularyBiasingProfile.thresholds
            )
            guard revision == vocabularyRevision else { return nil }
            vocabularySessions[scope] = PreparedVocabulary(signature: item.signature, session: session)
            pendingVocabularyContexts.removeValue(forKey: scope)
            return session
        } catch {
            Self.logger.warning("CTC sob demanda indisponível (\(error.localizedDescription, privacy: .public)); seguindo sem rescoring CTC.")
            return nil
        }
    }

    func transcribe(_ samples: [Float]) async throws -> String {
        try await transcribe(samples, vocabularyScope: .global)
    }

    /// Chave em UserDefaults para ativar o filtro de script `.portuguese` (`TokenLanguageFilter`)
    /// no decoder TDT v3 do Parakeet Ultra:
    /// `defaults write com.zspeak.app asrScriptFilterPortugueseEnabled -bool YES`.
    ///
    /// Avaliação real (FluidAudio 0.18.3, `parakeet_v3_vocab.json` com 8.192 tokens):
    /// - Dos 8.192 tokens, 1.720 (21%) são rejeitados por `.portuguese`: 100% cirílico (1.161)
    ///   e grego (559); zero tokens de pontuação/símbolo fora de Latin-1 são rejeitados (`€` liberado).
    /// - Em A/B de 9 rodadas nos fixtures PT-BR: texto idêntico, overhead +0,17–1,07 ms (+0,7%–2,5%),
    ///   sem ganho de WER em áudio limpo (apenas blinda contra vazamento cirílico/grego).
    /// - Default seguro mantido em `nil` (desligado), sem toggle de UI por ora.
    static let scriptFilterDefaultsKey = "asrScriptFilterPortugueseEnabled"
    /// Chave em UserDefaults para ligar/desligar o rescoring CTC 110M (padrão: ligado).
    /// `defaults write com.zspeak.app ctcRescoringEnabled -bool NO` desativa em máquinas fracas.
    static let ctcRescoringEnabledDefaultsKey = "ctcRescoringEnabled"

    nonisolated static func preferredLanguageHint(defaults: UserDefaults = .standard) -> Language? {
        defaults.bool(forKey: scriptFilterDefaultsKey) ? .portuguese : nil
    }

    nonisolated static func isCTCRescoringEnabled(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: ctcRescoringEnabledDefaultsKey) != nil else { return true }
        return defaults.bool(forKey: ctcRescoringEnabledDefaultsKey)
    }

    private let languageHintProvider: @Sendable () -> Language?
    private let ctcEnabledProvider: @Sendable () -> Bool
    private let encoderComputeUnitsProvider: @Sendable () -> MLComputeUnits

    init(
        languageHintProvider: @escaping @Sendable () -> Language? = { Transcriber.preferredLanguageHint() },
        ctcEnabledProvider: @escaping @Sendable () -> Bool = { Transcriber.isCTCRescoringEnabled() },
        encoderComputeUnitsProvider: @escaping @Sendable () -> MLComputeUnits = { Transcriber.resolvedEncoderComputeUnits() },
        initialModel: ASRModelOption = ASRModelOption.storedSelection(),
        persistSelectedModel: @escaping @Sendable (ASRModelOption) -> Void = { ASRModelOption.saveSelection($0) },
        qwen3Manager: Qwen3ASRManager = Qwen3ASRManager()
    ) {
        self.languageHintProvider = languageHintProvider
        self.ctcEnabledProvider = ctcEnabledProvider
        self.encoderComputeUnitsProvider = encoderComputeUnitsProvider
        self.activeModel = initialModel
        self.persistSelectedModel = persistSelectedModel
        self.qwen3Manager = qwen3Manager
    }

    func transcribe(_ samples: [Float], vocabularyScope: VocabularyEntryContext) async throws -> String {
        if activeModel == .qwen3ASR1_7B {
            let terms = resolvedQwenVocabularyTerms(for: vocabularyScope)
            return try await qwen3Manager.transcribe(
                samples: samples,
                vocabularyTerms: terms,
                language: "Portuguese"
            )
        }

        guard let manager = asrManager else { throw TranscriberError.notInitialized }
        let language = languageHintProvider()

        let result = try await modelGate.withLock(priority: .high) {
            try await Self.decode(samples, using: manager, language: language)
        }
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
        if activeModel == .qwen3ASR1_7B {
            let terms = resolvedQwenVocabularyTerms(for: vocabularyScope)
            let text = try await qwen3Manager.transcribe(
                samples: samples,
                vocabularyTerms: terms,
                language: "Portuguese",
                onProgress: onProgress
            )
            onProgress?(1.0)
            return text
        }

        guard let manager = resolvedLongFormManager() else { throw TranscriberError.notInitialized }
        let language = languageHintProvider()

        let progressTask = await startProgressForwarding(for: manager, onProgress: onProgress)
        defer { progressTask?.cancel() }

        let result = try await modelGate.withLock(priority: .high) {
            try await Self.decode(samples, using: manager, language: language)
        }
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
    /// Preserva `tokenTimings` e aplica rescoring CTC apenas em janelas `±2s` ao redor
    /// de spans contíguos elegíveis, lidas diretamente do WAV Int16 sem carregar o arquivo
    /// inteiro em RAM. Se o arquivo não for WAV PCM 16-bit mono 16 kHz, o CTC é pulado.
    func transcribeFileDiskBacked(
        url: URL,
        vocabularyScope: VocabularyEntryContext = .dev,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> String {
        if activeModel == .qwen3ASR1_7B {
            let resampleTask = Task.detached(priority: .userInitiated) {
                try AudioConverter().resampleAudioFile(url)
            }
            let samples = try await withTaskCancellationHandler {
                try await resampleTask.value
            } onCancel: {
                resampleTask.cancel()
            }
            try Task.checkCancellation()
            let terms = resolvedQwenVocabularyTerms(for: vocabularyScope)
            let text = try await qwen3Manager.transcribe(
                samples: samples,
                vocabularyTerms: terms,
                language: "Portuguese",
                onProgress: onProgress
            )
            onProgress?(1.0)
            return text
        }

        guard let manager = resolvedLongFormManager() else { throw TranscriberError.notInitialized }
        let language = languageHintProvider()

        let progressTask = await startProgressForwarding(for: manager, onProgress: onProgress)
        defer { progressTask?.cancel() }

        let result = try await modelGate.withLock(priority: .high) {
            var decoder = try TdtDecoderState(decoderLayers: await manager.decoderLayerCount)
            return try await manager.transcribeDiskBacked(url, decoderState: &decoder, language: language)
        }
        progressTask?.cancel()
        onProgress?(1.0)
        return await applyCTCRescoringIfEligible(
            result: result,
            vocabularyScope: vocabularyScope,
            totalDurationSeconds: Self.pcm16WAVDurationSeconds(url: url, sampleRate: 16_000) ?? result.duration
        ) { startSeconds, endSeconds in
            Self.readPCM16WAVWindow(
                url: url,
                startSeconds: startSeconds,
                endSeconds: endSeconds,
                sampleRate: 16_000
            )
        }
    }

    /// Prévia ao vivo sem rescoring CTC para manter latência mínima durante a fala.
    func transcribePreview(_ samples: [Float]) async throws -> String {
        guard let manager = resolvedPreviewManager() else { throw TranscriberError.notInitialized }
        let language = languageHintProvider()
        return try await modelGate.withLock(priority: .preview, checkCancellation: true) {
            try await Self.decode(samples, using: manager, language: language).text
        }
    }

    func startLiveTranscription(
        onUpdate: @escaping @Sendable (LiveTranscriptionUpdate) -> Void
    ) async throws -> any LiveTranscriptionSession {
        guard let manager = resolvedPreviewManager() else { throw TranscriberError.notInitialized }
        let gate = modelGate
        let language = languageHintProvider()

        // Reutiliza o mesmo `AsrManager` entre gravações (evita re-prewarm a cada ditado).
        // Cada prévia reprocessa a janela ativa; o CTC roda uma vez no resultado final.
        // O gate impede predições simultâneas sobre os mesmos `MLModel`s no ANE/GPU.
        return CumulativeLiveTranscriptionSession(
            transcribePreview: { samples in
                try await gate.withLock(priority: .preview, checkCancellation: true) {
                    try await Self.decode(samples, using: manager, language: language).text
                }
            },
            onUpdate: onUpdate
        )
    }

    /// Inicia prévia ao vivo com commits incrementais de qualidade final (mesmo
    /// preparo VAD/condicionamento + decoder + rescoring CTC do escopo alvo),
    /// permitindo que gravações longas transcrevam apenas a cauda no encerramento.
    func startLiveTranscription(
        vocabularyScope: VocabularyEntryContext,
        prepareCommitSamples: (@Sendable ([Float]) async -> [Float]?)?,
        onUpdate: @escaping @Sendable (LiveTranscriptionUpdate) -> Void
    ) async throws -> any LiveTranscriptionSession {
        guard let previewManager = resolvedPreviewManager() else { throw TranscriberError.notInitialized }
        let gate = modelGate
        let language = languageHintProvider()

        // Quando Qwen3-ASR 1.7B está ativo, a prévia ao vivo continua no Parakeet
        // Ultra (~55 ms) mas sem commits incrementais: o texto final sempre passa
        // pelo Qwen3-ASR 1.7B com o vocabulário nativo do escopo alvo.
        if !activeModel.supportsIncrementalLiveCommit {
            return CumulativeLiveTranscriptionSession(
                transcribePreview: { samples in
                    try await gate.withLock(priority: .preview, checkCancellation: true) {
                        try await Self.decode(samples, using: previewManager, language: language).text
                    }
                },
                onUpdate: onUpdate
            )
        }

        return CumulativeLiveTranscriptionSession(
            transcribePreview: { samples in
                try await gate.withLock(priority: .preview, checkCancellation: true) {
                    try await Self.decode(samples, using: previewManager, language: language).text
                }
            },
            transcribeCommit: { [weak self] rawSamples in
                guard let self else { throw TranscriberError.notInitialized }
                let prepared: [Float]
                if let prepareCommitSamples {
                    guard let trimmed = await prepareCommitSamples(rawSamples), !trimmed.isEmpty else {
                        return ""
                    }
                    prepared = trimmed
                } else {
                    let conditioned = SpeechSignalConditioner.conditionAudioIfEnabled(rawSamples)
                    prepared = AudioFileTranscriber.prepareSamplesForASR(conditioned, addBoundaryPadding: true)
                }
                return try await self.transcribeCommittedChunk(prepared, vocabularyScope: vocabularyScope)
            },
            onUpdate: onUpdate
        )
    }

    private func transcribeCommittedChunk(
        _ samples: [Float],
        vocabularyScope: VocabularyEntryContext
    ) async throws -> String {
        guard let manager = asrManager else { throw TranscriberError.notInitialized }
        let language = languageHintProvider()
        let result = try await modelGate.withLock(priority: .preview, checkCancellation: true) {
            try await Self.decode(samples, using: manager, language: language)
        }
        return await applyCTCRescoringIfEligible(
            result: result,
            samples: samples,
            vocabularyScope: vocabularyScope
        )
    }

    enum TranscriberError: LocalizedError {
        case notInitialized

        var errorDescription: String? {
            "Modelo de transcrição não foi inicializado"
        }
    }

    // MARK: - Rescoring CTC com guarda PT-BR

    /// Margem temporal adicionada antes e depois de cada span candidato ao rodar CTC por janela.
    nonisolated static let ctcWindowMarginSeconds: Double = 2.0

    struct EligibleCTCSpan: Sendable {
        let wordRange: Range<Int>
        let timings: [TokenTiming]
        let text: String

        var startTime: Double { timings.first?.startTime ?? 0 }
        var endTime: Double { timings.last?.endTime ?? startTime }
    }

    struct PCM16WAVLayout: Equatable, Sendable {
        let dataOffset: Int
        let sampleCount: Int
    }

    private func applyCTCRescoringIfEligible(
        result: ASRResult,
        samples: [Float],
        vocabularyScope: VocabularyEntryContext
    ) async -> String {
        let totalDuration = Double(samples.count) / 16_000.0
        return await applyCTCRescoringIfEligible(
            result: result,
            vocabularyScope: vocabularyScope,
            totalDurationSeconds: totalDuration
        ) { startSeconds, endSeconds in
            Self.sliceAudioWindow(samples: samples, startSeconds: startSeconds, endSeconds: endSeconds, sampleRate: 16_000)
        }
    }

    private func applyCTCRescoringIfEligible(
        result: ASRResult,
        vocabularyScope: VocabularyEntryContext,
        totalDurationSeconds: Double,
        audioWindowProvider: @Sendable (Double, Double) -> [Float]?
    ) async -> String {
        let timings = result.tokenTimings ?? []
        guard ctcEnabledProvider(),
              !timings.isEmpty,
              vocabularySessions[vocabularyScope] != nil || pendingVocabularyContexts[vocabularyScope] != nil else {
            return result.text
        }

        // Quebra em spans contíguos elegíveis (sem achatar palavras não adjacentes)
        // para impedir que stopwords PT-BR entrem no span enviado ao rescorer
        // (ex.: "um pool request" virando candidato bloqueado em vez de "pool request").
        let eligibleSpans = Self.eligibleCTCSpans(from: timings)
        guard !eligibleSpans.isEmpty,
              let vocabulary = await ensureVocabularySession(for: vocabularyScope) else {
            return result.text
        }
        let candidateSpans = eligibleSpans.filter { span in
            vocabulary.hasCTCRescoringCandidates(text: span.text, tokenTimings: span.timings)
        }
        guard !candidateSpans.isEmpty else { return result.text }

        let allGroups = Self.nonEmptyWordGroups(from: timings)
        let aligned = Self.alignedWordSpans(in: result.text, tokenTimings: timings)
        guard aligned.count == allGroups.count else { return result.text }

        var pendingEdits: [IndexedEdit] = []
        var acceptedCount = 0
        var blockedCount = 0

        for span in candidateSpans {
            let window = Self.ctcWindowBounds(
                spanStart: span.startTime,
                spanEnd: span.endTime,
                totalDuration: totalDurationSeconds,
                marginSeconds: Self.ctcWindowMarginSeconds
            )
            guard let windowSamples = audioWindowProvider(window.start, window.end),
                  !windowSamples.isEmpty else {
                continue
            }
            let shiftedTimings = Self.shiftedTokenTimings(span.timings, subtracting: window.start)
            guard let rescored = await vocabulary.rescore(
                text: span.text,
                tokenTimings: shiftedTimings,
                audioSamples: windowSamples
            ) else {
                continue
            }

            let spanResolution = Self.resolveCTCRescoring(
                originalText: span.text,
                rescoredText: rescored.text,
                replacements: rescored.replacements,
                tokenTimings: shiftedTimings
            )
            acceptedCount += spanResolution.accepted.count
            blockedCount += spanResolution.blocked.count
            guard !spanResolution.accepted.isEmpty else { continue }

            let applied = rescored.replacements.filter { $0.shouldReplace && $0.replacementWord != nil }
            let tagged = applied.map { item in
                (item: item, isBlocked: PTBRVocabularyGuard.shouldExcludeSpanFromEnglishCTC(item.originalWord))
            }
            let targetSpans = Array(aligned[span.wordRange])
            let spanEdits = Self.computePendingEdits(
                tagged: tagged,
                origSpans: targetSpans,
                rescoredText: rescored.text
            )
            pendingEdits.append(contentsOf: spanEdits)
        }

        if acceptedCount > 0 || blockedCount > 0 {
            Self.logger.info(
                "CTC: \(acceptedCount, privacy: .public) substituições aplicadas, \(blockedCount, privacy: .public) bloqueadas pela guarda PT-BR."
            )
        }
        guard !pendingEdits.isEmpty else { return result.text }
        return Self.applyingEdits(pendingEdits, to: result.text)
    }

    nonisolated static func ctcWindowBounds(
        spanStart: Double,
        spanEnd: Double,
        totalDuration: Double,
        marginSeconds: Double = ctcWindowMarginSeconds
    ) -> (start: Double, end: Double) {
        let safeDuration = totalDuration.isFinite ? max(0, totalDuration) : 0
        let safeMargin = marginSeconds.isFinite ? max(0, marginSeconds) : 0
        let safeStart = spanStart.isFinite ? max(0, spanStart) : 0
        let safeEnd = spanEnd.isFinite ? max(safeStart, spanEnd) : safeStart
        let start = max(0, safeStart - safeMargin)
        let end = safeDuration > 0 ? min(safeDuration, safeEnd + safeMargin) : (safeEnd + safeMargin)
        return (start, max(start, end))
    }

    nonisolated static func shiftedTokenTimings(_ timings: [TokenTiming], subtracting offset: Double) -> [TokenTiming] {
        let safeOffset = offset.isFinite ? max(0, offset) : 0
        return timings.map { timing in
            let start = max(0, timing.startTime - safeOffset)
            let end = max(start, timing.endTime - safeOffset)
            return TokenTiming(
                token: timing.token,
                tokenId: timing.tokenId,
                startTime: start,
                endTime: end,
                confidence: timing.confidence
            )
        }
    }

    nonisolated static func sliceAudioWindow(
        samples: [Float],
        startSeconds: Double,
        endSeconds: Double,
        sampleRate: Int = 16_000
    ) -> [Float]? {
        guard !samples.isEmpty, sampleRate > 0, startSeconds.isFinite, endSeconds.isFinite else { return nil }
        let startIndex = max(0, min(samples.count, Int((startSeconds * Double(sampleRate)).rounded(.down))))
        let endIndex = max(startIndex, min(samples.count, Int((endSeconds * Double(sampleRate)).rounded(.up))))
        guard endIndex > startIndex else { return nil }
        return Array(samples[startIndex..<endIndex])
    }

    /// Analisa cabeçalho RIFF/WAVE PCM 16-bit mono na taxa esperada (compatível com `PcmWavLayout` do FluidAudio).
    nonisolated static func parsePCM16WAVHeader(_ header: Data, expectedSampleRate: Int = 16_000) -> PCM16WAVLayout? {
        guard expectedSampleRate > 0 else { return nil }
        return header.withUnsafeBytes { raw -> PCM16WAVLayout? in
            guard raw.count >= 12,
                  raw[0] == 0x52, raw[1] == 0x49, raw[2] == 0x46, raw[3] == 0x46, // RIFF
                  raw[8] == 0x57, raw[9] == 0x41, raw[10] == 0x56, raw[11] == 0x45 // WAVE
            else { return nil }

            var formatOK = false
            var cursor = 12
            while cursor + 8 <= raw.count {
                let isFmt = raw[cursor] == 0x66 && raw[cursor + 1] == 0x6d && raw[cursor + 2] == 0x74 && raw[cursor + 3] == 0x20
                let isData = raw[cursor] == 0x64 && raw[cursor + 1] == 0x61 && raw[cursor + 2] == 0x74 && raw[cursor + 3] == 0x61
                let chunkSize = Int(raw.loadUnaligned(fromByteOffset: cursor + 4, as: UInt32.self).littleEndian)
                let body = cursor + 8
                if isFmt {
                    guard body + 16 <= raw.count else { return nil }
                    let formatTag = raw.loadUnaligned(fromByteOffset: body, as: UInt16.self).littleEndian
                    let channels = raw.loadUnaligned(fromByteOffset: body + 2, as: UInt16.self).littleEndian
                    let rate = raw.loadUnaligned(fromByteOffset: body + 4, as: UInt32.self).littleEndian
                    let bits = raw.loadUnaligned(fromByteOffset: body + 14, as: UInt16.self).littleEndian
                    var isPCM = formatTag == 1
                    if formatTag == 0xFFFE, chunkSize >= 40, body + 26 <= raw.count {
                        isPCM = raw.loadUnaligned(fromByteOffset: body + 24, as: UInt16.self).littleEndian == 1
                    }
                    formatOK = isPCM && channels == 1 && Int(rate) == expectedSampleRate && bits == 16
                } else if isData {
                    guard formatOK else { return nil }
                    return PCM16WAVLayout(dataOffset: body, sampleCount: chunkSize / 2)
                }
                let paddedSize = chunkSize + (chunkSize & 1)
                guard paddedSize >= 0, cursor <= Int.max - 8 - paddedSize else { return nil }
                cursor = body + paddedSize
            }
            return nil
        }
    }

    nonisolated static func pcm16WAVDurationSeconds(url: URL, sampleRate: Int = 16_000) -> Double? {
        guard sampleRate > 0, let layout = readPCM16WAVLayout(url: url, expectedSampleRate: sampleRate) else {
            return nil
        }
        return Double(layout.sampleCount) / Double(sampleRate)
    }

    private nonisolated static func readPCM16WAVLayout(url: URL, expectedSampleRate: Int) -> PCM16WAVLayout? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        // Lê até 64 KiB de cabeçalho (suficiente mesmo com chunks extras de metadados).
        guard let header = try? handle.read(upToCount: 65_536),
              let layout = parsePCM16WAVHeader(header, expectedSampleRate: expectedSampleRate)
        else { return nil }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = (attributes[.size] as? NSNumber)?.intValue,
              fileSize > layout.dataOffset
        else { return nil }
        let availableSamples = (fileSize - layout.dataOffset) / MemoryLayout<Int16>.size
        return PCM16WAVLayout(
            dataOffset: layout.dataOffset,
            sampleCount: min(layout.sampleCount, availableSamples)
        )
    }

    /// Lê apenas a janela `[startSeconds, endSeconds]` de um WAV PCM 16-bit mono sem carregar
    /// o arquivo inteiro em memória.
    nonisolated static func readPCM16WAVWindow(
        url: URL,
        startSeconds: Double,
        endSeconds: Double,
        sampleRate: Int = 16_000
    ) -> [Float]? {
        guard sampleRate > 0, startSeconds.isFinite, endSeconds.isFinite,
              let layout = readPCM16WAVLayout(url: url, expectedSampleRate: sampleRate),
              layout.sampleCount > 0
        else { return nil }

        let startSample = max(0, min(layout.sampleCount, Int((startSeconds * Double(sampleRate)).rounded(.down))))
        let endSample = max(startSample, min(layout.sampleCount, Int((endSeconds * Double(sampleRate)).rounded(.up))))
        let count = endSample - startSample
        guard count > 0 else { return nil }

        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let byteOffset = UInt64(layout.dataOffset + startSample * MemoryLayout<Int16>.size)
        let byteCount = count * MemoryLayout<Int16>.size
        do {
            try handle.seek(toOffset: byteOffset)
            guard let data = try handle.read(upToCount: byteCount),
                  data.count >= MemoryLayout<Int16>.size else { return nil }
            let actualCount = min(count, data.count / MemoryLayout<Int16>.size)
            let scale = Float(1) / 32768
            var samples = [Float](repeating: 0, count: actualCount)
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                for index in 0..<actualCount {
                    let value = base.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)
                    samples[index] = Float(Int16(littleEndian: value)) * scale
                }
            }
            return samples
        } catch {
            return nil
        }
    }

    struct CTCRescoringResolution: Sendable {
        let text: String
        let accepted: [VocabularyRescorer.RescoringResult]
        let blocked: [VocabularyRescorer.RescoringResult]
    }

    /// Serializador cooperativo de acesso aos `MLModel`s compartilhados do Parakeet.
    actor ModelExecutionGate {
        enum Priority {
            case high
            case preview
        }

        private var isBusy = false
        private var highWaiters: [CheckedContinuation<Void, Never>] = []
        private var previewWaiters: [CheckedContinuation<Void, Never>] = []

        func withLock<T: Sendable>(
            priority: Priority,
            checkCancellation: Bool = false,
            operation: @Sendable () async throws -> T
        ) async throws -> T {
            await acquire(priority: priority)
            defer { release() }
            if checkCancellation {
                try Task.checkCancellation()
            }
            return try await operation()
        }

        private func acquire(priority: Priority) async {
            guard isBusy else {
                isBusy = true
                return
            }
            await withCheckedContinuation { continuation in
                switch priority {
                case .high:
                    highWaiters.append(continuation)
                case .preview:
                    previewWaiters.append(continuation)
                }
            }
        }

        private func release() {
            if !highWaiters.isEmpty {
                highWaiters.removeFirst().resume()
            } else if !previewWaiters.isEmpty {
                previewWaiters.removeFirst().resume()
            } else {
                isBusy = false
            }
        }
    }

    private struct WordSpan {
        let stripped: String
        let innerRange: Range<String.Index>
    }

    private struct DiffHunk {
        let origRange: Range<Int>
        let resRange: Range<Int>
    }

    private struct IndexedEdit {
        let range: Range<String.Index>
        let replacement: String
    }

    /// Agrupa `TokenTiming` por palavra usando marcador SentencePiece `▁` ou espaço.
    private nonisolated static func wordGroups(from tokenTimings: [TokenTiming]) -> [[TokenTiming]] {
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
        return groups
    }

    /// Agrupa `TokenTiming` por palavra não vazia preservando a correspondência com `alignedWordSpans`.
    private nonisolated static func nonEmptyWordGroups(
        from tokenTimings: [TokenTiming]
    ) -> [(timings: [TokenTiming], rawWord: String)] {
        wordGroups(from: tokenTimings).compactMap { group in
            let rawWord = group
                .map { $0.token.replacingOccurrences(of: "▁", with: "") }
                .joined()
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawWord.isEmpty else { return nil }
            return (group, rawWord)
        }
    }

    /// Quebra `tokenTimings` em spans **contíguos** elegíveis para o CTC inglês,
    /// interrompendo o span em palavras com acentos PT-BR ou stopwords/palavras comuns.
    /// Nunca achata palavras não adjacentes em um único span.
    nonisolated static func eligibleCTCSpans(from tokenTimings: [TokenTiming]) -> [EligibleCTCSpan] {
        guard !tokenTimings.isEmpty else { return [] }
        let groups = nonEmptyWordGroups(from: tokenTimings)
        guard !groups.isEmpty else { return [] }

        var spans: [EligibleCTCSpan] = []
        var spanStart: Int?
        var spanTimings: [TokenTiming] = []
        var spanWords: [String] = []

        func flush(endExclusive: Int) {
            guard let start = spanStart, !spanTimings.isEmpty else { return }
            spans.append(EligibleCTCSpan(
                wordRange: start..<endExclusive,
                timings: spanTimings,
                text: spanWords.joined(separator: " ")
            ))
            spanStart = nil
            spanTimings.removeAll(keepingCapacity: true)
            spanWords.removeAll(keepingCapacity: true)
        }

        for (index, group) in groups.enumerated() {
            if PTBRVocabularyGuard.shouldExcludeSpanFromEnglishCTC(group.rawWord) {
                flush(endExclusive: index)
                continue
            }
            if spanStart == nil {
                spanStart = index
            }
            spanTimings.append(contentsOf: group.timings)
            spanWords.append(group.rawWord)
        }
        flush(endExclusive: groups.count)
        return spans
    }

    /// Filtra `TokenTiming` agrupados por palavra (marcador SentencePiece `▁` ou espaço)
    /// descartando palavras com acentos PT-BR ou stopwords/palavras comuns protegidas em PT-BR.
    nonisolated static func filterTokenTimingsForEnglishCTC(_ tokenTimings: [TokenTiming]) -> [TokenTiming] {
        eligibleCTCSpans(from: tokenTimings).flatMap(\.timings)
    }

    /// Reconcilia o resultado do CTC bloqueando substituições sobre palavras
    /// protegidas em PT-BR (acentos ou stopwords/palavras comuns) e preservando
    /// as substituições legítimas aplicadas por range/offset em ordem reversa.
    nonisolated static func resolveCTCRescoring(
        originalText: String,
        rescoredText: String,
        replacements: [VocabularyRescorer.RescoringResult],
        tokenTimings: [TokenTiming] = []
    ) -> CTCRescoringResolution {
        let applied = replacements.filter { $0.shouldReplace && $0.replacementWord != nil }
        guard !applied.isEmpty else {
            return CTCRescoringResolution(text: originalText, accepted: [], blocked: [])
        }

        var accepted: [VocabularyRescorer.RescoringResult] = []
        var blocked: [VocabularyRescorer.RescoringResult] = []
        var tagged: [(item: VocabularyRescorer.RescoringResult, isBlocked: Bool)] = []
        tagged.reserveCapacity(applied.count)
        for item in applied {
            let isBlocked = PTBRVocabularyGuard.shouldExcludeSpanFromEnglishCTC(item.originalWord)
            if isBlocked {
                blocked.append(item)
            } else {
                accepted.append(item)
            }
            tagged.append((item: item, isBlocked: isBlocked))
        }

        if blocked.isEmpty {
            return CTCRescoringResolution(text: rescoredText, accepted: accepted, blocked: [])
        }
        if accepted.isEmpty {
            return CTCRescoringResolution(text: originalText, accepted: [], blocked: blocked)
        }

        // Caso misto: resolve offsets exatos a partir dos `tokenTimings` + diff de palavras
        // contra `rescoredText` e aplica apenas edições aceitas em ordem reversa.
        let origSpans = alignedWordSpans(in: originalText, tokenTimings: tokenTimings)
        let pendingEdits = computePendingEdits(
            tagged: tagged,
            origSpans: origSpans,
            rescoredText: rescoredText
        )
        return CTCRescoringResolution(
            text: applyingEdits(pendingEdits, to: originalText),
            accepted: accepted,
            blocked: blocked
        )
    }

    private nonisolated static func computePendingEdits(
        tagged: [(item: VocabularyRescorer.RescoringResult, isBlocked: Bool)],
        origSpans: [WordSpan],
        rescoredText: String
    ) -> [IndexedEdit] {
        let resSpans = tokenizeWordSpans(in: rescoredText)
        let hunks = computeDiffHunks(
            original: origSpans.map { normalizedComparisonWord($0.stripped) },
            rescored: resSpans.map { normalizedComparisonWord($0.stripped) }
        )

        var matchedHunks = Set<Int>()
        var matchedItems = Set<Int>()
        var claimedOrigIndices = IndexSet()
        var pendingEdits: [IndexedEdit] = []

        // 1ª passagem: pareia hunks exatos com itens aceitos ou bloqueados em ordem.
        for (hunkIdx, hunk) in hunks.enumerated() {
            let origTokens = origSpans[hunk.origRange].map { normalizedComparisonWord($0.stripped) }
            let resTokens = resSpans[hunk.resRange].map { normalizedComparisonWord($0.stripped) }
            guard !origTokens.isEmpty else { continue }

            if let itemIdx = tagged.indices.first(where: { idx in
                guard !matchedItems.contains(idx) else { return false }
                let entry = tagged[idx].item
                guard let replacement = entry.replacementWord else { return false }
                return normalizedComparisonTokens(entry.originalWord) == origTokens
                    && normalizedComparisonTokens(replacement) == resTokens
            }) {
                matchedHunks.insert(hunkIdx)
                matchedItems.insert(itemIdx)
                claimedOrigIndices.insert(integersIn: hunk.origRange)
                if !tagged[itemIdx].isBlocked,
                   let replacement = tagged[itemIdx].item.replacementWord,
                   let range = spanRange(for: hunk.origRange, in: origSpans) {
                    pendingEdits.append(IndexedEdit(range: range, replacement: replacement))
                }
            }
        }

        // 2ª passagem: itens aceitos restantes cuja diferença foi parcialmente absorvida
        // pelo diff (ex.: `"foo"` -> `"foo bar"`). Ancora na ocorrência livre mais próxima
        // de um hunk não pareado que contenha os tokens adicionados/trocados.
        let unmatchedHunks = hunks.indices.filter { !matchedHunks.contains($0) }
        for itemIdx in tagged.indices where !matchedItems.contains(itemIdx) && !tagged[itemIdx].isBlocked {
            let entry = tagged[itemIdx].item
            guard let replacement = entry.replacementWord else { continue }
            let origTokens = normalizedComparisonTokens(entry.originalWord)
            let resTokens = normalizedComparisonTokens(replacement)
            guard !origTokens.isEmpty else { continue }

            if let match = bestWordRangeNearUnmatchedHunk(
                origTokens: origTokens,
                resTokens: resTokens,
                origSpans: origSpans,
                resSpans: resSpans,
                hunks: hunks,
                unmatchedHunks: unmatchedHunks,
                matchedHunks: matchedHunks,
                claimedOrigIndices: claimedOrigIndices
            ) {
                matchedItems.insert(itemIdx)
                matchedHunks.insert(match.hunkIndex)
                claimedOrigIndices.insert(integersIn: match.wordRange)
                if let range = spanRange(for: match.wordRange, in: origSpans) {
                    pendingEdits.append(IndexedEdit(range: range, replacement: replacement))
                }
            }
        }

        // 3ª passagem (fallback conservador): se o `rescoredText` não permitiu alinhar
        // algum item aceito, avança o cursor sem reiniciar do início da frase e pula
        // posições já reivindicadas por itens bloqueados.
        var blockedClaimed = claimedOrigIndices
        for itemIdx in tagged.indices where !matchedItems.contains(itemIdx) && tagged[itemIdx].isBlocked {
            let origTokens = normalizedComparisonTokens(tagged[itemIdx].item.originalWord)
            if let wordRange = findWordRange(
                matching: origTokens,
                in: origSpans,
                from: 0,
                excluding: blockedClaimed
            ) {
                blockedClaimed.insert(integersIn: wordRange)
                matchedItems.insert(itemIdx)
            }
        }

        var fallbackCursor = 0
        for itemIdx in tagged.indices where !matchedItems.contains(itemIdx) && !tagged[itemIdx].isBlocked {
            let entry = tagged[itemIdx].item
            guard let replacement = entry.replacementWord else { continue }
            let origTokens = normalizedComparisonTokens(entry.originalWord)
            guard !origTokens.isEmpty else { continue }
            if let wordRange = findWordRange(
                matching: origTokens,
                in: origSpans,
                from: fallbackCursor,
                excluding: blockedClaimed
            ) {
                blockedClaimed.insert(integersIn: wordRange)
                fallbackCursor = wordRange.upperBound
                if let range = spanRange(for: wordRange, in: origSpans) {
                    pendingEdits.append(IndexedEdit(range: range, replacement: replacement))
                }
            }
        }

        return pendingEdits
    }

    private nonisolated static func applyingEdits(_ pendingEdits: [IndexedEdit], to originalText: String) -> String {
        // Aplica em ordem reversa de offset para não deslocar índices anteriores.
        var reconstructed = originalText
        let sortedEdits = pendingEdits.sorted { $0.range.lowerBound > $1.range.lowerBound }
        var lastLowerBound: String.Index?
        for edit in sortedEdits {
            if let lastLowerBound, edit.range.upperBound > lastLowerBound {
                continue
            }
            reconstructed.replaceSubrange(edit.range, with: edit.replacement)
            lastLowerBound = edit.range.lowerBound
        }
        return reconstructed
    }

    private nonisolated static func alignedWordSpans(
        in text: String,
        tokenTimings: [TokenTiming]
    ) -> [WordSpan] {
        guard !tokenTimings.isEmpty else {
            return tokenizeWordSpans(in: text)
        }
        let groups = nonEmptyWordGroups(from: tokenTimings)
        guard !groups.isEmpty else {
            return tokenizeWordSpans(in: text)
        }

        var spans: [WordSpan] = []
        spans.reserveCapacity(groups.count)
        var cursor = text.startIndex

        for group in groups {
            let rawWord = group.rawWord
            let stripped = stripEdgePunctuation(rawWord)
            let target = stripped.isEmpty ? rawWord : stripped
            guard let found = text.range(
                of: target,
                options: [.caseInsensitive, .diacriticInsensitive],
                range: cursor..<text.endIndex
            ) else {
                // Se algum token divergir do texto final, tokeniza o próprio texto.
                return tokenizeWordSpans(in: text)
            }
            spans.append(WordSpan(
                stripped: String(text[found]),
                innerRange: found
            ))
            cursor = found.upperBound
        }

        return spans.isEmpty ? tokenizeWordSpans(in: text) : spans
    }

    private nonisolated static func tokenizeWordSpans(in text: String) -> [WordSpan] {
        var spans: [WordSpan] = []
        var index = text.startIndex
        while index < text.endIndex {
            while index < text.endIndex, text[index].isWhitespace {
                index = text.index(after: index)
            }
            let start = index
            while index < text.endIndex, !text[index].isWhitespace {
                index = text.index(after: index)
            }
            guard start < index else { break }
            let innerRange = trimEdgePunctuation(in: text, range: start..<index)
            let slice = String(text[innerRange])
            spans.append(WordSpan(
                stripped: slice,
                innerRange: innerRange
            ))
        }
        return spans
    }

    private nonisolated static func trimEdgePunctuation(
        in text: String,
        range: Range<String.Index>
    ) -> Range<String.Index> {
        let trimSet = CharacterSet.punctuationCharacters.union(.symbols)
        var lower = range.lowerBound
        var upper = range.upperBound
        while lower < upper, text[lower].unicodeScalars.allSatisfy({ trimSet.contains($0) }) {
            lower = text.index(after: lower)
        }
        while upper > lower {
            let prev = text.index(before: upper)
            if text[prev].unicodeScalars.allSatisfy({ trimSet.contains($0) }) {
                upper = prev
            } else {
                break
            }
        }
        return lower < upper ? lower..<upper : range
    }

    private nonisolated static func stripEdgePunctuation(_ word: String) -> String {
        word.trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.symbols))
    }

    private nonisolated static func normalizedComparisonWord(_ word: String) -> String {
        stripEdgePunctuation(word)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private nonisolated static func normalizedComparisonTokens(_ phrase: String) -> [String] {
        phrase
            .split(whereSeparator: { $0.isWhitespace })
            .map { normalizedComparisonWord(String($0)) }
            .filter { !$0.isEmpty }
    }

    private nonisolated static func computeDiffHunks(
        original: [String],
        rescored: [String]
    ) -> [DiffHunk] {
        let diff = rescored.difference(from: original)
        var removedIndices = Set<Int>()
        var insertedIndices = Set<Int>()
        for change in diff {
            switch change {
            case .remove(let offset, _, _):
                removedIndices.insert(offset)
            case .insert(let offset, _, _):
                insertedIndices.insert(offset)
            }
        }

        var hunks: [DiffHunk] = []
        var i = 0
        var j = 0
        while i < original.count || j < rescored.count {
            if removedIndices.contains(i) || insertedIndices.contains(j) {
                let startI = i
                let startJ = j
                while i < original.count && removedIndices.contains(i) {
                    i += 1
                }
                while j < rescored.count && insertedIndices.contains(j) {
                    j += 1
                }
                hunks.append(DiffHunk(origRange: startI..<i, resRange: startJ..<j))
            } else {
                i += 1
                j += 1
            }
        }
        return hunks
    }

    private nonisolated static func bestWordRangeNearUnmatchedHunk(
        origTokens: [String],
        resTokens: [String],
        origSpans: [WordSpan],
        resSpans: [WordSpan],
        hunks: [DiffHunk],
        unmatchedHunks: [Int],
        matchedHunks: Set<Int>,
        claimedOrigIndices: IndexSet
    ) -> (wordRange: Range<Int>, hunkIndex: Int)? {
        for hunkIdx in unmatchedHunks where !matchedHunks.contains(hunkIdx) {
            let hunk = hunks[hunkIdx]
            let resHunkTokens = resSpans[hunk.resRange].map { normalizedComparisonWord($0.stripped) }
            guard !resHunkTokens.isEmpty,
                  resHunkTokens.allSatisfy({ resTokens.contains($0) })
            else { continue }

            let candidates = allWordRanges(
                matching: origTokens,
                in: origSpans,
                excluding: claimedOrigIndices
            )
            guard !candidates.isEmpty else { continue }

            let anchor = hunk.origRange.lowerBound
            let best = candidates.min { lhs, rhs in
                distance(from: lhs, to: anchor) < distance(from: rhs, to: anchor)
            }
            if let best, distance(from: best, to: anchor) <= 1 {
                return (wordRange: best, hunkIndex: hunkIdx)
            }
        }
        return nil
    }

    private nonisolated static func distance(from range: Range<Int>, to index: Int) -> Int {
        if index < range.lowerBound {
            return range.lowerBound - index
        }
        if index > range.upperBound {
            return index - range.upperBound
        }
        return 0
    }

    private nonisolated static func allWordRanges(
        matching target: [String],
        in spans: [WordSpan],
        excluding claimed: IndexSet
    ) -> [Range<Int>] {
        guard !target.isEmpty, spans.count >= target.count else { return [] }
        var matches: [Range<Int>] = []
        for start in 0...(spans.count - target.count) {
            let candidate = start..<(start + target.count)
            if claimed.intersects(integersIn: candidate) { continue }
            var equal = true
            for offset in 0..<target.count {
                if normalizedComparisonWord(spans[start + offset].stripped) != target[offset] {
                    equal = false
                    break
                }
            }
            if equal {
                matches.append(candidate)
            }
        }
        return matches
    }

    private nonisolated static func findWordRange(
        matching target: [String],
        in spans: [WordSpan],
        from startIndex: Int,
        excluding claimed: IndexSet
    ) -> Range<Int>? {
        guard !target.isEmpty, spans.count >= target.count, startIndex <= spans.count - target.count else {
            return nil
        }
        for start in max(0, startIndex)...(spans.count - target.count) {
            let candidate = start..<(start + target.count)
            if claimed.intersects(integersIn: candidate) { continue }
            var equal = true
            for offset in 0..<target.count {
                if normalizedComparisonWord(spans[start + offset].stripped) != target[offset] {
                    equal = false
                    break
                }
            }
            if equal {
                return candidate
            }
        }
        return nil
    }

    private nonisolated static func spanRange(
        for wordRange: Range<Int>,
        in spans: [WordSpan]
    ) -> Range<String.Index>? {
        guard !wordRange.isEmpty,
              wordRange.lowerBound >= 0,
              wordRange.upperBound <= spans.count else { return nil }
        return spans[wordRange.lowerBound].innerRange.lowerBound..<spans[wordRange.upperBound - 1].innerRange.upperBound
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

    private static func decode(
        _ samples: [Float],
        using manager: AsrManager,
        language: Language? = nil
    ) async throws -> ASRResult {
        var decoder = try TdtDecoderState(decoderLayers: await manager.decoderLayerCount)
        return try await manager.transcribe(samples, decoderState: &decoder, language: language)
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
