import SwiftUI
import AppKit
import FluidAudio

/// Aviso transitório exibido no mini-overlay do tray e no overlay principal
/// (erros fora do Modo Prompt, troca de fonte `⌃⌥A`, re-colagem etc.).
struct OverlayNotice: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case info
        case warning
        case error
    }

    let id: UUID
    let message: String
    let kind: Kind
    let symbolName: String

    init(
        id: UUID = UUID(),
        message: String,
        kind: Kind,
        symbolName: String? = nil
    ) {
        self.id = id
        self.message = message
        self.kind = kind
        self.symbolName = symbolName ?? {
            switch kind {
            case .info: return "info.circle.fill"
            case .warning: return "exclamationmark.triangle.fill"
            case .error: return "exclamationmark.triangle.fill"
            }
        }()
    }
}

/// Façade do estado global do app.
///
/// `AppState` não contém mais lógica de negócio: ele instancia os controllers
/// especializados (`RecordingController`, `LLMCoordinator`, `FileTranscriptionCoordinator`)
/// e expõe as mesmas propriedades/métodos que as Views sempre consumiram,
/// delegando internamente. Isso preserva a API pública — `appState.state`,
/// `appState.applyPromptToLast(...)`, etc. continuam funcionando sem mudança
/// nos call sites.
///
/// Responsabilidades que permanecem aqui (escopo pequeno, sem valor em extrair):
/// - Wiring entre controllers (sincronização `lastTranscription` / accessibility)
/// - Configuração dos stores (`TranscriptionStore`, `VocabularyStore`, etc.)
///   — setados externamente por `App.swift`
@MainActor
@Observable
final class AppState {

    // MARK: - Tipos reexportados

    typealias RecordingState = RecordingController.RecordingState

    // MARK: - Controllers

    let recordingController: RecordingController
    let llmCoordinator: LLMCoordinator
    let fileCoordinator: FileTranscriptionCoordinator
    let selectionTranslationCoordinator: SelectionTranslationCoordinator

    /// Fila serial de transcrição de arquivos. Compartilhada por todas as
    /// entradas em lote: janela "Transcrever Arquivo", lista da pasta de
    /// downloads, menu Serviços do Finder e "Abrir com".
    let fileQueue = FileTranscriptionQueue()

    /// Servidor HTTP/long-poll local/Tailscale que atende o app e teclado do iPhone.
    let remoteBridgeServer = RemoteBridgeServer()

    // MARK: - Stores externos (setados por App.swift)

    var store: TranscriptionStore? {
        didSet { wireStoreHooks() }
    }
    @ObservationIgnored weak var cloudSyncManager: CloudSyncManager?
    var benchmarkStore: BenchmarkStore?
    var vocabularyStore: VocabularyStore? {
        didSet { wireVocabularyHook() }
    }
    var correctionPromptStore: CorrectionPromptStore? {
        didSet { wireActivePromptProvider() }
    }
    var promptModeManager: PromptModeManager? {
        didSet { wirePromptModeHook() }
    }
    var diarizationManager: DiarizationManager? {
        didSet { fileCoordinator.diarizationManager = diarizationManager }
    }

    // MARK: - Acessibilidade (sincroniza nos controllers)

    var accessibilityGranted: Bool = false {
        didSet {
            recordingController.accessibilityGranted = accessibilityGranted
            llmCoordinator.accessibilityGranted = accessibilityGranted
            if accessibilityGranted {
                selectionTranslationCoordinator.refreshAmbientLookupEventTap()
            }
        }
    }

    // MARK: - Propriedades espelhadas (API pública preservada)

    var state: RecordingState {
        get { recordingController.state }
        set { recordingController.state = newValue }
    }
    var isRecordingOrPreparing: Bool { recordingController.isRecordingOrPreparing }
    /// Âncora do timer de gravação (1º sample da sessão atual).
    var recordingStartedAt: Date? { recordingController.recordingStartedAt }
    /// Duração decorrida da gravação atual em segundos.
    var currentRecordingDuration: TimeInterval { recordingController.currentRecordingDuration }
    /// Latência medida entre hotkey e primeiro sample (ms).
    var lastCaptureStartLatencyMs: Int? { recordingController.lastCaptureStartLatencyMs }
    /// Latência da transcrição ASR no último ditado (ms).
    var lastTranscriptionLatencyMs: Int? { recordingController.lastTranscriptionLatencyMs }
    /// Indica que o 1º ESC foi pressionado numa gravação longa (>5s) e aguarda confirmação.
    var isAwaitingEscapeConfirmation: Bool = false
    /// Toast transitório (2–3s) para erros, troca de fonte `⌃⌥A` e feedback de atalhos.
    var transientNotice: OverlayNotice?
    /// Texto pré-preenchido para abrir o fluxo "Corrigir no Vocabulário" a partir do tray.
    var pendingVocabularyCorrectionDraft: String?
    /// Feedback visual da fila de arquivos (ex.: "Copiado para o clipboard").
    var fileQueueCopiedNotice: String?
    /// Indica se há erro recente para badge de aviso no selo `ZS` do menu bar.
    var hasRecentError: Bool {
        if let msg = errorMessage, !msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return transientNotice?.kind == .error
    }
    private(set) var isLoadingModel = false
    private(set) var isSwitchingASRModel = false
    private(set) var selectedASRModel: ASRModelOption
    private(set) var qwen3ASRState: ASRModelState
    private(set) var qwen3DownloadProgress: LLMDownloadProgressSnapshot?
    private(set) var qwen3ModelSizeOnDisk: Int64?
    var activeASRModelName: String { selectedASRModel.displayName }
    var modelLoadError: String? { recordingController.modelLoadError }
    var isModelReady: Bool {
        get { recordingController.isModelReady }
        set { recordingController.isModelReady = newValue }
    }

    var lastTranscription: String {
        get { recordingController.lastTranscription }
        set {
            recordingController.lastTranscription = newValue
            llmCoordinator.lastTranscription = newValue
        }
    }

    var liveTranscriptionPreview: String {
        get { recordingController.liveTranscriptionPreview }
        set { recordingController.liveTranscriptionPreview = newValue }
    }

    var lastTranscriptionRecordID: UUID? {
        get { recordingController.lastTranscriptionRecordID }
        set {
            recordingController.lastTranscriptionRecordID = newValue
            llmCoordinator.lastTranscriptionRecordID = newValue
        }
    }

    /// Fonte única de verdade para mensagens de erro exibidas na UI.
    /// Controllers setam seu próprio `errorMessage` e o didSet deles notifica
    /// o façade (via callback instalado no init) — quem chegou por último ganha.
    /// Setter externo (testes/UI) propaga para ambos controllers, mantendo-os
    /// alinhados.
    var errorMessage: String? {
        didSet {
            guard oldValue != errorMessage else { return }
            // Sincroniza os controllers sem re-disparar didSet → evitar loop:
            // o callback `onErrorMessageChange` só é invocado quando o valor
            // muda lá, e aqui `oldValue != newValue` já foi checado.
            if recordingController.errorMessage != errorMessage {
                recordingController.errorMessage = errorMessage
            }
            if llmCoordinator.errorMessage != errorMessage {
                llmCoordinator.errorMessage = errorMessage
            }
            if let message = errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines),
               !message.isEmpty {
                showTransientNotice(
                    OverlayNotice(message: message, kind: .error),
                    duration: .seconds(3.2)
                )
            } else if transientNotice?.kind == .error {
                dismissTransientNotice()
            }
        }
    }

    // LLM — delegam direto
    var isApplyingPrompt: Bool {
        get { llmCoordinator.isApplyingPrompt }
        set { llmCoordinator.isApplyingPrompt = newValue }
    }
    var lastLLMResult: String? {
        get { llmCoordinator.lastLLMResult }
        set { llmCoordinator.lastLLMResult = newValue }
    }
    var lastLLMPromptName: String? {
        get { llmCoordinator.lastLLMPromptName }
        set { llmCoordinator.lastLLMPromptName = newValue }
    }
    var llmCorrectionEnabled: Bool {
        get { llmCoordinator.llmCorrectionEnabled }
        set { llmCoordinator.llmCorrectionEnabled = newValue }
    }
    var autoCorrectionMinDurationSeconds: TimeInterval {
        get { llmCoordinator.autoCorrectionMinDurationSeconds }
        set { llmCoordinator.autoCorrectionMinDurationSeconds = newValue }
    }

    // Tradução da seleção — delega para o coordenador dedicado
    var isSelectionTranslationVisible: Bool { selectionTranslationCoordinator.isVisible }
    var isTranslatingSelection: Bool { selectionTranslationCoordinator.isTranslating }
    var selectionTranslationSourceText: String { selectionTranslationCoordinator.sourceText }
    var selectionTranslationResult: String? { selectionTranslationCoordinator.translatedText }
    var selectionTranslationAnchor: NSRect? { selectionTranslationCoordinator.anchorRect }
    var selectionTranslationError: String? { selectionTranslationCoordinator.errorMessage }
    var selectionLookupTerm: String? { selectionTranslationCoordinator.selectedLookupTerm }
    var selectionLookupTranslation: String? { selectionTranslationCoordinator.lookupTranslation }
    var isLookingUpSelectionTerm: Bool { selectionTranslationCoordinator.isLookingUpTerm }
    var selectionLookupError: String? { selectionTranslationCoordinator.lookupErrorMessage }
    var selectionTranslationPresentation: SelectionTranslationPresentation { selectionTranslationCoordinator.presentation }
    var isSelectionLookupModeEnabled: Bool { selectionTranslationCoordinator.isAmbientLookupEnabled }

    // MARK: - Dependências compartilhadas

    let microphoneManager: MicrophoneManager

    // Instâncias concretas usadas para compor os controllers; expostas como
    // `private` porque os controllers já atendem o resto do app.
    private let audioCapture: RecordingAudioCapture
    private let transcriber: Transcriber
    private let textInserter: TextInserter
    private let llmManager: LLMCorrectionManager
    private let selectedTextReader: SelectedTextReader
    /// Trim de fala pré-ASR via Silero VAD, com fallback interno para RMS.
    private let speechVADTrimmer = VADSpeechTrimmer()
    @ObservationIgnored
    private let userDefaults: UserDefaults
    @ObservationIgnored
    private var lastAppliedQwen3StateSequence: UInt64 = 0
    @ObservationIgnored
    private var transientNoticeTask: Task<Void, Never>?
    @ObservationIgnored
    private var fileQueueNoticeTask: Task<Void, Never>?

    // MARK: - Init

    init(
        skipBundlePermissionCheck: Bool = false,
        microphoneManager: MicrophoneManager? = nil,
        audioCapture: RecordingAudioCapture? = nil,
        userDefaults: UserDefaults = .standard,
        qwen3Manager: Qwen3ASRManager = Qwen3ASRManager()
    ) {
        let micManager = microphoneManager ?? MicrophoneManager(skipBundlePermissionCheck: skipBundlePermissionCheck)
        let audio = audioCapture ?? RecordingAudioCapture()
        let initialASRModel = ASRModelOption.storedSelection(userDefaults: userDefaults)
        nonisolated(unsafe) let defaultsForPersistence = userDefaults
        let asr = Transcriber(
            initialModel: initialASRModel,
            persistSelectedModel: { ASRModelOption.saveSelection($0, userDefaults: defaultsForPersistence) },
            qwen3Manager: qwen3Manager
        )
        let inserter = TextInserter()
        let llm = LLMCorrectionManager()
        let selectionReader = SelectedTextReader()

        self.userDefaults = userDefaults
        self.selectedASRModel = initialASRModel
        self.qwen3ASRState = .notDownloaded
        self.microphoneManager = micManager
        self.audioCapture = audio
        self.transcriber = asr
        self.textInserter = inserter
        self.llmManager = llm
        self.selectedTextReader = selectionReader

        self.recordingController = RecordingController(
            audioCapture: audio,
            transcriber: asr,
            textInserter: inserter,
            microphoneManager: micManager,
            userDefaults: userDefaults,
            includesSystemAudio: { userDefaults.bool(forKey: RecordingAudioCapture.systemAudioEnabledKey) },
            includesMicrophone: { userDefaults.bool(forKey: RecordingAudioCapture.microphoneWithSystemAudioKey) },
            setRecordingSource: { system in
                // Preserva `microphoneWithSystemAudioKey` configurada em Ajustes:
                // alternar a fonte via `⌃⌥A` só muda `captureSystemAudio`.
                userDefaults.set(system, forKey: RecordingAudioCapture.systemAudioEnabledKey)
            }
        )
        self.llmCoordinator = LLMCoordinator(
            llmManager: llm,
            textInserter: inserter
        )
        self.fileCoordinator = FileTranscriptionCoordinator(
            transcribe: { [asr] samples in
                try await asr.transcribe(samples, vocabularyScope: .dev)
            },
            textInserter: inserter
        )
        self.fileCoordinator.transcribeLongFile = { [asr] url, onProgress in
            try await asr.transcribeFileDiskBacked(
                url: url,
                vocabularyScope: .dev,
                onProgress: onProgress
            )
        }
        self.fileCoordinator.transcribeLongSamples = { [asr] samples, onProgress in
            try await asr.transcribeLongForm(
                samples,
                vocabularyScope: .dev,
                onProgress: onProgress
            )
        }
        self.selectionTranslationCoordinator = SelectionTranslationCoordinator(
            llmManager: llm,
            selectionReader: selectionReader
        )
        self.fileCoordinator.activeModelNameProvider = { [weak self] in
            self?.activeASRModelName ?? Transcriber.modelName
        }

        // Nova gravação invalida a correção LLM em voo: o replace dela
        // apagaria o texto recém-colado da gravação nova.
        self.recordingController.canStartRecording = { [weak self] in
            self?.isSwitchingASRModel != true
        }
        self.recordingController.onRecordingWillStart = { [weak self] in
            self?.llmCoordinator.cancelActiveCorrection()
            self?.isAwaitingEscapeConfirmation = false
        }
        self.recordingController.onRecordingEnded = { [weak self] in
            self?.isAwaitingEscapeConfirmation = false
        }
        self.recordingController.onRecordingSourceChanged = { [weak self] label in
            self?.showTransientNotice(
                OverlayNotice(
                    message: "Fonte: \(label)",
                    kind: .info,
                    symbolName: "waveform"
                ),
                duration: .seconds(2.4)
            )
        }
        self.recordingController.shouldRunLivePreview = { [weak self] in
            TrayLivePreview.isEnabled()
                || (self?.promptModeManager?.isEnabled == true)
        }
        self.recordingController.autoPolishTranscription = { [weak self] text, duration, recordID, targetAppName in
            guard let self else { return nil }
            return await self.llmCoordinator.autoPolishIfEligible(
                text: text,
                duration: duration,
                recordID: recordID,
                targetAppName: targetAppName
            )
        }

        // Contexto do app focado para injeção no prompt do LLM.
        self.llmCoordinator.focusedAppContextProvider = { [weak self] in
            let appName = TextInserter.previousApp?.localizedName
            let isDev = self?.isFocusedAppDevContext ?? false
            return (appName: appName, isDevContext: isDev)
        }

        // Desmontagem imediata antes do debounce quando o microfone padrão muda
        // ou passa a ser Bluetooth (evita migração do engine ocioso para AirPods).
        micManager.onImmediateRouteChange = { [weak self] in
            self?.recordingController.handleImmediateRouteChange()
        }
        // Re-aquecimento automático com debounce após mudança de rota HAL,
        // conexão/desconexão de microfone ou wake do sistema.
        micManager.onRouteOrWakeChange = { [weak self] in
            self?.scheduleDebouncedWarmUpAudioCapture()
        }
        Task { [weak self, audio] in
            await audio.setOnHotWindowInvalidated { [weak self] in
                Task { @MainActor [weak self] in
                    self?.scheduleDebouncedWarmUpAudioCapture()
                }
            }
        }

        // Pipeline pré-ASR: high-pass (antes do VAD — rumble falseia a
        // detecção de fala) → trim Silero VAD com fallback RMS → normalização
        // de loudness (depois do trim — RMS calculado só sobre a fala, sem
        // diluição pelo silêncio do pre-roll).
        self.recordingController.trimSpeechForASR = { [speechVADTrimmer] samples in
            let filtered = SpeechSignalConditioner.highPassIfEnabled(samples)
            let trimmed = await speechVADTrimmer.trimForASR(filtered)
                ?? SpeechSampleTrimmer.trimForASR(filtered)
            return SpeechSignalConditioner.normalizingLoudnessIfEnabled(trimmed)
        }

        // Propagação bidirecional de erro: controller → façade.
        // Setter do façade propaga na direção inversa, com guarda para evitar loop.
        self.recordingController.onErrorMessageChange = { [weak self] newValue in
            guard let self, self.errorMessage != newValue else { return }
            self.errorMessage = newValue
        }
        self.llmCoordinator.onErrorMessageChange = { [weak self] newValue in
            guard let self, self.errorMessage != newValue else { return }
            self.errorMessage = newValue
        }
        self.selectionTranslationCoordinator.onErrorMessageChange = { [weak self] newValue in
            guard let self, self.errorMessage != newValue else { return }
            self.errorMessage = newValue
        }

        // Hook inicial de persistência no RecordingController (pipeline de gravação).
        // `store` começa nil — quando o `App.swift` setar, `wireStoreHooks()` é chamado
        // pelo didSet e os closures finais são instalados. O hook temporário abaixo
        // espelha `lastTranscription` entre controllers mesmo antes do store chegar.
        recordingController.persistTranscription = { [weak self] text, modelName, duration, app, samples in
            self?.persistRecordingRecord(
                text: text,
                modelName: modelName,
                duration: duration,
                targetAppName: app,
                samples: samples,
                origin: .local
            )
        }
        fileCoordinator.persistTranscription = { [weak self] text, modelName, duration, app, samples in
            self?.persistRecordingRecord(
                text: text,
                modelName: modelName,
                duration: duration,
                targetAppName: app,
                samples: samples,
                origin: .file
            )
        }
        fileCoordinator.persistLocalTranscription = { [weak self] text, modelName, duration, app, samples in
            self?.persistRecordingRecord(
                text: text, modelName: modelName, duration: duration, targetAppName: app,
                samples: samples, origin: .file, localOnly: true
            )
        }
        fileCoordinator.updateSpeakerNamesInStore = { [weak self] id, names in
            self?.store?.updateSpeakerNames(recordID: id, names: names)
        }
        fileCoordinator.onDiarizationProgress = { [weak self] progress in
            self?.fileQueue.updateActiveDiarizationProgress(progress)
        }
        llmCoordinator.persistLLMResult = { [weak self] text, modelName, app, sourceID in
            _ = self?.store?.addRecord(
                text: text,
                modelName: modelName,
                duration: 0,
                targetAppName: app,
                samples: nil,
                sourceRecordID: sourceID
            )
        }

        wireFileQueue()
        wireRemoteBridge()
        wireQwen3StateObserver()
    }

    private func wireQwen3StateObserver() {
        Task { [weak self, transcriber] in
            await transcriber.setQwen3StateChangeHandler { [weak self] sequence, state, progress in
                Task { @MainActor [weak self] in
                    guard let self, sequence > self.lastAppliedQwen3StateSequence else { return }
                    self.lastAppliedQwen3StateSequence = sequence
                    self.qwen3ASRState = state
                    self.qwen3DownloadProgress = progress
                    if case .downloaded = state {
                        self.qwen3ModelSizeOnDisk = await self.transcriber.qwen3ModelSizeOnDisk()
                    } else if case .ready = state {
                        self.qwen3ModelSizeOnDisk = await self.transcriber.qwen3ModelSizeOnDisk()
                    } else if case .notDownloaded = state {
                        self.qwen3ModelSizeOnDisk = nil
                    }
                }
            }
            let size = await transcriber.qwen3ModelSizeOnDisk()
            let active = await transcriber.activeModel
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.qwen3ModelSizeOnDisk = size
                self.selectedASRModel = active
            }
        }
    }

    // MARK: - Servidor remoto (iPhone)

    private func wireRemoteBridge() {
        remoteBridgeServer.transcribeSamples = { [weak self] samples, sourceApp in
            guard let self else { throw Transcriber.TranscriberError.notInitialized }
            return try await self.transcribeRemoteSamples(samples, sourceApp: sourceApp)
        }
        remoteBridgeServer.transcribeDeviceSamples = { [weak self] samples, sourceApp, device in
            guard let self else { throw Transcriber.TranscriberError.notInitialized }
            return try await self.transcribeRemoteSamples(
                samples,
                sourceApp: sourceApp,
                deviceName: device.name,
                devicePlatform: device.platform
            )
        }
        remoteBridgeServer.transcribePreviewSamples = { [weak self] samples in
            guard let self else { throw Transcriber.TranscriberError.notInitialized }
            return try await self.transcribeRemotePreviewSamples(samples)
        }
        remoteBridgeServer.statusProvider = { [weak self] in
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
            return (self?.activeASRModelName ?? Transcriber.modelName, self?.isModelReady ?? false, version)
        }
        remoteBridgeServer.historyProvider = { [weak self] offset, limit in
            let allRecords = (self?.store?.records ?? [])
                .filter { !$0.localOnly }
                .sorted { $0.timestamp > $1.timestamp }
            let total = allRecords.count
            let start = min(offset, total)
            let end = min(start + limit, total)
            let items = allRecords[start..<end].map { record in
                RemoteHistoryItem(
                    id: record.id.uuidString,
                    text: record.text,
                    timestampEpochSeconds: record.timestamp.timeIntervalSince1970,
                    durationSeconds: record.duration,
                    processingMs: nil,
                    sourceApp: record.targetAppName,
                    origin: record.origin.rawValue
                )
            }
            return RemoteHistoryResponse(
                ok: true,
                items: items,
                offset: offset,
                limit: limit,
                total: total,
                hasMore: end < total
            )
        }
    }

    /// Executa prévia rápida durante a fala (sem histórico, sem CTC e sem sobrescrever `lastTranscription`).
    func transcribeRemotePreviewSamples(_ samples: [Float]) async throws -> RemoteTranscriptionOutcome {
        guard isModelReady else {
            throw Transcriber.TranscriberError.notInitialized
        }

        let started = ContinuousClock.now
        let sanitized = AudioFileTranscriber.sanitizeSamples(samples)
        let durationSeconds = Double(sanitized.count) / 16_000.0
        guard sanitized.count >= 4_800 else {
            return RemoteTranscriptionOutcome(text: "", durationSeconds: durationSeconds, processingMs: 0)
        }

        let filtered = SpeechSignalConditioner.highPassIfEnabled(sanitized)
        let asrSamples = AudioFileTranscriber.prepareSamplesForASR(filtered, addBoundaryPadding: true)
        let rawText = try await transcriber.transcribePreview(asrSamples)
        let outcome = vocabularyStore?.applyReplacementsWithMetadata(to: rawText, categories: [.global])
        var text = outcome?.text ?? rawText
        if TextNormalizationSettings.isEnabled() {
            text = PTBRTextNormalizer.normalize(
                text,
                options: .init(
                    convertNumbers: true,
                    capitalizeSentences: true,
                    protectedRanges: outcome?.replacedRanges ?? [],
                    protectedTokens: vocabularyStore?.caseSensitiveProtectedTerms(categories: [.global]) ?? []
                )
            )
        }

        let elapsed = ContinuousClock.now - started
        let ms = max(1, Int(elapsed.components.seconds) * 1000 + Int(elapsed.components.attoseconds / 1_000_000_000_000_000))
        return RemoteTranscriptionOutcome(
            text: text.trimmingCharacters(in: .whitespacesAndNewlines),
            durationSeconds: durationSeconds,
            processingMs: ms
        )
    }

    /// Executa o mesmo pipeline de áudio de alta fidelidade do Mac sobre áudio recebido do mobile,
    /// salvando com origem `.mobile` sem sobrescrever a última transcrição local do Mac.
    func transcribeRemoteSamples(
        _ samples: [Float],
        sourceApp: String = "Mobile",
        deviceName: String? = nil,
        devicePlatform: String? = nil
    ) async throws -> RemoteTranscriptionOutcome {
        guard isModelReady else {
            throw Transcriber.TranscriberError.notInitialized
        }

        let started = ContinuousClock.now
        let sanitized = AudioFileTranscriber.sanitizeSamples(samples)
        let durationSeconds = Double(sanitized.count) / 16_000.0
        guard !sanitized.isEmpty else {
            return RemoteTranscriptionOutcome(text: "", durationSeconds: 0, processingMs: 0)
        }

        let filtered = SpeechSignalConditioner.highPassIfEnabled(sanitized)
        let trimResult = await speechVADTrimmer.trimForASR(filtered)
            ?? SpeechSampleTrimmer.trimForASR(filtered)
        let conditioned = SpeechSignalConditioner.normalizingLoudnessIfEnabled(trimResult)

        guard conditioned.samples.count >= 2_400 else {
            let elapsed = ContinuousClock.now - started
            let ms = max(1, Int(elapsed.components.seconds) * 1000 + Int(elapsed.components.attoseconds / 1_000_000_000_000_000))
            return RemoteTranscriptionOutcome(text: "", durationSeconds: durationSeconds, processingMs: ms)
        }

        let asrSamples = AudioFileTranscriber.prepareSamplesForASR(
            conditioned.samples,
            addBoundaryPadding: true
        )

        let rawText = try await transcriber.transcribe(asrSamples, vocabularyScope: .global)
        let outcome = vocabularyStore?.applyReplacementsWithMetadata(to: rawText, categories: [.global])
        var text = outcome?.text ?? rawText
        if TextNormalizationSettings.isEnabled() {
            text = PTBRTextNormalizer.normalize(
                text,
                options: .init(
                    convertNumbers: true,
                    capitalizeSentences: true,
                    protectedRanges: outcome?.replacedRanges ?? [],
                    protectedTokens: vocabularyStore?.caseSensitiveProtectedTerms(categories: [.global]) ?? []
                )
            )
        }

        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedText.isEmpty {
            _ = store?.addRecord(
                text: trimmedText,
                modelName: activeASRModelName,
                duration: durationSeconds,
                targetAppName: sourceApp,
                samples: sanitized,
                origin: .mobile,
                deviceName: deviceName,
                devicePlatform: devicePlatform
            )
        }

        let elapsed = ContinuousClock.now - started
        let ms = max(1, Int(elapsed.components.seconds) * 1000 + Int(elapsed.components.attoseconds / 1_000_000_000_000_000))
        return RemoteTranscriptionOutcome(
            text: trimmedText,
            durationSeconds: durationSeconds,
            processingMs: ms
        )
    }

    // MARK: - Fila de arquivos

    private func wireFileQueue() {
        fileQueue.transcribeHandler = { [weak self] request, onProgress in
            guard let self else { throw CancellationError() }
            return try await self.transcribeFileForQueue(request: request, onProgress: onProgress)
        }

        // Modo Reunião exige o diarizer baixado — a fila pode ser disparada de
        // fora da janela (Serviços do Finder, "Abrir com"), então a preparação
        // mora aqui e não na view.
        fileQueue.prepareForMode = { [weak self] mode in
            guard mode == .meeting else { return }
            try await self?.prepareDiarizerIfNeeded()
        }

        // Clipboard consolidado: cada item roda com `copyToClipboard: false`
        // para não sobrescrever o anterior. No fim, um item copia o próprio
        // texto; vários copiam o consolidado com o nome de cada arquivo.
        fileQueue.onQueueFinished = { [weak self] succeededIDs, _ in
            guard let self, !succeededIDs.isEmpty else { return }
            // Um arquivo: o texto puro, como na transcrição avulsa de sempre.
            // Vários: o consolidado com o nome de cada um, só desta rodada.
            let text: String
            if succeededIDs.count == 1, let item = self.fileQueue.item(id: succeededIDs[0]) {
                text = item.result?.text ?? ""
            } else {
                text = self.fileQueue.combinedText(for: succeededIDs)
            }
            guard !text.isEmpty else { return }
            self.textInserter.copyToClipboard(text)
            let message = succeededIDs.count == 1
                ? "Transcrição copiada para o clipboard"
                : "\(succeededIDs.count) transcrições copiadas para o clipboard"
            self.showFileQueueCopiedNotice(message)
        }
    }

    private func showFileQueueCopiedNotice(_ message: String) {
        fileQueueNoticeTask?.cancel()
        fileQueueCopiedNotice = message
        fileQueueNoticeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            self?.fileQueueCopiedNotice = nil
        }
    }

    /// Executa um item da fila. Diferente de `transcribeFile`, não copia para o
    /// clipboard (a fila faz isso no fim) e aceita o WAV pré-transcodificado
    /// pelo prefetch.
    private func transcribeFileForQueue(
        request: FileTranscriptionQueue.Request,
        onProgress: @escaping @MainActor (FileTranscriptionPhase) -> Void
    ) async throws -> FileTranscriptionQueue.Outcome {
        let outcome = try await fileCoordinator.transcribeFile(
            url: request.url,
            mode: request.mode,
            numSpeakers: request.numSpeakers,
            preTranscodedURL: request.preTranscodedURL,
            copyToClipboard: false,
            localOnly: request.localOnly,
            retryMeeting: request.retryMeeting,
            onProgress: onProgress
        )
        lastTranscription = outcome.result.text
        lastTranscriptionRecordID = outcome.recordID
        return FileTranscriptionQueue.Outcome(result: outcome.result, recordID: outcome.recordID)
    }

    /// Garante o diarizer pronto (dispara download se preciso).
    func prepareDiarizerIfNeeded() async throws {
        guard let diarizer = diarizationManager else {
            throw AudioFileTranscriber.TranscriberError.diarizerUnavailable
        }
        if case .ready = await diarizer.modelState { return }
        try await diarizer.prepare()
    }

    // MARK: - Hooks com stores externos

    private func wireStoreHooks() {
        // Os closures já capturam `[weak self]` — só precisa revalidar
        // se o store muda após init (ex: testes).
    }

    /// Categorias de vocabulário ativas para o app em foco atual (usando bundleID, nome e customizações).
    func focusedAppCategories(defaults: UserDefaults = .standard) -> Set<VocabularyEntryContext> {
        FocusedAppContext.categories(
            forBundleID: TextInserter.previousApp?.bundleIdentifier,
            appName: TextInserter.previousApp?.localizedName,
            defaults: defaults
        )
    }

    /// True quando o app destino está classificado como contexto `.dev`.
    var isFocusedAppDevContext: Bool {
        focusedAppCategories().contains(.dev)
    }

    /// Exibe toast/banner temporário no mini-overlay do tray e no overlay principal.
    func showTransientNotice(_ notice: OverlayNotice, duration: Duration = .seconds(2.8)) {
        transientNoticeTask?.cancel()
        transientNotice = notice
        let noticeID = notice.id
        transientNoticeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self else { return }
            if self.transientNotice?.id == noticeID {
                self.transientNotice = nil
            }
        }
    }

    /// Dispensa manualmente o toast transitório (ex.: via ESC ou clique).
    func dismissTransientNotice() {
        transientNoticeTask?.cancel()
        transientNoticeTask = nil
        transientNotice = nil
    }

    private func wireVocabularyHook() {
        // Gravação por mic: o vocabulário respeita o app de DESTINO do paste
        // (salvo no início da gravação) — jargão dev só participa quando o
        // texto vai para terminal/IDE/app de IA. Depois do vocabulário roda o
        // ITN PT-BR protegendo os spans/termos case-sensitive substituídos;
        // capitalização de frase fica DESLIGADA em apps de dev.
        recordingController.applyVocabularyReplacements = { [weak self] text in
            let categories = self?.focusedAppCategories() ?? [.global]
            let outcome = self?.vocabularyStore?.applyReplacementsWithMetadata(to: text, categories: categories)
            var result = outcome?.text ?? text
            let protectedRanges = outcome?.replacedRanges ?? []
            let protectedTokens = self?.vocabularyStore?.caseSensitiveProtectedTerms(categories: categories) ?? []
            if TextNormalizationSettings.isEnabled() {
                result = PTBRTextNormalizer.normalize(result, options: .init(
                    convertNumbers: true,
                    capitalizeSentences: !categories.contains(.dev),
                    protectedRanges: protectedRanges,
                    protectedTokens: protectedTokens
                ))
            }
            return result
        }
        // Transcrição de arquivo: `FileTranscriptionCoordinator.postProcessResult`
        // já aplica `PTBRTextNormalizer.normalize` depois deste hook, usando
        // `applyVocabularyReplacementsWithMetadata` + `protectedTokensProvider`
        // para proteger termos customizados lowercase/mixed-case (evita dupla normalização).
        fileCoordinator.applyVocabularyReplacements = { [weak self] text in
            self?.vocabularyStore?.applyReplacements(to: text) ?? text
        }
        fileCoordinator.applyVocabularyReplacementsWithMetadata = { [weak self] text in
            self?.vocabularyStore?.applyReplacementsWithMetadata(to: text)
                ?? VocabularyReplacements.ReplacementOutcome(text: text, replacedRanges: [], replacedTerms: [])
        }
        fileCoordinator.protectedTokensProvider = { [weak self] in
            self?.vocabularyStore?.caseSensitiveProtectedTerms() ?? []
        }
        // Hooks de vocabulário do LLMCoordinator: injeta termos ativos no prompt
        // e reaplica substituições determinísticas sobre a saída do LLM.
        llmCoordinator.vocabularyTermsProvider = { [weak self] in
            guard let self, let store = self.vocabularyStore else { return [] }
            let categories = self.focusedAppCategories()
            return store.entries
                .filter { $0.isEnabled && categories.contains($0.context) }
                .map { $0.term.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        llmCoordinator.postProcessLLMOutput = { [weak self] text in
            guard let self, let store = self.vocabularyStore else { return text }
            let categories = self.focusedAppCategories()
            return store.applyReplacements(to: text, categories: categories)
        }
        Task { [weak self] in
            await self?.syncQwenVocabularyTerms()
        }
    }

    private func wireActivePromptProvider() {
        llmCoordinator.activePromptProvider = { [weak self] in
            self?.correctionPromptStore?.activePrompt
        }
    }

    private func wirePromptModeHook() {
        recordingController.shouldDeferInsertionAfterTranscription = { [weak self] in
            self?.promptModeManager?.isEnabled == true
        }
    }

    /// Persiste um record no histórico e sincroniza `lastTranscription`
    /// entre os controllers (para que o LLM possa consumir o texto recém-gravado).
    private func persistRecordingRecord(
        text: String,
        modelName: String,
        duration: Double,
        targetAppName: String?,
        samples: [Float]?,
        origin: TranscriptionOrigin = .local,
        localOnly: Bool = false
    ) -> UUID? {
        if store?.requiresRecovery == true {
            errorMessage = "Histórico protegido. Copie o texto antes de fechar o app e confira os arquivos no Histórico."
        }
        let newID = store?.addRecord(
            text: text,
            modelName: modelName,
            duration: duration,
            targetAppName: targetAppName,
            samples: samples,
            origin: origin,
            localOnly: localOnly
        )
        // Sincroniza input do LLM
        llmCoordinator.lastTranscription = text
        llmCoordinator.lastTranscriptionRecordID = newID
        return newID
    }

    // MARK: - Inicialização do modelo ASR

    /// Carrega modelo ASR — chamado no startup do app.
    func initialize() async {
        guard !isLoadingModel, !isModelReady else { return }
        isLoadingModel = true
        defer { isLoadingModel = false }
        await recordingController.initialize()
        selectedASRModel = await transcriber.activeModel
        qwen3ASRState = await transcriber.qwen3ModelState()
        qwen3ModelSizeOnDisk = await transcriber.qwen3ModelSizeOnDisk()
        guard isModelReady else { return }

        // Aquece o Silero VAD em background (download pequeno na 1ª vez).
        // Falha não bloqueia nada: o trim cai para o caminho RMS.
        await speechVADTrimmer.prepare()

        // Reaplica o vocabulário persistido em background logo após o modelo
        // principal ficar pronto. Se o rescoring nativo falhar, o fallback em
        // Swift continua ativo no pipeline.
        do {
            try await applyVocabulary()
        } catch {
            // Não bloqueia o app na inicialização por falha do vocabulário.
        }
    }

    /// Pré-aquece o `AudioCapture` com o device prioritário atual.
    func toggleRecordingSource() { recordingController.toggleRecordingSource() }

    func warmUpAudioCapture() async {
        await recordingController.warmUpAudioCapture()
    }

    func coolDownAudioCapture() async {
        await recordingController.coolDownAudioCapture()
    }

    /// Agenda re-aquecimento do hot-window com debounce após eventos de rota/wake,
    /// compartilhando a mesma guarda de elegibilidade de `RecordingController.warmUpAudioCapture()`.
    func scheduleDebouncedWarmUpAudioCapture(delay: Duration? = nil) {
        recordingController.scheduleDebouncedWarmUpAudioCapture(delay: delay)
    }

    /// Re-cola ou copia a última transcrição via atalho global (`.repasteLastTranscription`).
    func repasteLastTranscription() {
        let candidate = lastTranscription.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = !candidate.isEmpty
            ? candidate
            : (store?.records.first?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
        guard !text.isEmpty else {
            showTransientNotice(
                OverlayNotice(message: "Nenhuma transcrição recente para re-colar.", kind: .warning),
                duration: .seconds(2.2)
            )
            return
        }
        TextInserter.captureRecordingTarget()
        if TextInserter.isClipboardOnlyMode() || !accessibilityGranted {
            textInserter.copyOnly(text)
            showTransientNotice(
                OverlayNotice(
                    message: "Última transcrição copiada para o clipboard.",
                    kind: .info,
                    symbolName: "doc.on.clipboard.fill"
                ),
                duration: .seconds(2.4)
            )
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let inserted = await self.textInserter.insert(text)
            if inserted {
                self.showTransientNotice(
                    OverlayNotice(
                        message: "Última transcrição re-colada.",
                        kind: .info,
                        symbolName: "doc.on.clipboard.fill"
                    ),
                    duration: .seconds(2.0)
                )
            } else if self.textInserter.clipboardChangedDuringPaste {
                self.errorMessage = "A área de transferência mudou. A transcrição está no histórico."
            } else {
                self.textInserter.copyOnly(text)
                self.errorMessage = ErrorMapper.friendlyMessage(for: ZSpeakUserError.pasteFailedCopiedToClipboard)
            }
        }
    }

    /// Re-transcreve um áudio WAV salvo no histórico usando o vocabulário e
    /// normalizador atuais, salvando o novo resultado vinculado ao registro original.
    func retranscribeHistoryRecord(_ record: TranscriptionRecord) async throws -> String {
        guard isModelReady else {
            throw ZSpeakUserError.asrModelNotReady
        }
        guard let audioURL = store?.audioURL(for: record) else {
            throw AudioFileTranscriber.TranscriberError.audioLoadFailed("Áudio WAV não encontrado em disco.")
        }
        let preparedAudio = try await Self.loadAndFilterAudioForRetranscription(from: audioURL)
        let vadTrimmed = await speechVADTrimmer.trimForASR(preparedAudio.filtered)
        let asrSamples = await Self.normalizeAndPrepareAudioForASR(
            vadTrimmed: vadTrimmed,
            filtered: preparedAudio.filtered,
            rawSamples: preparedAudio.rawSamples
        )

        let categories = FocusedAppContext.categories(
            forBundleID: nil,
            appName: record.targetAppName
        )
        let scope: VocabularyEntryContext = categories.contains(.dev) ? .dev : .global
        let rawText = try await transcriber.transcribe(asrSamples, vocabularyScope: scope)
        let outcome = vocabularyStore?.applyReplacementsWithMetadata(to: rawText, categories: categories)
        var finalText = outcome?.text ?? rawText
        if TextNormalizationSettings.isEnabled() {
            finalText = PTBRTextNormalizer.normalize(
                finalText,
                options: .init(
                    convertNumbers: true,
                    capitalizeSentences: !categories.contains(.dev),
                    protectedRanges: outcome?.replacedRanges ?? [],
                    protectedTokens: vocabularyStore?.caseSensitiveProtectedTerms(categories: categories) ?? []
                )
            )
        }
        finalText = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !finalText.isEmpty else {
            throw ZSpeakUserError.noSpeechDetected
        }

        let newID = store?.addRecord(
            text: finalText,
            modelName: "\(activeASRModelName) (re-transcrição)",
            duration: record.duration,
            targetAppName: record.targetAppName,
            samples: nil,
            sourceRecordID: record.id,
            origin: record.origin,
            localOnly: record.localOnly
        )
        lastTranscription = finalText
        lastTranscriptionRecordID = newID
        textInserter.copyOnly(finalText)
        return finalText
    }

    /// Lê o WAV, decodifica e aplica high-pass fora do `@MainActor`.
    nonisolated static func loadAndFilterAudioForRetranscription(
        from audioURL: URL
    ) async throws -> (rawSamples: [Float], filtered: [Float]) {
        try await Task.detached(priority: .userInitiated) {
            let data = try Data(contentsOf: audioURL)
            let rawSamples = try BenchmarkStore.decodeWAV(data)
            guard !rawSamples.isEmpty else {
                throw AudioFileTranscriber.TranscriberError.emptyAudio
            }
            let filtered = SpeechSignalConditioner.highPassIfEnabled(rawSamples)
            return (rawSamples, filtered)
        }.value
    }

    /// Aplica trim de fallback (RMS), normalização de loudness e padding fora do `@MainActor`.
    nonisolated static func normalizeAndPrepareAudioForASR(
        vadTrimmed: SpeechTrimResult?,
        filtered: [Float],
        rawSamples: [Float]
    ) async -> [Float] {
        await Task.detached(priority: .userInitiated) {
            let trimmed = vadTrimmed ?? SpeechSampleTrimmer.trimForASR(filtered)
            let conditioned = SpeechSignalConditioner.normalizingLoudnessIfEnabled(trimmed)
            return AudioFileTranscriber.prepareSamplesForASR(
                conditioned.samples.isEmpty ? rawSamples : conditioned.samples,
                addBoundaryPadding: true
            )
        }.value
    }

    // MARK: - Audio level (UI)

    /// Leitura SÍNCRONA (sem hop de executor) — a waveform faz pull a cada
    /// 45 ms e qualquer `await` aqui disputa o pool cooperativo com o ASR do
    /// preview ao vivo, congelando a animação durante a fala.
    nonisolated func currentAudioLevel() -> Float {
        recordingController.currentAudioLevel()
    }

    /// Clipping recente na captação (aviso "mic muito alto" no overlay).
    nonisolated func isMicClipping() -> Bool {
        recordingController.isInputClipping()
    }

    // MARK: - Transcrição bruta (benchmark / arquivo)

    /// Expõe transcrição para uso externo (benchmark).
    func transcribe(_ samples: [Float]) async throws -> String {
        try await recordingController.transcribe(samples)
    }

    /// Transcreve um arquivo de áudio (qualquer formato suportado).
    func transcribeFile(
        url: URL,
        mode: AudioFileTranscriber.Mode,
        numSpeakers: Int? = nil,
        onProgress: @escaping @MainActor (FileTranscriptionPhase) -> Void
    ) async throws -> FileTranscriptionResult {
        let outcome = try await fileCoordinator.transcribeFile(
            url: url,
            mode: mode,
            numSpeakers: numSpeakers,
            localOnly: UserDefaults.standard.bool(forKey: "filesLocalOnly"),
            onProgress: onProgress
        )
        // Sincroniza estado do façade com o que o LLM vai consumir
        lastTranscription = outcome.result.text
        lastTranscriptionRecordID = outcome.recordID
        return outcome.result
    }

    func updateSpeakerNames(recordID: UUID, names: [String: String]) {
        fileCoordinator.updateSpeakerNames(recordID: recordID, names: names)
    }

    // MARK: - Toggle de gravação (delegam)

    func toggleRecording() { recordingController.toggleRecording() }
    func startRecordingIfIdle() { recordingController.startRecordingIfIdle() }
    func stopRecordingIfActive() { recordingController.stopRecordingIfActive() }
    func cancelRecording() { recordingController.cancelRecording() }

    // MARK: - LLM (delegam)

    func applyPrompt() { llmCoordinator.applyPrompt() }
    func applyPromptFromClipboard() { llmCoordinator.applyPromptFromClipboard() }
    func applyPromptToTextInput(_ raw: String) { llmCoordinator.applyPromptToTextInput(raw) }
    func applyPromptToFileText(_ raw: String, prompt: CorrectionPrompt? = nil, sourceRecordID: UUID? = nil) {
        llmCoordinator.applyPromptToFileText(raw, prompt: prompt, sourceRecordID: sourceRecordID)
    }
    func applyPromptToLast(_ prompt: CorrectionPrompt) { llmCoordinator.applyPromptToLast(prompt) }

    func translateSelection() { selectionTranslationCoordinator.translateSelection() }
    func toggleSelectionLookupMode() {
        selectionTranslationCoordinator.toggleAmbientLookupEnabled()
    }
    func setSelectionLookupModeEnabled(_ enabled: Bool) {
        selectionTranslationCoordinator.setAmbientLookupEnabled(enabled)
    }

    @discardableResult
    func dismissSelectionTranslation() -> Bool { selectionTranslationCoordinator.dismiss() }

    func selectedLLMModel() async -> LLMModelOption { await llmCoordinator.selectedModel() }
    func selectLLMModel(id: String) async -> LLMCorrectionManager.ModelState { await llmCoordinator.selectModel(id: id) }
    func downloadLLMModel() async -> LLMCorrectionManager.ModelState { await llmCoordinator.downloadModel() }
    func llmDownloadProgressSnapshot() async -> LLMDownloadProgressSnapshot? {
        await llmCoordinator.downloadProgressSnapshot()
    }
    func cancelLLMModelDownload() async { await llmCoordinator.cancelDownloadAndCleanup() }
    func llmModelState() async -> LLMCorrectionManager.ModelState { await llmCoordinator.modelState() }
    func loadLLMModel() async -> LLMCorrectionManager.ModelState { await llmCoordinator.loadModel() }
    func preloadLLMAndKeepAlive() { llmCoordinator.preloadAndKeepAlive() }
    func releaseLLMKeepAlive() { llmCoordinator.releaseKeepAlive() }
    func removeLLMModel() async { await llmCoordinator.removeModel() }
    func removeLLMModel(id: String) async { await llmCoordinator.removeModel(id: id) }
    func llmModelSizeOnDisk() async -> Int64? { await llmCoordinator.modelSizeOnDisk() }
    func cachedLLMModelsOnDisk() async -> [LLMCorrectionManager.CachedModelInfo] {
        await llmCoordinator.cachedModelsOnDisk()
    }

    // MARK: - Seleção de modelo ASR (Parakeet Ultra / Qwen3-ASR 1.7B)

    /// Atualiza o estado em memória do modelo Qwen3-ASR 1.7B (cache/tamanho/seleção).
    func refreshASRModelMetadata() async {
        selectedASRModel = await transcriber.activeModel
        qwen3ASRState = await transcriber.qwen3ModelState()
        qwen3DownloadProgress = await transcriber.qwen3DownloadProgress()
        qwen3ModelSizeOnDisk = await transcriber.qwen3ModelSizeOnDisk()
    }

    /// Alterna entre Parakeet Ultra e Qwen3-ASR 1.7B.
    /// Quando `downloadIfNeeded` é `true` e o Qwen3-ASR ainda não foi baixado,
    /// inicia o download e ativa automaticamente ao concluir.
    func selectASRModel(_ option: ASRModelOption, downloadIfNeeded: Bool = false) async {
        guard !isSwitchingASRModel else { return }
        guard state == .idle else {
            showTransientNotice(
                OverlayNotice(
                    message: "Aguarde a gravação terminar para trocar o modelo.",
                    kind: .warning,
                    symbolName: "waveform"
                ),
                duration: .seconds(2.4)
            )
            return
        }

        if option == selectedASRModel {
            if option == .qwen3ASR1_7B, case .downloaded = qwen3ASRState {
                // Garante carregamento caso estivesse descarregado em disco.
            } else {
                return
            }
        }

        if option == .qwen3ASR1_7B {
            let currentState = await transcriber.qwen3ModelState()
            if !currentState.isUsableOrDownloaded {
                if downloadIfNeeded {
                    showTransientNotice(
                        OverlayNotice(
                            message: "Baixando Qwen3-ASR 1.7B (~2,47 GB)…",
                            kind: .info,
                            symbolName: "arrow.down.circle"
                        ),
                        duration: .seconds(3.0)
                    )
                    await downloadQwen3ASRModel(activateAfterDownload: true)
                    return
                } else {
                    errorMessage = "Baixe o Qwen3-ASR 1.7B antes de selecioná-lo."
                    return
                }
            }
        }

        isSwitchingASRModel = true
        defer { isSwitchingASRModel = false }

        do {
            try await transcriber.selectModel(option)
            selectedASRModel = await transcriber.activeModel
            qwen3ASRState = await transcriber.qwen3ModelState()
            qwen3ModelSizeOnDisk = await transcriber.qwen3ModelSizeOnDisk()
            if selectedASRModel == .qwen3ASR1_7B {
                await syncQwenVocabularyTerms()
            }
            showTransientNotice(
                OverlayNotice(
                    message: "Modelo: \(selectedASRModel.displayName)",
                    kind: .info,
                    symbolName: "cpu"
                ),
                duration: .seconds(2.4)
            )
        } catch is CancellationError {
            await refreshASRModelMetadata()
        } catch {
            await refreshASRModelMetadata()
            errorMessage = "Não foi possível trocar para \(option.displayName): \(ErrorMapper.friendlyMessage(for: error))"
        }
    }

    /// Baixa o Qwen3-ASR 1.7B do Hugging Face (~2,47 GB) e o deixa pronto para uso.
    func downloadQwen3ASRModel(activateAfterDownload: Bool = false) async {
        do {
            try await transcriber.downloadQwen3Model()
            qwen3ASRState = await transcriber.qwen3ModelState()
            qwen3ModelSizeOnDisk = await transcriber.qwen3ModelSizeOnDisk()
            if activateAfterDownload && state == .idle {
                isSwitchingASRModel = true
                defer { isSwitchingASRModel = false }
                try await transcriber.selectModel(.qwen3ASR1_7B)
                selectedASRModel = await transcriber.activeModel
                await syncQwenVocabularyTerms()
                showTransientNotice(
                    OverlayNotice(
                        message: "Modelo: \(selectedASRModel.displayName)",
                        kind: .info,
                        symbolName: "cpu"
                    ),
                    duration: .seconds(2.4)
                )
            } else if activateAfterDownload {
                showTransientNotice(
                    OverlayNotice(
                        message: "Qwen3-ASR 1.7B baixado e pronto para uso.",
                        kind: .info,
                        symbolName: "cpu"
                    ),
                    duration: .seconds(2.8)
                )
            }
        } catch is CancellationError {
            await refreshASRModelMetadata()
        } catch {
            await refreshASRModelMetadata()
            errorMessage = "Falha ao baixar Qwen3-ASR 1.7B: \(ErrorMapper.friendlyMessage(for: error))"
        }
    }

    func cancelQwen3ASRDownload() async {
        do {
            try await transcriber.cancelQwen3Download()
        } catch {
            errorMessage = "Não foi possível cancelar o download: \(ErrorMapper.friendlyMessage(for: error))"
        }
        await refreshASRModelMetadata()
    }

    func removeQwen3ASRModel() async {
        guard !isSwitchingASRModel else { return }
        guard state == .idle else {
            showTransientNotice(
                OverlayNotice(
                    message: "Aguarde a gravação terminar para remover o modelo.",
                    kind: .warning,
                    symbolName: "waveform"
                ),
                duration: .seconds(2.4)
            )
            return
        }
        isSwitchingASRModel = true
        defer { isSwitchingASRModel = false }
        selectedASRModel = .parakeetUltra
        do {
            try await transcriber.deleteQwen3Model()
            await refreshASRModelMetadata()
            showTransientNotice(
                OverlayNotice(
                    message: "Qwen3-ASR 1.7B removido. Modelo ativo: \(selectedASRModel.displayName).",
                    kind: .info,
                    symbolName: "trash"
                ),
                duration: .seconds(2.4)
            )
        } catch {
            await refreshASRModelMetadata()
            errorMessage = "Não foi possível remover Qwen3-ASR 1.7B: \(ErrorMapper.friendlyMessage(for: error))"
        }
    }

    // MARK: - Vocabulário

    private func syncQwenVocabularyTerms() async {
        let globalTerms = vocabularyStore?.entries
            .filter { $0.isEnabled && $0.context == .global }
            .map(\.term) ?? []
        let devTerms = vocabularyStore?.entries
            .filter { $0.isEnabled && ($0.context == .global || $0.context == .dev) }
            .map(\.term) ?? []
        await transcriber.configureQwenVocabularyTerms(global: globalTerms, development: devTerms)
    }

    /// Aplica o vocabulário persistido tanto no rescoring nativo do decoder
    /// quanto no fallback em Swift usado pelo pipeline pós-transcrição.
    func applyVocabulary() async throws {
        wireVocabularyHook()
        await syncQwenVocabularyTerms()

        guard isModelReady else { return }

        try await transcriber.configureVocabulary(
            global: vocabularyStore?.buildVocabularyContext(categories: [.global]),
            development: vocabularyStore?.buildVocabularyContext()
        )
    }
}
