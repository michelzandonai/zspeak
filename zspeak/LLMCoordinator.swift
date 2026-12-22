import Foundation
import AppKit
import os

private let logger = Logger(subsystem: "com.zspeak", category: "LLMCoordinator")

/// Modo de entrega do resultado gerado pelo LLM.
enum LLMDeliveryMode: Sendable, Equatable {
    /// Substitui o último texto colado no app externo (fluxo de ditado ao vivo).
    case replaceLastPaste
    /// Apenas atualiza `lastLLMResult` e copia para o clipboard (sem enviar backspaces
    /// nem tentar colar no app em foco — usado para entrada manual, clipboard e arquivos).
    case copyToClipboardOnly
}

/// Coordena o pipeline de correção pós-transcrição via LLM local.
///
/// Responsabilidades:
/// - Download / load / delete do modelo (via `LLMCorrecting`)
/// - Keep-alive (evita unload durante Modo Prompt)
/// - Aplicação de prompts (arbitrário, clipboard, arquivo, última transcrição)
/// - Polimento automático opcional em ditados longos (`>= 15s`, desligado por padrão)
/// - Injeção de contexto (termos do vocabulário + app focado) e reaplicação pós-LLM
/// - Integração segura com `TextInserter` (com fallback para clipboard + erro visível)
/// - Persistência da correção no histórico (via hook)
@MainActor
@Observable
final class LLMCoordinator {

    // MARK: - Constantes de preferência

    static let autoCorrectionEnabledKey = "llmCorrectionEnabled"
    static let autoCorrectionMinDurationKey = "llmAutoCorrectionMinDurationSeconds"
    static let defaultAutoCorrectionMinDurationSeconds: TimeInterval = 15.0

    // MARK: - Estado público observável

    /// True enquanto uma correção está sendo aplicada.
    var isApplyingPrompt: Bool = false

    /// Texto parcial recebido do LLM (streaming) ou final.
    var lastLLMResult: String?

    /// Nome do prompt usado na última/atual correção.
    var lastLLMPromptName: String?

    /// Último texto que foi transcrito ou colado — serve de input para o LLM.
    var lastTranscription: String = ""

    /// UUID do record de transcrição linkado ao input — usado como `sourceRecordID`
    /// no novo record criado pela correção.
    var lastTranscriptionRecordID: UUID?

    /// Erro persistido para a UI mostrar. Notifica o façade via callback para
    /// manter uma única fonte de verdade compartilhada com `RecordingController`.
    var errorMessage: String? {
        didSet { onErrorMessageChange?(errorMessage) }
    }

    /// Callback do façade para sincronizar `AppState.errorMessage`.
    var onErrorMessageChange: (@MainActor (String?) -> Void)?

    /// Setado externamente pelo `AppState`.
    var accessibilityGranted: Bool = false

    /// Polimento automático opcional apenas em ditados longos (`>= autoCorrectionMinDurationSeconds`).
    /// Desligado por padrão para preservar latência zero nos ditados curtos.
    var llmCorrectionEnabled: Bool {
        didSet { userDefaults.set(llmCorrectionEnabled, forKey: Self.autoCorrectionEnabledKey) }
    }

    /// Duração mínima (em segundos) para acionar o polimento automático quando `llmCorrectionEnabled == true`.
    var autoCorrectionMinDurationSeconds: TimeInterval {
        didSet {
            let clamped = max(1.0, autoCorrectionMinDurationSeconds)
            if clamped != autoCorrectionMinDurationSeconds {
                autoCorrectionMinDurationSeconds = clamped
            }
            userDefaults.set(clamped, forKey: Self.autoCorrectionMinDurationKey)
        }
    }

    // MARK: - Dependências injetadas

    private let llmManager: any LLMCorrecting
    private let textInserter: any TextInserting
    @ObservationIgnored
    private let userDefaults: UserDefaults

    /// Fornecido pelo `AppState`: acesso ao prompt atualmente ativo no store.
    var activePromptProvider: (@MainActor () -> CorrectionPrompt?)?

    /// Fornecido pelo `AppState`: persiste o record do LLM no histórico,
    /// ligando-o ao record original via `sourceRecordID`.
    var persistLLMResult: (@MainActor (_ text: String, _ modelName: String, _ targetAppName: String?, _ sourceRecordID: UUID?) -> Void)?

    /// Fornecido pelo `AppState`: lista compacta dos termos customizados do vocabulário
    /// ativos para o contexto atual (injetados no prompt do LLM).
    var vocabularyTermsProvider: (@MainActor () -> [String])?

    /// Fornecido pelo `AppState`: nome e classificação `.dev` do app alvo em foco.
    var focusedAppContextProvider: (@MainActor () -> (appName: String?, isDevContext: Bool))?

    /// Fornecido pelo `AppState`: reaplica substituições de vocabulário na saída do LLM
    /// para garantir que grafias customizadas não sejam desfeitas pelo modelo.
    var postProcessLLMOutput: (@MainActor (String) -> String)?

    // MARK: - Tasks

    private var llmCorrectionTask: Task<Void, Never>?
    private var llmCorrectionRunID: UUID?
    private var llmWatchdogTask: Task<Void, Never>?

    /// Tempo máximo de uma correção antes do watchdog cancelar.
    private nonisolated static let correctionTimeoutSeconds: Int = 120

    /// Timeout proporcional ao output esperado.
    nonisolated static func correctionTimeout(forMaxTokens maxTokens: Int) -> Int {
        max(correctionTimeoutSeconds, maxTokens / 20)
    }

    // MARK: - Init

    init(
        llmManager: any LLMCorrecting,
        textInserter: any TextInserting,
        userDefaults: UserDefaults = .standard
    ) {
        self.llmManager = llmManager
        self.textInserter = textInserter
        self.userDefaults = userDefaults

        self.llmCorrectionEnabled = userDefaults.bool(forKey: Self.autoCorrectionEnabledKey)
        if userDefaults.object(forKey: Self.autoCorrectionMinDurationKey) != nil {
            let stored = userDefaults.double(forKey: Self.autoCorrectionMinDurationKey)
            self.autoCorrectionMinDurationSeconds = stored >= 1.0 ? stored : Self.defaultAutoCorrectionMinDurationSeconds
        } else {
            self.autoCorrectionMinDurationSeconds = Self.defaultAutoCorrectionMinDurationSeconds
        }
    }

    // MARK: - Polimento automático (ditados longos >= 15s)

    /// Indica se o ditado atual é elegível para polimento automático via LLM.
    /// Exige `llmCorrectionEnabled == true`, duração `>= autoCorrectionMinDurationSeconds`
    /// e um prompt ativo configurado.
    func shouldAutoPolish(duration: TimeInterval) -> Bool {
        guard llmCorrectionEnabled else { return false }
        guard duration >= autoCorrectionMinDurationSeconds else { return false }
        return activePromptProvider?() != nil
    }

    /// Timeout máximo do polimento automático (em segundos) para impedir que um
    /// travamento do MLX bloqueie a entrega da transcrição ASR ao usuário.
    static var autoPolishTimeoutSeconds: TimeInterval = 30.0

    /// Guarda de razão de comprimento para impedir que `autoPolish` resuma demais
    /// ou alucine expansões grandes sobre o texto ditado.
    nonisolated static func isAcceptableAutoPolishLength(
        input: String,
        output: String,
        minRatio: Double = 0.35,
        maxRatio: Double = 2.0
    ) -> Bool {
        let inCount = input.trimmingCharacters(in: .whitespacesAndNewlines).count
        let outCount = output.trimmingCharacters(in: .whitespacesAndNewlines).count
        guard inCount > 0, outCount > 0 else { return false }
        if inCount < 20 {
            return outCount <= max(40, Int((Double(inCount) * maxRatio).rounded(.up)))
        }
        let ratio = Double(outCount) / Double(inCount)
        return ratio >= minRatio && ratio <= maxRatio
    }

    /// Executa polimento automático via LLM caso o ditado atinja o threshold configurado
    /// e o modelo local esteja disponível (`.ready` ou `.downloaded`).
    ///
    /// Participa do mesmo controle de `llmCorrectionTask` / `llmCorrectionRunID` / watchdog
    /// de `applyPromptToLast`, evitando corridas de estado e garantindo timeout seguro.
    /// Retorna o texto polido em caso de sucesso, ou `nil` quando não elegível / indisponível /
    /// cancelado / timeout / erro — preservando a transcrição ASR original.
    func autoPolishIfEligible(
        text: String,
        duration: TimeInterval,
        recordID: UUID? = nil,
        targetAppName: String? = nil
    ) async -> String? {
        guard shouldAutoPolish(duration: duration),
              let prompt = activePromptProvider?() else {
            return nil
        }

        let trimmedInput = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInput.isEmpty else { return nil }

        let currentState = await llmManager.modelState
        switch currentState {
        case .ready, .downloaded:
            break
        case .notDownloaded, .downloading, .loading, .error:
            logger.debug("autoPolishIfEligible: modelo LLM indisponível (\(String(describing: currentState))) — mantendo texto ASR")
            return nil
        }

        // Cancela qualquer execução anterior e registra runID dedicado para evitar corridas
        llmCorrectionTask?.cancel()
        llmWatchdogTask?.cancel()
        let runID = UUID()
        llmCorrectionRunID = runID

        isApplyingPrompt = true
        lastLLMPromptName = prompt.name
        lastLLMResult = ""

        let effectiveSystemPrompt = buildEffectiveSystemPrompt(for: prompt)
        let maxTokens = LLMGenerationProfile.scaledCorrectionMaxTokens(
            forInputCharacterCount: trimmedInput.count
        )
        let timeoutSeconds = max(0.05, Self.autoPolishTimeoutSeconds)
        let partialThrottler = OSAllocatedUnfairLock(initialState: LLMCorrectionManager.PartialUpdateThrottler())

        let workerTask = Task<String?, Never> { [weak self, llmManager] in
            do {
                let corrected = try await llmManager.correct(
                    text: trimmedInput,
                    systemPrompt: effectiveSystemPrompt,
                    maxTokens: maxTokens,
                    onPartial: { [weak self] partial in
                        guard partialThrottler.withLock({ $0.shouldEmit() }) else { return }
                        Task { @MainActor in
                            guard let self, self.llmCorrectionRunID == runID else { return }
                            self.lastLLMResult = partial
                        }
                    }
                )
                if Task.isCancelled { return nil }
                guard let self, self.llmCorrectionRunID == runID else { return nil }

                let selectedModel = await self.llmManager.selectedModel
                if Task.isCancelled { return nil }
                guard self.llmCorrectionRunID == runID else { return nil }

                let finalOutput = self.applyPostProcessing(to: corrected, modelID: selectedModel.id)
                guard !finalOutput.isEmpty else { return nil }
                guard Self.isAcceptableAutoPolishLength(input: trimmedInput, output: finalOutput) else {
                    logger.warning("autoPolishIfEligible: saída fora da razão 0.35x..2.0x (\(finalOutput.count)/\(trimmedInput.count) chars) — mantendo texto ASR")
                    return nil
                }

                self.persistLLMResult?(
                    finalOutput,
                    "LLM \(selectedModel.shortName): \(prompt.name)",
                    targetAppName ?? TextInserter.previousApp?.localizedName,
                    recordID
                )
                self.lastLLMResult = finalOutput
                self.lastLLMPromptName = prompt.name
                logger.info("Polimento automático '\(prompt.name)' aplicado (\(String(format: "%.1f", duration))s, \(finalOutput.count) chars)")
                return finalOutput
            } catch is CancellationError {
                logger.debug("autoPolishIfEligible cancelado")
                return nil
            } catch {
                logger.error("autoPolishIfEligible falhou: \(error.localizedDescription)")
                return nil
            }
        }

        // O cancelamento de uma predição em andamento é cooperativo. Fecha o
        // canal imediatamente para liberar o ditado mesmo se o modelo demorar.
        let (stream, continuation) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let cancellationHandle = Task<Void, Never> {
            await withTaskCancellationHandler {
                if let output = await workerTask.value, !Task.isCancelled {
                    continuation.yield(output)
                }
                continuation.finish()
            } onCancel: {
                workerTask.cancel()
                continuation.finish()
            }
        }
        llmCorrectionTask = cancellationHandle
        llmWatchdogTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            guard !Task.isCancelled else { return }
            guard let self, self.llmCorrectionRunID == runID else { return }
            cancellationHandle.cancel()
            logger.error("autoPolishIfEligible: watchdog disparou após \(timeoutSeconds)s — mantendo texto ASR")
        }

        var iterator = stream.makeAsyncIterator()
        let polishedOutput = await iterator.next()
        if Task.isCancelled { cancellationHandle.cancel() }

        guard llmCorrectionRunID == runID else { return nil }
        if polishedOutput == nil { lastLLMResult = nil }
        isApplyingPrompt = false
        llmCorrectionRunID = nil
        llmCorrectionTask = nil
        llmWatchdogTask?.cancel()
        llmWatchdogTask = nil

        return Task.isCancelled ? nil : polishedOutput
    }

    // MARK: - Aplicação de prompts

    /// Aplica o prompt ativo (configurado em `CorrectionPromptStore`) na última transcrição.
    func applyPrompt() {
        guard let prompt = activePromptProvider?() else {
            errorMessage = "Nenhum prompt ativo."
            return
        }
        applyPromptToLast(prompt, deliveryMode: .replaceLastPaste)
    }

    /// Usa o texto atual do clipboard como input do LLM e aplica o prompt ativo
    /// sem acionar `replaceLastPaste`.
    func applyPromptFromClipboard() {
        guard let raw = NSPasteboard.general.string(forType: .string) else {
            errorMessage = "Clipboard vazio."
            return
        }
        applyPromptToTextInput(raw)
    }

    /// Aplica o prompt ativo num texto arbitrário fornecido pelo usuário (TextInputBlock/clipboard).
    /// Zera `lastPastedCount` e usa `.copyToClipboardOnly` — NUNCA envia backspaces
    /// (`replaceLastPaste`) para o app em foco.
    func applyPromptToTextInput(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            errorMessage = "Texto vazio."
            return
        }
        guard let prompt = activePromptProvider?() else {
            errorMessage = "Nenhum prompt ativo."
            return
        }

        // Entrada manual/clipboard nunca deve substituir um paste anterior via Backspace
        TextInserter.resetLastPaste()
        lastTranscription = text
        lastTranscriptionRecordID = nil
        lastLLMResult = nil
        lastLLMPromptName = nil
        applyPromptToLast(prompt, deliveryMode: .copyToClipboardOnly)
    }

    /// Aplica um prompt (ou o prompt ativo) sobre o texto transcrito de um arquivo de áudio.
    /// Zera `lastPastedCount` e entrega apenas via `lastLLMResult` + clipboard (sem tentar
    /// colar ou enviar backspaces na janela do próprio zspeak).
    func applyPromptToFileText(_ raw: String, prompt: CorrectionPrompt? = nil, sourceRecordID: UUID? = nil) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            errorMessage = "Texto do arquivo vazio."
            return
        }
        guard let targetPrompt = prompt ?? activePromptProvider?() else {
            errorMessage = "Nenhum prompt ativo."
            return
        }

        TextInserter.resetLastPaste()
        lastTranscription = text
        lastTranscriptionRecordID = sourceRecordID
        lastLLMResult = nil
        lastLLMPromptName = nil
        applyPromptToLast(targetPrompt, deliveryMode: .copyToClipboardOnly)
    }

    /// Aplica um prompt específico na última transcrição.
    ///
    /// Se já existe uma correção LLM em andamento, ela é cancelada antes de
    /// iniciar a nova — evita que dois streams compitam pelo `lastLLMResult`
    /// e pelo clipboard.
    func applyPromptToLast(
        _ prompt: CorrectionPrompt,
        deliveryMode: LLMDeliveryMode = .replaceLastPaste
    ) {
        guard !lastTranscription.isEmpty else {
            errorMessage = "Nenhuma transcrição para processar."
            return
        }

        llmCorrectionTask?.cancel()
        llmWatchdogTask?.cancel()
        let runID = UUID()
        llmCorrectionRunID = runID

        // NÃO sobrescreve `TextInserter.previousApp` quando ele já aponta para o app
        // de destino do ditado (evita sobrescrever com o próprio zspeak ao clicar no overlay).
        // Só captura o app em foco se ainda não houver `previousApp` salvo e se não for o próprio zspeak.
        if deliveryMode == .replaceLastPaste, TextInserter.previousApp == nil {
            let frontmost = NSWorkspace.shared.frontmostApplication
            let selfPID = ProcessInfo.processInfo.processIdentifier
            if let frontmost, frontmost.processIdentifier != selfPID {
                TextInserter.previousApp = frontmost
            }
        }

        isApplyingPrompt = true
        errorMessage = nil
        lastLLMResult = ""
        lastLLMPromptName = prompt.name
        let originalID = lastTranscriptionRecordID
        let originalText = lastTranscription
        let effectiveSystemPrompt = buildEffectiveSystemPrompt(for: prompt)

        // Escala maxTokens com o tamanho do input (com folga extra para prompts de reescrita).
        let maxTokens = LLMGenerationProfile.scaledCorrectionMaxTokens(
            forInputCharacterCount: originalText.count,
            minimum: 512,
            multiplierNumerator: 2,
            multiplierDenominator: 1,
            headroom: 128
        )
        let partialThrottler = OSAllocatedUnfairLock(initialState: LLMCorrectionManager.PartialUpdateThrottler())

        // Watchdog: cancela a correção travada e libera o estado da UI.
        let timeoutSeconds = Self.correctionTimeout(forMaxTokens: maxTokens)
        llmWatchdogTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            guard !Task.isCancelled else { return }
            guard let self, self.llmCorrectionRunID == runID else { return }
            self.llmCorrectionTask?.cancel()
            self.errorMessage = "A correção demorou mais de \(timeoutSeconds)s e foi cancelada. O texto original foi mantido."
            logger.error("applyPromptToLast: watchdog disparou após \(timeoutSeconds)s")
        }

        llmCorrectionTask = Task { [weak self, llmManager] in
            defer {
                if let self, self.llmCorrectionRunID == runID {
                    self.isApplyingPrompt = false
                    self.llmCorrectionRunID = nil
                    self.llmCorrectionTask = nil
                    self.llmWatchdogTask?.cancel()
                    self.llmWatchdogTask = nil
                }
            }
            do {
                let corrected = try await llmManager.correct(
                    text: originalText,
                    systemPrompt: effectiveSystemPrompt,
                    maxTokens: maxTokens,
                    onPartial: { [weak self] partial in
                        guard partialThrottler.withLock({ $0.shouldEmit() }) else { return }
                        Task { @MainActor in
                            guard let self else { return }
                            guard self.llmCorrectionRunID == runID else { return }
                            self.lastLLMResult = partial
                        }
                    }
                )

                if Task.isCancelled { return }
                guard let self, self.llmCorrectionRunID == runID else { return }

                let selectedModel = await self.llmManager.selectedModel
                guard !Task.isCancelled, self.llmCorrectionRunID == runID else { return }

                let trimmed = self.applyPostProcessing(to: corrected, modelID: selectedModel.id)
                if !trimmed.isEmpty {

                    switch deliveryMode {
                    case .replaceLastPaste:
                        if self.accessibilityGranted {
                            let replaced = await self.textInserter.replaceLastPaste(trimmed)
                            guard !Task.isCancelled, self.llmCorrectionRunID == runID else { return }
                            if !replaced && self.textInserter.clipboardChangedDuringPaste {
                                self.errorMessage = "A área de transferência mudou. A correção está disponível no zspeak."
                            } else if !replaced {
                                self.textInserter.copyToClipboard(trimmed)
                                self.errorMessage = "Não foi possível substituir automaticamente no app ativo. Texto corrigido copiado para o clipboard."
                                logger.warning("applyPromptToLast: replaceLastPaste retornou false — fallback para clipboard")
                            }
                        } else {
                            self.textInserter.copyToClipboard(trimmed)
                            self.errorMessage = "Texto corrigido copiado para o clipboard. Ative Acessibilidade para substituir automaticamente."
                        }
                    case .copyToClipboardOnly:
                        self.textInserter.copyToClipboard(trimmed)
                    }

                    self.persistLLMResult?(
                        trimmed,
                        "LLM \(selectedModel.shortName): \(prompt.name)",
                        deliveryMode == .replaceLastPaste ? TextInserter.previousApp?.localizedName : nil,
                        originalID
                    )

                    self.lastLLMResult = trimmed
                    self.lastLLMPromptName = prompt.name
                    logger.info("Prompt '\(prompt.name)' aplicado (\(String(describing: deliveryMode))): \(trimmed.count) chars")
                } else {
                    self.errorMessage = "LLM retornou vazio."
                }
            } catch is CancellationError {
                logger.debug("applyPromptToLast cancelado")
            } catch {
                if !Task.isCancelled, let self, self.llmCorrectionRunID == runID {
                    let friendly = ErrorMapper.friendlyMessage(for: error)
                    self.errorMessage = "Erro ao aplicar prompt: \(friendly)"
                    logger.error("applyPromptToLast falhou: \(error.localizedDescription)")
                }
            }
        }
    }

    /// Cancela a correção em andamento sem aplicar o resultado.
    func cancelActiveCorrection() {
        guard llmCorrectionTask != nil || llmCorrectionRunID != nil else { return }
        llmCorrectionTask?.cancel()
        llmWatchdogTask?.cancel()
        llmCorrectionTask = nil
        llmWatchdogTask = nil
        llmCorrectionRunID = nil
        isApplyingPrompt = false
        logger.info("cancelActiveCorrection: correção descartada por nova gravação")
    }

    // MARK: - Composição de Contexto e Pós-processamento

    private func buildEffectiveSystemPrompt(for prompt: CorrectionPrompt) -> String {
        let terms = vocabularyTermsProvider?() ?? []
        let appContext = focusedAppContextProvider?()
        let focusedName = appContext?.appName ?? TextInserter.previousApp?.localizedName
        let isDev = appContext?.isDevContext ?? false

        let context = LLMCorrectionContext(
            promptID: prompt.id,
            vocabularyTerms: terms,
            focusedAppName: focusedName,
            isDevContext: isDev
        )
        return LLMCorrectionManager.composeSystemPrompt(
            basePrompt: prompt.systemPrompt,
            context: context
        )
    }

    private func applyPostProcessing(to rawOutput: String, modelID: String) -> String {
        let sanitized = LLMCorrectionManager.sanitizedLLMOutput(
            rawOutput,
            stripOrphanCloseThink: LLMGenerationProfile.supportsThinkingToggle(modelID: modelID)
        )
        let withVocabulary = postProcessLLMOutput?(sanitized) ?? sanitized
        return withVocabulary.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Gerenciamento do modelo

    func selectedModel() async -> LLMModelOption {
        await llmManager.selectedModel
    }

    func selectModel(id: String) async -> LLMCorrectionManager.ModelState {
        await llmManager.selectModel(id: id)
    }

    func downloadModel() async -> LLMCorrectionManager.ModelState {
        do {
            try await llmManager.downloadModel()
        } catch is CancellationError {
            logger.debug("Download do modelo LLM cancelado")
        } catch {
            errorMessage = "Erro no download do modelo LLM: \(ErrorMapper.friendlyMessage(for: error))"
            logger.error("Erro no download do modelo LLM: \(error.localizedDescription)")
        }
        return await llmManager.modelState
    }

    func downloadProgressSnapshot() async -> LLMDownloadProgressSnapshot? {
        await llmManager.downloadProgressSnapshot()
    }

    func cancelDownloadAndCleanup() async {
        do {
            try await llmManager.cancelDownloadAndCleanup()
        } catch {
            logger.error("Erro ao cancelar download do modelo LLM: \(error.localizedDescription)")
        }
    }

    func modelState() async -> LLMCorrectionManager.ModelState {
        await llmManager.modelState
    }

    func loadModel() async -> LLMCorrectionManager.ModelState {
        do {
            try await llmManager.loadModel()
        } catch {
            errorMessage = "Erro ao carregar modelo LLM: \(ErrorMapper.friendlyMessage(for: error))"
            logger.error("Erro ao carregar modelo LLM: \(error.localizedDescription)")
        }
        return await llmManager.modelState
    }

    /// Pré-carrega em background + ativa keep-alive. Chamado quando Modo Prompt liga.
    func preloadAndKeepAlive() {
        let manager = llmManager
        Task(priority: .userInitiated) { [weak self] in
            await manager.setKeepAlive(true)
            let state = await manager.modelState
            if case .downloaded = state {
                do {
                    try await manager.loadModel()
                } catch {
                    self?.errorMessage = "Erro ao preparar Modo Prompt: \(ErrorMapper.friendlyMessage(for: error))"
                    logger.error("preloadAndKeepAlive falhou: \(error.localizedDescription)")
                }
            }
        }
    }

    /// Libera keep-alive. Chamado quando Modo Prompt desliga.
    func releaseKeepAlive() {
        let manager = llmManager
        Task(priority: .utility) {
            await manager.setKeepAlive(false)
        }
    }

    func removeModel() async {
        await removeModel(id: nil)
    }

    func removeModel(id modelID: String?) async {
        do {
            if let modelID {
                try await llmManager.deleteModel(id: modelID)
            } else {
                try await llmManager.deleteModel()
            }
        } catch {
            logger.error("Erro ao remover modelo LLM: \(error.localizedDescription)")
        }
    }

    func modelSizeOnDisk() async -> Int64? {
        await llmManager.modelSizeOnDisk()
    }

    func cachedModelsOnDisk() async -> [LLMCorrectionManager.CachedModelInfo] {
        await llmManager.cachedModelsOnDisk()
    }
}
