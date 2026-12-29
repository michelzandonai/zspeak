import Foundation

// Protocolos de dependência injetável — permitem que `RecordingController`,
// `LLMCoordinator` e `FileTranscriptionCoordinator` sejam exercitados com
// fakes em testes sem tocar hardware de áudio / modelo MLX / clipboard.
//
// Os tipos existentes (`AudioCapture`, `Transcriber`, `TextInserter`,
// `LLMCorrectionManager`) conformam via extension em seus próprios arquivos
// ou na parte inferior deste arquivo (extensões simples quando não carregam
// armazenamento próprio). Nada da implementação atual muda — só formaliza
// o contrato que já estava sendo consumido.

/// Captura de áudio do microfone.
/// Abstrai `AudioCapture` para testes que precisam simular start/stop
/// sem abrir o HAL.
protocol AudioCapturing: Actor {
    /// True quando a captura vincula o microfone diretamente (ex.: AUHAL input-only),
    /// sem alterar o dispositivo padrão global nem criar aggregate device com a saída.
    nonisolated var supportsDirectDeviceBinding: Bool { get }
    /// Leitura não-isolated do nível atual (UI faz pull em 30 Hz).
    nonisolated func currentAudioLevel() -> Float
    /// Clipping recente na captação (aviso "mic muito alto" na UI).
    nonisolated func isInputClipping() -> Bool

    /// Inicia a captura no device indicado (ou no default do sistema se nil).
    /// `onFirstSample` é invocado uma única vez quando a gravação começa a
    /// persistir samples — usado para transicionar `.preparing → .recording`.
    /// Em modo quente, é disparado síncrono (pre-roll já presente).
    func start(
        deviceUID: String?,
        onFirstSample: (@Sendable () -> Void)?,
        onSamples: (@Sendable ([Float]) -> Void)?
    ) async throws

    /// A fonte é congelada no atalho, antes de qualquer suspensão: mudar a
    /// preferência durante o preparo só pode afetar a próxima gravação.
    func start(
        deviceUID: String?, onFirstSample: (@Sendable () -> Void)?,
        onSamples: (@Sendable ([Float]) -> Void)?, includesSystemAudio: Bool
    ) async throws

    /// Permite capturar a saída sem abrir o microfone ou alterar sua rota.
    func start(
        deviceUID: String?, onFirstSample: (@Sendable () -> Void)?,
        onSamples: (@Sendable ([Float]) -> Void)?, includesSystemAudio: Bool,
        includesMicrophone: Bool
    ) async throws

    /// Troca exclusiva entre computador e microfone preservando a sessão.
    func switchSource(deviceUID: String?, includesSystemAudio: Bool) async throws

    /// Para a captura, drena buffers em voo e devolve os samples acumulados
    /// (16 kHz mono float32). Preserva o hot window quando ativo.
    func stop() async -> [Float]

    /// Mantém o engine em hot window para o próximo start. O HAL/microfone
    /// fica aberto, mas o buffer principal só recebe áudio após `start`.
    func warmUp(deviceUID: String?) async throws

    /// Agenda pré-aquecimento com debounce para coalescer rajadas de rota/wake.
    func scheduleDebouncedWarmUp(deviceUID: String?, delay: Duration?) async

    /// Fecha o hot window: desliga o engine, apaga o indicador do mic e
    /// limpa o pre-roll. No-op se não estava hot ou se há gravação ativa.
    func coolDown() async

    /// Verifica I/O e chegada recente de samples, para encerrar uma gravação
    /// interrompida sem deixar o overlay preso em "gravando".
    func isReceivingAudio() async -> Bool
}

protocol TimestampedMicrophoneCapturing: AudioCapturing {
    func startTimestamped(
        deviceUID: String?, onFirstSample: (@Sendable () -> Void)?,
        onChunk: @escaping @Sendable (TimestampedAudioChunk) -> Void
    ) async throws
}

enum RecordingSourceSwitchError: LocalizedError {
    case noActiveSession
    case unsupported
    var errorDescription: String? {
        switch self {
        case .noActiveSession: return "Não há gravação ativa para trocar a fonte."
        case .unsupported: return "Esta captura não permite trocar a fonte durante a gravação."
        }
    }
}

extension AudioCapturing {
    nonisolated var supportsDirectDeviceBinding: Bool { false }

    func switchSource(deviceUID: String?, includesSystemAudio: Bool) async throws {
        throw RecordingSourceSwitchError.unsupported
    }

    func scheduleDebouncedWarmUp(deviceUID: String?, delay: Duration?) async {
        try? await warmUp(deviceUID: deviceUID)
    }

    func start(
        deviceUID: String?, onFirstSample: (@Sendable () -> Void)?,
        onSamples: (@Sendable ([Float]) -> Void)?, includesSystemAudio: Bool,
        includesMicrophone: Bool
    ) async throws {
        try await start(deviceUID: deviceUID, onFirstSample: onFirstSample,
                        onSamples: onSamples, includesSystemAudio: includesSystemAudio)
    }

    // Fakes sem I/O mantêm o comportamento anterior; testes de interrupção
    // implementam explicitamente a saúde do dispositivo.
    func isReceivingAudio() -> Bool { true }

    func start(
        deviceUID: String?, onFirstSample: (@Sendable () -> Void)?,
        onSamples: (@Sendable ([Float]) -> Void)?, includesSystemAudio: Bool
    ) async throws {
        try await start(deviceUID: deviceUID, onFirstSample: onFirstSample, onSamples: onSamples)
    }
}

/// Transcrição de áudio para texto (Parakeet Ultra ou Qwen3-ASR 1.7B).
protocol Transcribing: Actor {
    var activeModelName: String { get async }
    var supportsIncrementalLiveCommit: Bool { get async }
    func initialize() async throws
    func transcribe(_ samples: [Float]) async throws -> String
    func transcribe(_ samples: [Float], vocabularyScope: VocabularyEntryContext) async throws -> String
    func startLiveTranscription(
        onUpdate: @escaping @Sendable (LiveTranscriptionUpdate) -> Void
    ) async throws -> any LiveTranscriptionSession
    func startLiveTranscription(
        vocabularyScope: VocabularyEntryContext,
        prepareCommitSamples: (@Sendable ([Float]) async -> [Float]?)?,
        onUpdate: @escaping @Sendable (LiveTranscriptionUpdate) -> Void
    ) async throws -> any LiveTranscriptionSession
}

extension Transcribing {
    var activeModelName: String { Transcriber.modelName }
    var supportsIncrementalLiveCommit: Bool { true }

    func transcribe(_ samples: [Float], vocabularyScope: VocabularyEntryContext) async throws -> String {
        try await transcribe(samples)
    }

    func startLiveTranscription(
        vocabularyScope: VocabularyEntryContext,
        prepareCommitSamples: (@Sendable ([Float]) async -> [Float]?)?,
        onUpdate: @escaping @Sendable (LiveTranscriptionUpdate) -> Void
    ) async throws -> any LiveTranscriptionSession {
        _ = vocabularyScope
        _ = prepareCommitSamples
        return try await startLiveTranscription(onUpdate: onUpdate)
    }
}

/// Inserção de texto no app em foco (Cmd+V simulado) e operações de clipboard.
@MainActor
protocol TextInserting {
    var clipboardChangedDuringPaste: Bool { get }
    @discardableResult
    func insert(_ text: String) async -> Bool
    func copyToClipboard(_ text: String)
    func copyOnly(_ text: String)
    @discardableResult
    func replaceLastPaste(_ newText: String) async -> Bool
}

extension TextInserting {
    var clipboardChangedDuringPaste: Bool { false }
    func copyOnly(_ text: String) {
        copyToClipboard(text)
        TextInserter.resetLastPaste()
    }
}

/// Correção pós-transcrição via LLM local (MLX).
protocol LLMCorrecting: Actor {
    var modelState: LLMCorrectionManager.ModelState { get async }
    var selectedModel: LLMModelOption { get async }
    func setKeepAlive(_ alive: Bool) async
    func selectModel(id: String) async -> LLMCorrectionManager.ModelState
    func downloadModel() async throws
    func downloadProgressSnapshot() async -> LLMDownloadProgressSnapshot?
    func cancelDownloadAndCleanup() async throws
    func loadModel() async throws
    func deleteModel() async throws
    func deleteModel(id: String) async throws
    func modelSizeOnDisk() async -> Int64?
    func cachedModelsOnDisk() async -> [LLMCorrectionManager.CachedModelInfo]
    func correct(
        text: String,
        systemPrompt: String,
        maxTokens: Int,
        onPartial: (@Sendable (String) -> Void)?
    ) async throws -> String
    func translate(
        text: String,
        targetLanguage: String,
        maxTokens: Int,
        onPartial: (@Sendable (String) -> Void)?
    ) async throws -> String
    func translateTerm(
        term: String,
        context: String?,
        targetLanguage: String,
        maxTokens: Int,
        onPartial: (@Sendable (String) -> Void)?
    ) async throws -> String
}

// MARK: - Conformâncias dos tipos concretos

extension AudioCapture: TimestampedMicrophoneCapturing {}
extension Transcriber: Transcribing {}
extension TextInserter: TextInserting {}
extension LLMCorrectionManager: LLMCorrecting {}
