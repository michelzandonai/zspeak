import Foundation
import Observation

/// Edição incremental mínima aplicada diretamente no campo de texto ativo.
public struct InlineTextEdit: Equatable, Sendable {
    public let deleteCount: Int
    public let insertText: String

    public init(deleteCount: Int, insertText: String) {
        self.deleteCount = deleteCount
        self.insertText = insertText
    }
}

/// Calcula edições incrementais seguras para streaming ao vivo da transcrição no campo de texto.
public enum LiveInlineTextDiffer {
    private static let noLeadingSpaceSuffixes: Set<Character> = ["(", "["]
    private static let noLeadingSpacePrefixes: Set<Character> = [".", ",", "!", "?", ";", ":", ")", "]"]

    /// Normaliza o texto ditado e adiciona espaço inicial quando o contexto antes do cursor exige separação.
    public static func formatForInlineInsert(_ rawText: String, contextBeforeCursor: String?) -> String {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        if let lastChar = contextBeforeCursor?.last,
           !lastChar.isWhitespace,
           !lastChar.isNewline,
           !noLeadingSpaceSuffixes.contains(lastChar),
           let firstChar = trimmed.first,
           !noLeadingSpacePrefixes.contains(firstChar) {
            return " " + trimmed
        }
        return trimmed
    }

    /// Calcula remoção mínima e sufixo novo usando o maior prefixo comum, sem apagar texto alheio se o cursor mudou.
    public static func computeEdit(
        currentInserted: String,
        target: String,
        contextBeforeCursor: String?
    ) -> InlineTextEdit {
        let curChars = Array(currentInserted)
        let tgtChars = Array(target)

        var common = 0
        while common < curChars.count && common < tgtChars.count && curChars[common] == tgtChars[common] {
            common += 1
        }

        let deleteCount = curChars.count - common
        let suffixToInsert = String(tgtChars[common...])

        if deleteCount > 0 {
            let tailToDelete = String(curChars[common...])
            if let context = contextBeforeCursor, !context.hasSuffix(tailToDelete) {
                return InlineTextEdit(deleteCount: 0, insertText: target)
            }
            return InlineTextEdit(deleteCount: deleteCount, insertText: suffixToInsert)
        }

        return InlineTextEdit(deleteCount: 0, insertText: suffixToInsert)
    }

    /// Retorna quantos caracteres da prévia ao vivo podem ser removidos com segurança no cancelamento.
    public static func computeCancelDeletion(
        currentInserted: String,
        contextBeforeCursor: String?
    ) -> Int {
        guard !currentInserted.isEmpty else { return 0 }
        if let context = contextBeforeCursor, !context.hasSuffix(currentInserted) {
            return 0
        }
        return currentInserted.count
    }
}

/// Máquina de estados do teclado customizado iOS (`ZSpeakKeyboard`).
/// Comunica exclusivamente com o Mac via HTTP/long-poll — compatível com Apple ID gratuito.
@MainActor
@Observable
public final class KeyboardSessionController {
    public enum DictationState: Equatable {
        case unpaired
        case idle
        case starting
        case recording(requestId: String)
        case transcribing(requestId: String)
        case readyToInsert(text: String, latencyMs: Int?)
        case waitingReturn(requestId: String)
        case error(String)
    }

    private enum FinishAction {
        case pasteOnly
        case pasteAndSubmit
    }

    public private(set) var state: DictationState = .unpaired
    public private(set) var engineMode: TranscriptionEngineMode = .local
    public private(set) var isLocalModelInstalled = false
    public private(set) var needsModelDownload = false
    public private(set) var isMacReachable = false
    public private(set) var hasConfirmedMacOffline = false
    public private(set) var isCompanionConnected = false
    public private(set) var isActivatingMic = false
    public private(set) var needsCompanionWakeInApp = false
    public private(set) var isSleepingForBattery = false
    public private(set) var macModelName = "Parakeet Ultra"
    public private(set) var routeBadge: String = "Local"
    public private(set) var livePreviewText: String = ""
    public private(set) var recordingStartedAt: Date?
    public private(set) var lastText: String = ""
    public private(set) var lastLatencyMs: Int?
    public private(set) var hasOpenAccess = true
    public private(set) var hasPendingRetryAudio = false
    public private(set) var pendingRetryDurationSeconds: Double = 0
    public private(set) var isHistoryPresented = false
    public private(set) var historyItems: [TranscriptionHistoryItem] = []
    public private(set) var selectedHistoryItem: TranscriptionHistoryItem?
    public private(set) var isLoadingHistory = false
    public private(set) var hasMoreHistory = false
    public private(set) var hasHistoryItems = false
    public var hapticEnabled: Bool {
        didSet { store.hapticEnabled = hapticEnabled }
    }
    public var autoRecordOnOpen: Bool {
        didSet { store.autoRecordOnOpen = autoRecordOnOpen }
    }

    private let store: PairingConfigStore
    private let retryStore: PendingAudioRetryStore
    private let historyStore: TranscriptionHistoryStore
    private let client: any ZSpeakRemoteClientProtocol
    private let onInsertText: @MainActor (String) -> Void
    private let onSubmitInput: @MainActor () -> Void
    private let onDeleteBackward: @MainActor () -> Void
    private let contextBeforeCursor: @MainActor () -> String?
    private let onOpenURL: @MainActor (URL) -> Void
    private let submitDelayMs: UInt64
    private var activeTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var localPreviewTask: Task<Void, Never>?
    private var localResultTask: Task<Void, Never>?
    private var historyLoadTask: Task<Void, Never>?
    private var darwinObserver: SharedDarwinObserver?
    private var pendingLocalStartRequestID: String?
    private var pendingAutoRecordOnWake = false
    private var finishAction: FinishAction = .pasteOnly
    private var insertedLivePreview: String = ""
    private var inlineBaseContext: String?
    private let historyPageSize = 20
    private var localHistoryOffset = 0
    private var localHasMore = false
    private var remoteHistoryOffset = 0
    private var remoteHasMore = false
    private var remoteHistoryUnsupported = false

    public init(
        store: PairingConfigStore = PairingConfigStore(),
        retryStore: PendingAudioRetryStore? = nil,
        historyStore: TranscriptionHistoryStore? = nil,
        client: any ZSpeakRemoteClientProtocol = ZSpeakAPIClient(),
        onInsertText: @escaping @MainActor (String) -> Void,
        onSubmitInput: @escaping @MainActor () -> Void = {},
        onOpenURL: @escaping @MainActor (URL) -> Void,
        onDeleteBackward: @escaping @MainActor () -> Void = {},
        contextBeforeCursor: @escaping @MainActor () -> String? = { nil },
        submitDelayMs: UInt64 = 45
    ) {
        self.store = store
        self.retryStore = retryStore ?? PendingAudioRetryStore(configStore: store)
        self.historyStore = historyStore ?? TranscriptionHistoryStore()
        self.client = client
        self.onInsertText = onInsertText
        self.onSubmitInput = onSubmitInput
        self.onOpenURL = onOpenURL
        self.onDeleteBackward = onDeleteBackward
        self.contextBeforeCursor = contextBeforeCursor
        self.submitDelayMs = submitDelayMs
        self.lastText = store.lastText ?? ""
        self.lastLatencyMs = store.lastLatencyMs
        self.hapticEnabled = store.hapticEnabled
        self.autoRecordOnOpen = store.autoRecordOnOpen && store.micActivationMode == .alwaysReady
        self.historyStore.seedFromLastTextIfEmpty(self.lastText, latencyMs: self.lastLatencyMs)
        self.hasHistoryItems = !self.lastText.isEmpty || self.historyStore.hasItems

        self.engineMode = store.transcriptionEngineMode
        self.isLocalModelInstalled = store.localModelInstalled
        self.needsModelDownload = (self.engineMode == .local && !self.isLocalModelInstalled)
        let loadedConfig = store.load()
        if self.engineMode == .local {
            self.routeBadge = "iPhone"
            self.state = .idle
            self.isMacReachable = true
            self.hasConfirmedMacOffline = false
            self.macModelName = "Parakeet Ultra"
            if store.isCompanionLocallyAlive() {
                self.isCompanionConnected = true
                self.isSleepingForBattery = false
                self.macModelName = store.companionModelName
            } else {
                let autoSleeping = store.hasLocalHeartbeatBridge && store.companionState == "offline" && Self.isAutoSleep(store.companionSleepReason)
                self.isSleepingForBattery = autoSleeping
                self.needsCompanionWakeInApp = autoSleeping
            }
        } else {
            self.routeBadge = Self.routeBadge(for: loadedConfig)
            self.state = loadedConfig == nil ? .unpaired : .idle
            if store.isCompanionLocallyAlive() {
                self.isCompanionConnected = true
                self.isSleepingForBattery = false
                self.isMacReachable = store.companionMacReachable || store.wasMacRecentlyReachable()
                self.hasConfirmedMacOffline = !self.isMacReachable && store.hasLocalHeartbeatBridge && !store.companionMacReachable
                self.macModelName = store.companionModelName
            } else {
                let autoSleeping = store.hasLocalHeartbeatBridge && store.companionState == "offline" && Self.isAutoSleep(store.companionSleepReason)
                self.isSleepingForBattery = autoSleeping
                self.needsCompanionWakeInApp = autoSleeping
                if store.wasMacRecentlyReachable() {
                    self.isMacReachable = true
                    self.hasConfirmedMacOffline = false
                }
            }
        }
        refreshPendingRetryState()
        self.darwinObserver = SharedDarwinObserver(
            events: [.companionStateChanged, .previewUpdated, .resultReady]
        ) { [weak self] event in
            self?.handleDarwinEvent(event)
        }
    }

    public func setOpenAccess(_ granted: Bool) {
        hasOpenAccess = granted
    }

    public func onAppear() {
        hapticEnabled = store.hapticEnabled
        autoRecordOnOpen = store.autoRecordOnOpen && store.micActivationMode == .alwaysReady
        engineMode = store.transcriptionEngineMode
        isLocalModelInstalled = store.localModelInstalled
        needsModelDownload = (engineMode == .local && !isLocalModelInstalled)
        historyStore.seedFromLastTextIfEmpty(store.lastText, latencyMs: store.lastLatencyMs)
        hasHistoryItems = !lastText.isEmpty || historyStore.hasItems
        refreshPendingRetryState()

        let config = store.load()
        if engineMode == .remote {
            guard config != nil else {
                routeBadge = "Local"
                state = .unpaired
                return
            }
            routeBadge = Self.routeBadge(for: config)
        } else {
            routeBadge = "iPhone"
            isMacReachable = true
            hasConfirmedMacOffline = false
            macModelName = "Parakeet Ultra"
        }

        if case .unpaired = state {
            state = .idle
        }
        let shouldAutoRecord = store.autoRecordOnOpen
            && store.micActivationMode == .alwaysReady
            && !store.micSessionExplicitlyDisabled
            && !needsModelDownload
        let autoSleeping: Bool
        if store.isCompanionLocallyAlive() {
            autoSleeping = false
            isCompanionConnected = true
            isSleepingForBattery = false
            needsCompanionWakeInApp = false
            if engineMode == .remote {
                isMacReachable = store.companionMacReachable || store.wasMacRecentlyReachable() || isMacReachable
                hasConfirmedMacOffline = false
            }
            macModelName = store.companionModelName
            if case .error = state, !hasPendingRetryAudio, store.companionState != "error" {
                state = .idle
            }
            if store.hasLocalHeartbeatBridge,
               !store.micSessionExplicitlyDisabled,
               !shouldAutoRecord,
               (CFAbsoluteTimeGetCurrent() - store.companionHeartbeatTimestamp) >= 5.0 {
                store.setLocalControl(action: "ping", requestId: UUID().uuidString)
                SharedDarwinBridge.post(.localCommand)
            }
        } else {
            autoSleeping = store.hasLocalHeartbeatBridge && store.companionState == "offline" && Self.isAutoSleep(store.companionSleepReason)
            if store.hasLocalHeartbeatBridge {
                isCompanionConnected = false
                isSleepingForBattery = autoSleeping
                needsCompanionWakeInApp = autoSleeping
            } else {
                isSleepingForBattery = false
            }
            if autoSleeping, case .error = state, !hasPendingRetryAudio {
                state = .idle
            }
            if engineMode == .remote && store.wasMacRecentlyReachable() {
                isMacReachable = true
                hasConfirmedMacOffline = false
            }
            if store.hasLocalHeartbeatBridge && store.micActivationMode == .alwaysReady && !store.micSessionExplicitlyDisabled && !autoSleeping {
                store.setLocalControl(action: "ping", requestId: UUID().uuidString)
                SharedDarwinBridge.post(.localCommand)
            }
        }

        var hadPendingRecovery = false
        if store.isCompanionLocallyAlive() {
            if store.companionState == "recording",
               let activeReqID = resolvedActiveRequestID() {
                resumeActiveRecording(config: config, requestId: activeReqID)
                return
            }
            if store.companionState == "transcribing",
               let activeReqID = resolvedActiveRequestID() {
                recordingStartedAt = nil
                isCompanionConnected = true
                state = .transcribing(requestId: activeReqID)
                activeTask?.cancel()
                activeTask = Task {
                    await awaitAndInsertResult(config: config, requestId: activeReqID, clearPending: true)
                }
                return
            }
        }

        if let pendingID = store.pendingRequestID, !pendingID.isEmpty {
            if store.completedResultRequestID == pendingID, store.completedResultText != nil {
                hadPendingRecovery = true
                activeTask?.cancel()
                activeTask = Task {
                    await recoverPendingRequest(config: config, requestId: pendingID)
                }
            } else if store.isPendingRequestExpired(maxAge: 180) {
                store.pendingRequestID = nil
            } else {
                hadPendingRecovery = true
                activeTask?.cancel()
                activeTask = Task {
                    await recoverPendingRequest(config: config, requestId: pendingID)
                }
            }
        } else if case .recording(let activeReqID) = state {
            if store.completedResultRequestID == activeReqID, store.completedResultText != nil {
                hadPendingRecovery = true
                activeTask?.cancel()
                activeTask = Task {
                    await recoverPendingRequest(config: config, requestId: activeReqID)
                }
            } else {
                hadPendingRecovery = true
                resumeActiveRecording(config: config, requestId: activeReqID)
            }
        } else if let activeReqID = store.activeRecordingRequestID?.nilIfEmpty,
                  !store.isPendingRequestExpired(maxAge: 180) {
            hadPendingRecovery = true
            store.pendingRequestID = activeReqID
            activeTask?.cancel()
            activeTask = Task {
                await recoverPendingRequest(config: config, requestId: activeReqID)
            }
        } else if store.isCompletedResultFresh(),
                  let completedReqID = store.completedResultRequestID?.nilIfEmpty {
            // Recupera e cola transcrição concluída recentemente mesmo se o teclado reiniciou
            // sem passar por handleKeyboardDisappear() ou depois do companion limpar activeRecording.
            hadPendingRecovery = true
            store.pendingRequestID = completedReqID
            activeTask?.cancel()
            activeTask = Task {
                await recoverPendingRequest(config: config, requestId: completedReqID)
            }
        }

        pendingAutoRecordOnWake = false
        if shouldAutoRecord, !hadPendingRecovery, state == .idle, hasOpenAccess {
            if store.isCompanionLocallyAlive() {
                startDictation()
            } else if store.hasLocalHeartbeatBridge && !autoSleeping {
                pendingAutoRecordOnWake = true
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(800))
                    self?.pendingAutoRecordOnWake = false
                }
            }
        }

        if engineMode == .remote, let config {
            Task {
                await refreshPing(config: config)
                let stillShouldAutoRecord = store.autoRecordOnOpen && store.micActivationMode == .alwaysReady && !store.micSessionExplicitlyDisabled
                if !hadPendingRecovery, stillShouldAutoRecord, state == .idle, isCompanionConnected, hasOpenAccess {
                    startDictation()
                }
            }
        }
    }

    public func applyPairingString(_ raw: String) -> Bool {
        guard let parsed = PairingConfig.parse(pairingString: raw) else {
            state = .error("Código inválido. Copie no app zspeak do iPhone ou Mac.")
            return false
        }
        store.save(parsed)
        routeBadge = Self.routeBadge(for: parsed)
        state = .idle
        Task {
            await refreshPing(config: parsed)
        }
        return true
    }

    private var isReadyForMode: Bool {
        engineMode == .local || store.load() != nil
    }

    private func idleStateForMode() -> DictationState {
        isReadyForMode ? .idle : .unpaired
    }

    /// Liga ou desliga o microfone em segundo plano direto do teclado sem precisar abrir Configurações.
    public func toggleMicSession() {
        guard isReadyForMode else {
            state = .unpaired
            return
        }

        if isCompanionConnected || store.isCompanionLocallyAlive() {
            switch state {
            case .recording, .transcribing, .starting, .waitingReturn:
                cancelDictation()
            case .error:
                state = .idle
            default:
                break
            }
            pendingAutoRecordOnWake = false
            isActivatingMic = false
            store.micSessionExplicitlyDisabled = true
            store.setLocalControl(action: "deactivate", requestId: UUID().uuidString)
            SharedDarwinBridge.post(.localCommand)
            store.updateCompanionHeartbeat(
                state: "offline",
                macReachable: isMacReachable,
                modelName: macModelName
            )
            isCompanionConnected = false
            return
        }

        store.micSessionExplicitlyDisabled = false
        needsCompanionWakeInApp = false
        isActivatingMic = true
        if case .error = state, !hasPendingRetryAudio {
            state = .idle
        }
        let reqID = UUID().uuidString
        store.setLocalControl(action: "activate", requestId: reqID)
        SharedDarwinBridge.post(.localCommand)

        activeTask?.cancel()
        activeTask = Task {
            for _ in 0..<30 {
                if Task.isCancelled { return }
                if store.isCompanionLocallyAlive() {
                    isActivatingMic = false
                    isCompanionConnected = true
                    needsCompanionWakeInApp = false
                    return
                }
                try? await Task.sleep(for: .milliseconds(15))
            }
            if Task.isCancelled { return }
            isActivatingMic = false
            isCompanionConnected = false
            needsCompanionWakeInApp = true
            store.clearLocalControl()
            state = .error("iOS encerrou o mic — toque em Ligar")
        }
    }

    public func wakeCompanionInAppOrRetry() {
        guard isReadyForMode else {
            state = .unpaired
            return
        }
        if needsModelDownload {
            if let url = URL(string: "zspeak://download-model") {
                onOpenURL(url)
            }
            return
        }
        // Se o companion já está vivo localmente, inicia gravação inline sem nunca sair para o app.
        if store.isCompanionLocallyAlive() {
            isActivatingMic = false
            isCompanionConnected = true
            isSleepingForBattery = false
            needsCompanionWakeInApp = false
            state = .idle
            startDictation()
            return
        }
        store.micSessionExplicitlyDisabled = false
        isActivatingMic = true
        state = .starting
        let reqID = UUID().uuidString
        store.setLocalControl(action: "activate", requestId: reqID)
        SharedDarwinBridge.post(.localCommand)

        activeTask?.cancel()
        activeTask = Task {
            for _ in 0..<14 {
                if Task.isCancelled { return }
                if store.isCompanionLocallyAlive() {
                    isActivatingMic = false
                    isCompanionConnected = true
                    isSleepingForBattery = false
                    needsCompanionWakeInApp = false
                    state = .idle
                    startDictation()
                    return
                }
                try? await Task.sleep(for: .milliseconds(25))
            }
            if Task.isCancelled { return }
            isActivatingMic = false
            isCompanionConnected = false
            needsCompanionWakeInApp = true
            let autoSleeping = Self.isAutoSleep(store.companionSleepReason)
            isSleepingForBattery = autoSleeping
            store.clearLocalControl()
            state = .error(autoSleeping ? "Mic em economia — toque em Ligar" : "iOS encerrou o mic — toque em Ligar")
            if let url = URL(string: "zspeak://activate") {
                onOpenURL(url)
            }
        }
    }

    public func toggleDictation() {
        if needsModelDownload {
            if let url = URL(string: "zspeak://download-model") {
                onOpenURL(url)
            }
            return
        }
        switch state {
        case .unpaired:
            return
        case .idle:
            if isSleepingForBattery {
                wakeCompanionInAppOrRetry()
            } else {
                startDictation()
            }
        case .recording:
            stopAndInsert()
        case .readyToInsert:
            confirmInsertDraft()
        case .waitingReturn(let reqID):
            if engineMode == .local {
                activeTask?.cancel()
                activeTask = Task {
                    await recoverPendingRequest(config: store.load(), requestId: reqID)
                }
                return
            }
            guard let config = store.load() else {
                state = .unpaired
                return
            }
            activeTask?.cancel()
            activeTask = Task {
                await recoverPendingRequest(config: config, requestId: reqID)
            }
        case .error:
            if needsCompanionWakeInApp {
                wakeCompanionInAppOrRetry()
            } else {
                state = .idle
                startDictation()
            }
        case .starting, .transcribing:
            break
        }
    }

    public func stopForReview() {
        guard case .recording(let reqID) = state else { return }
        finishAction = .pasteOnly
        stopAndTranscribe(requestId: reqID)
    }

    public func stopAndInsert() {
        guard case .recording(let reqID) = state else { return }
        finishAction = .pasteOnly
        stopAndTranscribe(requestId: reqID)
    }

    public func confirmInsertDraft(submit: Bool = false) {
        guard case .readyToInsert(let text, _) = state else { return }
        insertFormattedText(text, submit: false)
        resetInlinePreviewState()
        state = idleStateForMode()
    }

    public func discardDraft() {
        resetInlinePreviewState()
        state = idleStateForMode()
    }

    public func cancelDictation() {
        previewTask?.cancel()
        previewTask = nil
        localPreviewTask?.cancel()
        localPreviewTask = nil
        localResultTask?.cancel()
        localResultTask = nil
        store.pendingRequestID = nil
        store.clearActiveRecording()
        recordingStartedAt = nil
        store.clearLivePreview()
        store.publishAudioLevel(0)
        pendingLocalStartRequestID = nil
        pendingAutoRecordOnWake = false
        store.companionAckRequestID = nil
        finishAction = .pasteOnly
        resetInlinePreviewState()

        let currentReqID: String?
        switch state {
        case .recording(let id), .transcribing(let id), .waitingReturn(let id):
            currentReqID = id
        default:
            currentReqID = nil
        }

        let locallyAlive = store.isCompanionLocallyAlive()
        if let reqID = currentReqID {
            store.setLocalControl(action: "cancel", requestId: reqID)
            SharedDarwinBridge.post(.localCommand)
        }

        activeTask?.cancel()
        activeTask = nil
        state = idleStateForMode()

        if engineMode == .remote, !locallyAlive, let reqID = currentReqID, let config = store.load() {
            Task {
                _ = try? await client.sendCommand(config: config, action: "cancel", requestId: reqID)
            }
        }
    }

    /// Preserva gravação/transcrição ativa ao minimizar o teclado (pausando apenas loops da extension) e fecha o histórico.
    public func handleKeyboardDisappear() {
        pendingAutoRecordOnWake = false
        closeHistory()
        switch state {
        case .recording(let reqID):
            previewTask?.cancel()
            previewTask = nil
            localPreviewTask?.cancel()
            localPreviewTask = nil
            localResultTask?.cancel()
            localResultTask = nil
            activeTask?.cancel()
            activeTask = nil
            let startedAt = recordingStartedAt?.timeIntervalSince1970
                ?? (store.activeRecordingStartedAt > 0 ? store.activeRecordingStartedAt : Date().timeIntervalSince1970)
            store.pendingRequestID = reqID
            store.markActiveRecording(requestId: reqID, startedAt: startedAt)
        case .transcribing(let reqID):
            localResultTask?.cancel()
            localResultTask = nil
            activeTask?.cancel()
            activeTask = nil
            store.pendingRequestID = reqID
        default:
            break
        }
    }

    public func reinsertLastText() {
        guard !lastText.isEmpty else { return }
        insertFormattedText(lastText, submit: false)
    }

    // MARK: - Histórico de transcrições

    public func openHistory() {
        switch state {
        case .recording, .starting, .transcribing, .waitingReturn:
            return
        default:
            break
        }
        historyLoadTask?.cancel()
        historyLoadTask = nil
        historyStore.seedFromLastTextIfEmpty(store.lastText, latencyMs: store.lastLatencyMs)

        isHistoryPresented = true
        selectedHistoryItem = nil
        historyItems = []
        localHistoryOffset = 0
        remoteHistoryOffset = 0
        remoteHistoryUnsupported = false

        let localPage = historyStore.page(offset: 0, limit: historyPageSize)
        historyItems = localPage.items
        localHistoryOffset = localPage.items.count
        localHasMore = localPage.hasMore

        let config = store.load()
        remoteHasMore = (config != nil)
        hasMoreHistory = localHasMore || remoteHasMore
        hasHistoryItems = !historyItems.isEmpty || !lastText.isEmpty

        guard let config else { return }
        isLoadingHistory = true
        historyLoadTask = Task { [weak self] in
            await self?.fetchAndMergeRemoteHistoryPage(config: config, offset: 0)
        }
    }

    public func closeHistory() {
        historyLoadTask?.cancel()
        historyLoadTask = nil
        isHistoryPresented = false
        selectedHistoryItem = nil
        isLoadingHistory = false
    }

    public func selectHistoryItem(_ item: TranscriptionHistoryItem) {
        selectedHistoryItem = item
    }

    public func clearSelectedHistoryItem() {
        selectedHistoryItem = nil
    }

    public func loadMoreHistoryIfNeeded(currentItem: TranscriptionHistoryItem) {
        guard isHistoryPresented, !isLoadingHistory, hasMoreHistory else { return }
        guard let idx = historyItems.firstIndex(where: { $0.id == currentItem.id }) else { return }
        let thresholdIndex = max(0, historyItems.count - 3)
        guard idx >= thresholdIndex else { return }
        loadNextHistoryPage()
    }

    public func loadNextHistoryPage() {
        guard isHistoryPresented, !isLoadingHistory, hasMoreHistory else { return }

        if localHasMore {
            let nextLocal = historyStore.page(offset: localHistoryOffset, limit: historyPageSize)
            localHistoryOffset += nextLocal.items.count
            localHasMore = nextLocal.hasMore
            historyItems = TranscriptionHistoryStore.mergeUniqueNewestFirst(
                existing: historyItems,
                incoming: nextLocal.items
            )
            hasHistoryItems = !historyItems.isEmpty || !lastText.isEmpty
        }

        if let config = store.load(), remoteHasMore, !remoteHistoryUnsupported {
            isLoadingHistory = true
            let offsetToFetch = remoteHistoryOffset
            historyLoadTask?.cancel()
            historyLoadTask = Task { [weak self] in
                await self?.fetchAndMergeRemoteHistoryPage(config: config, offset: offsetToFetch)
            }
        } else {
            hasMoreHistory = localHasMore || (remoteHasMore && !remoteHistoryUnsupported)
        }
    }

    public func insertHistoryItem(_ item: TranscriptionHistoryItem, submit: Bool) {
        let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lastText = trimmed
        store.lastText = trimmed
        if let ms = item.processingMs {
            lastLatencyMs = ms
            store.lastLatencyMs = ms
        }
        insertFormattedText(trimmed, submit: submit)
        closeHistory()
    }

    private func fetchAndMergeRemoteHistoryPage(config: PairingConfig, offset: Int) async {
        defer { isLoadingHistory = false }
        do {
            guard let response = try await client.fetchHistory(
                config: config,
                offset: offset,
                limit: historyPageSize
            ) else {
                remoteHistoryUnsupported = true
                remoteHasMore = false
                hasMoreHistory = localHasMore
                return
            }
            guard !Task.isCancelled, isHistoryPresented else { return }

            let mapped = response.items.map { item in
                TranscriptionHistoryItem(
                    id: item.id,
                    text: item.text,
                    timestampEpochSeconds: item.timestampEpochSeconds,
                    durationSeconds: item.durationSeconds,
                    processingMs: item.processingMs,
                    sourceApp: item.sourceApp
                )
            }
            historyItems = TranscriptionHistoryStore.mergeUniqueNewestFirst(
                existing: historyItems,
                incoming: mapped
            )
            remoteHistoryOffset = offset + response.items.count
            remoteHasMore = response.hasMore && !response.items.isEmpty
            hasMoreHistory = localHasMore || remoteHasMore
            hasHistoryItems = !historyItems.isEmpty || !lastText.isEmpty
        } catch is CancellationError {
            return
        } catch {
            remoteHasMore = false
            hasMoreHistory = localHasMore
        }
    }

    /// Sem efeito quando a prévia vive no compositor próprio do teclado (zero IPC durante digitação).
    public func notifyManualEdit() {}

    public func retryPendingAudio() {
        guard let pcmData = retryStore.load(), !pcmData.isEmpty else {
            retryStore.clear()
            refreshPendingRetryState()
            return
        }
        let reqID = retryStore.metadata?.requestId.nilIfEmpty ?? UUID().uuidString

        if engineMode == .local {
            finishAction = .pasteOnly
            if store.isCompanionLocallyAlive() || store.hasLocalHeartbeatBridge {
                store.setLocalControl(action: "retry", requestId: reqID)
                SharedDarwinBridge.post(.localCommand)
                state = .transcribing(requestId: reqID)
                activeTask?.cancel()
                activeTask = Task {
                    await awaitAndInsertResult(config: nil, requestId: reqID, clearPending: false)
                }
            } else if let url = URL(string: "zspeak://activate") {
                onOpenURL(url)
            } else {
                state = .error("Abra o app zspeak para reprocessar o áudio salvo.")
            }
            return
        }

        guard let config = store.load() else {
            state = .unpaired
            return
        }
        finishAction = .pasteOnly
        state = .transcribing(requestId: reqID)
        activeTask?.cancel()
        activeTask = Task {
            do {
                let response = try await client.transcribePCM16(
                    config: config,
                    pcmData: pcmData,
                    requestId: reqID,
                    sourceApp: "iPhone",
                    mode: "final"
                )
                guard !Task.isCancelled else { return }
                isMacReachable = true
                retryStore.clear()
                store.clearCompletedResult()
                refreshPendingRetryState()
                commitFinalTranscription(
                    text: response.text,
                    latencyMs: response.processingMs,
                    sequence: response.sequence,
                    requestId: response.requestId ?? reqID,
                    durationSeconds: response.durationSeconds
                )
            } catch is CancellationError {
                return
            } catch {
                retryStore.updateError(error.localizedDescription)
                refreshPendingRetryState()
                resetInlinePreviewState()
                state = .error(error.localizedDescription)
            }
        }
    }

    public func discardPendingRetry() {
        retryStore.clear()
        refreshPendingRetryState()
        if case .error = state {
            state = idleStateForMode()
        }
    }

    private func refreshPendingRetryState() {
        hasPendingRetryAudio = retryStore.hasPendingAudio
        pendingRetryDurationSeconds = retryStore.metadata?.durationSeconds ?? 0
    }

    // MARK: - Fluxo principal

    private func startDictation() {
        if needsModelDownload {
            if let url = URL(string: "zspeak://download-model") {
                onOpenURL(url)
            }
            return
        }
        let config = store.load()
        if engineMode == .remote, config == nil {
            state = .unpaired
            return
        }

        let reqID = UUID().uuidString
        livePreviewText = ""
        insertedLivePreview = ""
        inlineBaseContext = nil
        finishAction = .pasteOnly
        pendingAutoRecordOnWake = false
        store.micSessionExplicitlyDisabled = false
        needsCompanionWakeInApp = false
        closeHistory()
        store.clearLivePreview()
        store.clearLocalControl()
        store.companionAckRequestID = nil
        store.publishAudioLevel(0)
        pendingLocalStartRequestID = nil

        if store.isCompanionLocallyAlive() {
            let started = Date()
            pendingLocalStartRequestID = reqID
            recordingStartedAt = started
            store.pendingRequestID = reqID
            store.markActiveRecording(requestId: reqID, startedAt: started.timeIntervalSince1970)
            store.setLocalControl(action: "start", requestId: reqID)
            SharedDarwinBridge.post(.localCommand)
            inlineBaseContext = nil
            insertedLivePreview = ""
            // Gravação local é instantânea e não espera ping do servidor nem animação de espera.
            state = .recording(requestId: reqID)
            startPreviewPolling(config: config, requestId: reqID)
            activeTask?.cancel()
            activeTask = Task {
                await awaitLocalStartAckOrFallback(config: config, requestId: reqID)
            }
            return
        }

        // Modo sob demanda ou companheiro suspenso no iOS: acorda ou abre o app direto sem bloquear no servidor.
        if store.micActivationMode == .onClick && !isCompanionConnected {
            store.pendingRequestID = reqID
            state = .waitingReturn(requestId: reqID)
            if let url = URL(string: "zspeak://record?req=\(reqID)") {
                onOpenURL(url)
            }
            return
        }

        if store.hasLocalHeartbeatBridge && store.micActivationMode == .alwaysReady {
            pendingLocalStartRequestID = reqID
            store.pendingRequestID = reqID
            store.setLocalControl(action: "start", requestId: reqID)
            SharedDarwinBridge.post(.localCommand)
            state = .starting
            activeTask?.cancel()
            activeTask = Task {
                await awaitLocalWakeAckOrOpenApp(config: config, requestId: reqID)
            }
            return
        }

        if engineMode == .local || config == nil {
            store.pendingRequestID = reqID
            state = .waitingReturn(requestId: reqID)
            if let url = URL(string: "zspeak://record?req=\(reqID)") {
                onOpenURL(url)
            }
            return
        }

        if let config {
            state = .starting
            activeTask?.cancel()
            activeTask = Task {
                await sendRemoteStartCommand(config: config, requestId: reqID)
            }
        }
    }

    private func awaitLocalStartAckOrFallback(config: PairingConfig?, requestId: String) async {
        for _ in 0..<80 {
            if Task.isCancelled { return }
            if store.companionAckRequestID == requestId {
                pendingLocalStartRequestID = nil
                isCompanionConnected = true
                return
            }
            if store.companionState == "error" {
                pendingLocalStartRequestID = nil
                previewTask?.cancel()
                previewTask = nil
                localPreviewTask?.cancel()
                localPreviewTask = nil
                resetInlinePreviewState()
                state = .error(store.companionLastError ?? "Erro no microfone.")
                return
            }
            if case .recording(let current) = state, current == requestId {
                try? await Task.sleep(for: .milliseconds(15))
                continue
            }
            return
        }
        if Task.isCancelled { return }
        guard case .recording(let current) = state, current == requestId, pendingLocalStartRequestID == requestId else {
            return
        }

        // Companion não confirmou em 1200 ms: cancela captura pendente sem envenenar o heartbeat compartilhado.
        pendingLocalStartRequestID = nil
        recordingStartedAt = nil
        if store.pendingRequestID == requestId {
            store.pendingRequestID = nil
        }
        store.clearActiveRecording()
        previewTask?.cancel()
        previewTask = nil
        localPreviewTask?.cancel()
        localPreviewTask = nil
        store.setLocalControl(action: "cancel", requestId: requestId)
        SharedDarwinBridge.post(.localCommand)
        isCompanionConnected = false

        if store.micActivationMode == .alwaysReady && store.hasLocalHeartbeatBridge {
            needsCompanionWakeInApp = true
            state = .error("iOS encerrou o mic — toque em Ligar")
            return
        }

        // Se o bridge remoto estiver configurado e acessível, tenta disparo inline antes de abrir o app.
        if engineMode == .remote, let config, isMacReachable {
            await sendRemoteStartCommand(config: config, requestId: requestId)
            return
        }

        if engineMode == .local || store.hasLocalHeartbeatBridge || !isMacReachable || config == nil {
            store.pendingRequestID = requestId
            state = .waitingReturn(requestId: requestId)
            if let url = URL(string: "zspeak://record?req=\(reqIDCompat(requestId))") {
                onOpenURL(url)
            }
            return
        }

        if let config {
            await sendRemoteStartCommand(config: config, requestId: requestId)
        }
    }

    private func reqIDCompat(_ requestId: String) -> String { requestId }

    private func awaitLocalWakeAckOrOpenApp(config: PairingConfig?, requestId: String) async {
        for _ in 0..<50 {
            if Task.isCancelled { return }
            if case .recording(let current) = state, current == requestId {
                return
            }
            if store.companionAckRequestID == requestId {
                pendingLocalStartRequestID = nil
                isCompanionConnected = true
                inlineBaseContext = nil
                insertedLivePreview = ""
                let started = Date()
                recordingStartedAt = started
                store.markActiveRecording(requestId: requestId, startedAt: started.timeIntervalSince1970)
                state = .recording(requestId: requestId)
                startPreviewPolling(config: config, requestId: requestId)
                return
            }
            if store.companionState == "error" {
                pendingLocalStartRequestID = nil
                state = .error(store.companionLastError ?? "Erro no microfone.")
                return
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        if Task.isCancelled { return }
        guard case .starting = state, pendingLocalStartRequestID == requestId else { return }

        pendingLocalStartRequestID = nil
        if store.pendingRequestID == requestId {
            store.pendingRequestID = nil
        }
        if store.localControlRequestID == requestId {
            store.clearLocalControl()
        } else {
            store.setLocalControl(action: "cancel", requestId: requestId)
            SharedDarwinBridge.post(.localCommand)
        }
        isCompanionConnected = false
        needsCompanionWakeInApp = true
        let autoSleeping = Self.isAutoSleep(store.companionSleepReason)
        isSleepingForBattery = autoSleeping
        state = .error(autoSleeping ? "Mic em economia — toque em Ligar" : "iOS encerrou o mic — toque em Ligar")
    }

    private func sendRemoteStartCommand(config: PairingConfig, requestId: String) async {
        do {
            let response = try await client.sendCommand(config: config, action: "start", requestId: requestId)
            guard !Task.isCancelled else { return }

            if response.ok {
                isMacReachable = true
                isCompanionConnected = true
                inlineBaseContext = nil
                insertedLivePreview = ""
                let started = Date()
                recordingStartedAt = started
                store.markActiveRecording(requestId: requestId, startedAt: started.timeIntervalSince1970)
                state = .recording(requestId: requestId)
                startPreviewPolling(config: config, requestId: requestId)
            } else if response.reason == "companion_offline" {
                isMacReachable = true
                isCompanionConnected = false
                store.pendingRequestID = requestId
                state = .waitingReturn(requestId: requestId)
                if let url = URL(string: "zspeak://record?req=\(requestId)") {
                    onOpenURL(url)
                }
            } else {
                state = .error(response.reason ?? "Não foi possível iniciar a gravação.")
            }
        } catch is CancellationError {
            return
        } catch {
            isMacReachable = false
            state = .error(error.localizedDescription)
        }
    }

    private func stopAndTranscribe(requestId: String) {
        let config = store.load()
        if engineMode == .remote, config == nil {
            state = .unpaired
            return
        }

        previewTask?.cancel()
        previewTask = nil
        localPreviewTask?.cancel()
        localPreviewTask = nil
        recordingStartedAt = nil
        let locallyAlive = store.isCompanionLocallyAlive()
        store.pendingRequestID = requestId
        store.setLocalControl(action: "stop", requestId: requestId)
        SharedDarwinBridge.post(.localCommand)
        state = .transcribing(requestId: requestId)
        activeTask?.cancel()
        activeTask = Task {
            do {
                if engineMode == .remote, !locallyAlive, let config {
                    _ = try await client.sendCommand(config: config, action: "stop", requestId: requestId)
                }
                await awaitAndInsertResult(config: config, requestId: requestId, clearPending: true)
            } catch is CancellationError {
                return
            } catch {
                resetInlinePreviewState()
                state = .error(error.localizedDescription)
            }
        }
    }

    private func startPreviewPolling(config: PairingConfig?, requestId: String) {
        previewTask?.cancel()
        previewTask = nil
        if engineMode == .remote, let config, !store.hasLocalHeartbeatBridge {
            previewTask = Task { [weak self] in
                var afterVersion = 0
                while !Task.isCancelled {
                    guard let self else { return }
                    guard case .recording(let activeReqID) = self.state, activeReqID == requestId else {
                        return
                    }
                    do {
                        let preview = try await self.client.waitForPreview(
                            config: config,
                            requestId: requestId,
                            afterVersion: afterVersion,
                            waitSeconds: 5
                        )
                        guard !Task.isCancelled else { return }
                        guard case .recording(let currentReqID) = self.state, currentReqID == requestId else {
                            return
                        }
                        if preview.version > afterVersion {
                            afterVersion = preview.version
                            let trimmed = preview.text.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty {
                                self.livePreviewText = trimmed
                            }
                        }
                        if preview.finished {
                            return
                        }
                    } catch is CancellationError {
                        return
                    } catch {
                        try? await Task.sleep(for: .milliseconds(350))
                    }
                }
            }
        }

        localPreviewTask?.cancel()
        localPreviewTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                guard case .recording(let currentReqID) = self.state, currentReqID == requestId else {
                    return
                }
                if self.store.livePreviewRequestID == requestId,
                   let localText = self.store.livePreviewText?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !localText.isEmpty,
                   localText != self.livePreviewText {
                    self.livePreviewText = localText
                }
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    private func recoverPendingRequest(config: PairingConfig?, requestId: String) async {
        // Resultado já finalizado pelo app no App Group é inserido instantaneamente sem depender da rede.
        if store.completedResultRequestID == requestId, let savedText = store.completedResultText {
            let savedLatency = store.completedResultLatencyMs
            let savedSequence = store.lastSequence
            // Cola primeiro no campo ativo (o app companheiro já persistiu no histórico) e só então limpa o resultado.
            commitFinalTranscription(
                text: savedText,
                latencyMs: savedLatency,
                sequence: savedSequence,
                requestId: requestId,
                persistToHistory: false
            )
            store.pendingRequestID = nil
            store.clearCompletedResult()
            retryStore.clear()
            refreshPendingRetryState()
            return
        }

        if store.isCompanionLocallyAlive() {
            if store.companionState == "transcribing" {
                state = .transcribing(requestId: requestId)
                await awaitAndInsertResult(config: config, requestId: requestId, clearPending: true)
                return
            }
            if store.companionState == "recording" {
                resumeActiveRecording(config: config, requestId: requestId)
                return
            }
        }

        guard engineMode == .remote, let remoteConfig = config else {
            store.pendingRequestID = nil
            resetInlinePreviewState()
            refreshPendingRetryState()
            state = .idle
            return
        }

        let ping = try? await client.ping(config: remoteConfig)
        if Task.isCancelled { return }

        if let ping {
            isMacReachable = ping.ok
            hasConfirmedMacOffline = !ping.ok
            if ping.ok {
                store.markMacReachable()
            }
            let effectiveCompanionConnected: Bool
            if store.micActivationMode == .onClick || store.hasLocalHeartbeatBridge {
                effectiveCompanionConnected = store.isCompanionLocallyAlive()
            } else {
                effectiveCompanionConnected = ping.companionConnected || store.isCompanionLocallyAlive()
            }
            isCompanionConnected = effectiveCompanionConnected
            macModelName = ping.modelName

            let companionReallyRecording = ping.companionState == "recording" &&
                (!store.hasLocalHeartbeatBridge || store.isCompanionLocallyAlive())

            if companionReallyRecording {
                resumeActiveRecording(config: remoteConfig, requestId: requestId)
                return
            }

            if !effectiveCompanionConnected {
                if let quickResult = try? await client.waitForResult(config: remoteConfig, requestId: requestId, waitSeconds: 1),
                   !Task.isCancelled,
                   handleResultResponse(quickResult, clearPending: true) {
                    return
                }
                store.pendingRequestID = nil
                resetInlinePreviewState()
                refreshPendingRetryState()
                state = .error(
                    hasPendingRetryAudio
                        ? "Falha ao enviar áudio. Toque em Reenviar."
                        : "Abra o app zspeak para gravar ou ative o modo Sempre pronto."
                )
                return
            }
        }

        state = .transcribing(requestId: requestId)
        await awaitAndInsertResult(config: remoteConfig, requestId: requestId, clearPending: true)
    }

    private func awaitAndInsertResult(
        config: PairingConfig?,
        requestId: String,
        clearPending: Bool
    ) async {
        let isLocalCompanion = engineMode == .local || store.isCompanionLocallyAlive() || store.hasLocalHeartbeatBridge
        localResultTask?.cancel()
        localResultTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                guard case .transcribing(let activeReqID) = self.state, activeReqID == requestId else {
                    return
                }
                if self.consumeLocalCompletedResult(requestId: requestId, clearPending: clearPending) {
                    return
                }
                try? await Task.sleep(for: .milliseconds(90))
            }
        }
        defer {
            localResultTask?.cancel()
            localResultTask = nil
        }

        if engineMode == .local || config == nil {
            if await waitForLocalCompanionCompletion(
                isLocalCompanion: isLocalCompanion,
                requestId: requestId,
                clearPending: clearPending
            ) {
                return
            }
            if Task.isCancelled { return }
            if clearPending { store.pendingRequestID = nil }
            resetInlinePreviewState()
            refreshPendingRetryState()
            state = .error("Tempo esgotado aguardando transcrição no iPhone.")
            return
        }

        let remoteConfig = config!
        for _ in 0..<2 {
            if Task.isCancelled { return }
            do {
                let result = try await client.waitForResult(config: remoteConfig, requestId: requestId, waitSeconds: 25)
                if Task.isCancelled { return }
                if handleResultResponse(result, clearPending: clearPending) {
                    return
                }
            } catch is CancellationError {
                return
            } catch {
                // Se o companheiro local está tentando reenviar/transcrever em background, aguarda via App Group.
                if await waitForLocalCompanionCompletion(
                    isLocalCompanion: isLocalCompanion,
                    requestId: requestId,
                    clearPending: clearPending
                ) {
                    return
                }
                if Task.isCancelled { return }
                if clearPending { store.pendingRequestID = nil }
                resetInlinePreviewState()
                refreshPendingRetryState()
                state = .error(error.localizedDescription)
                return
            }
        }

        if await waitForLocalCompanionCompletion(
            isLocalCompanion: isLocalCompanion,
            requestId: requestId,
            clearPending: clearPending
        ) {
            return
        }
        if Task.isCancelled { return }
        if clearPending { store.pendingRequestID = nil }
        resetInlinePreviewState()
        refreshPendingRetryState()
        state = .error("Tempo esgotado aguardando transcrição do Mac.")
    }

    private func waitForLocalCompanionCompletion(
        isLocalCompanion: Bool,
        requestId: String,
        clearPending: Bool
    ) async -> Bool {
        // Verifica primeiro se o resultado já está gravado no App Group (mesmo se o companion ficou offline logo em seguida).
        if consumeLocalCompletedResult(requestId: requestId, clearPending: clearPending) {
            return true
        }
        guard isLocalCompanion else {
            return false
        }
        let maxIterations = engineMode == .local ? 250 : 150
        var offlineGraceTicks = 0
        for _ in 0..<maxIterations {
            if Task.isCancelled { return true }
            if consumeLocalCompletedResult(requestId: requestId, clearPending: clearPending) {
                return true
            }
            let companionBusyOrAlive = store.companionState == "transcribing"
                || store.companionState == "recording"
                || store.isCompanionLocallyAlive()
            if companionBusyOrAlive {
                offlineGraceTicks = 0
            } else {
                offlineGraceTicks += 1
                // Pequena carência (~1,8 s) durante a transição de gravação -> transcrição -> resultado.
                if offlineGraceTicks >= 15 {
                    break
                }
            }
            try? await Task.sleep(for: .milliseconds(120))
        }
        if Task.isCancelled { return true }
        return consumeLocalCompletedResult(requestId: requestId, clearPending: clearPending)
    }

    private func handleResultResponse(_ result: RemoteResultResponse, clearPending: Bool) -> Bool {
        if let errorMessage = result.error, !errorMessage.isEmpty {
            if clearPending { store.pendingRequestID = nil }
            store.clearActiveRecording()
            resetInlinePreviewState()
            refreshPendingRetryState()
            state = .error(errorMessage)
            return true
        }

        guard result.ready else {
            return false
        }

        if clearPending { store.pendingRequestID = nil }
        store.clearCompletedResult()
        retryStore.clear()
        refreshPendingRetryState()
        commitFinalTranscription(
            text: result.text ?? "",
            latencyMs: result.processingMs,
            sequence: result.sequence,
            requestId: result.requestId,
            durationSeconds: result.durationSeconds
        )
        return true
    }

    private func commitFinalTranscription(
        text rawText: String,
        latencyMs: Int?,
        sequence: Int,
        requestId: String? = nil,
        durationSeconds: Double? = nil,
        persistToHistory: Bool = true
    ) {
        let action = finishAction
        finishAction = .pasteOnly
        recordingStartedAt = nil
        store.clearActiveRecording()

        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            resetInlinePreviewState()
            state = idleStateForMode()
            return
        }

        lastText = trimmed
        lastLatencyMs = latencyMs
        store.lastText = trimmed
        store.lastLatencyMs = latencyMs
        store.lastSequence = sequence
        hasHistoryItems = true

        // Insere imediatamente no campo ativo antes de qualquer I/O de histórico ou limpeza de estado.
        insertFormattedText(trimmed, submit: action == .pasteAndSubmit)
        resetInlinePreviewState()
        state = idleStateForMode()

        if persistToHistory {
            historyStore.append(
                id: requestId ?? UUID().uuidString,
                text: trimmed,
                durationSeconds: durationSeconds,
                processingMs: latencyMs,
                sourceApp: "iPhone"
            )
        }
    }

    private func insertFormattedText(_ rawText: String, submit: Bool) {
        let finalFormatted = LiveInlineTextDiffer.formatForInlineInsert(
            rawText,
            contextBeforeCursor: contextBeforeCursor()
        )
        guard !finalFormatted.isEmpty else { return }
        onInsertText(finalFormatted)
        guard submit else { return }
        if submitDelayMs == 0 {
            onSubmitInput()
        } else {
            let delay = submitDelayMs
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(delay))
                self?.onSubmitInput()
            }
        }
    }

    private func applyInlineEdit(_ edit: InlineTextEdit) {
        if edit.deleteCount > 0 {
            for _ in 0..<edit.deleteCount {
                onDeleteBackward()
            }
        }
        if !edit.insertText.isEmpty {
            onInsertText(edit.insertText)
        }
    }

    private func resetInlinePreviewState() {
        insertedLivePreview = ""
        livePreviewText = ""
        inlineBaseContext = nil
        recordingStartedAt = nil
    }

    private func resolvedActiveRequestID() -> String? {
        if case .recording(let current) = state {
            return current
        }
        if case .transcribing(let current) = state {
            return current
        }
        return store.activeRecordingRequestID?.nilIfEmpty
            ?? store.pendingRequestID?.nilIfEmpty
            ?? store.companionAckRequestID?.nilIfEmpty
    }

    private func resumeActiveRecording(config: PairingConfig?, requestId: String) {
        store.pendingRequestID = nil
        store.clearLocalControl()
        inlineBaseContext = nil
        insertedLivePreview = ""
        isCompanionConnected = true
        let restoredStart: Date
        if store.activeRecordingStartedAt > 0 {
            restoredStart = Date(timeIntervalSince1970: store.activeRecordingStartedAt)
        } else if let existing = recordingStartedAt {
            restoredStart = existing
        } else {
            restoredStart = Date()
        }
        recordingStartedAt = restoredStart
        store.markActiveRecording(requestId: requestId, startedAt: restoredStart.timeIntervalSince1970)
        if store.livePreviewRequestID == requestId,
           let savedPreview = store.livePreviewText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !savedPreview.isEmpty {
            livePreviewText = savedPreview
        }
        state = .recording(requestId: requestId)
        startPreviewPolling(config: config, requestId: requestId)
    }

    private func consumeLocalCompletedResult(requestId: String, clearPending: Bool) -> Bool {
        let shouldClear = clearPending || store.pendingRequestID == requestId
        if store.completedResultRequestID == requestId,
           let savedText = store.completedResultText {
            let savedLatency = store.completedResultLatencyMs
            let savedSequence = store.lastSequence
            localResultTask?.cancel()
            localResultTask = nil
            activeTask?.cancel()
            activeTask = nil
            // Cola primeiro no campo ativo (o app companheiro já salvou o histórico) e só limpa o resultado após inserir.
            commitFinalTranscription(
                text: savedText,
                latencyMs: savedLatency,
                sequence: savedSequence,
                requestId: requestId,
                persistToHistory: false
            )
            if shouldClear { store.pendingRequestID = nil }
            store.clearCompletedResult()
            retryStore.clear()
            refreshPendingRetryState()
            return true
        }
        if let meta = retryStore.metadata,
           meta.requestId == requestId,
           let err = meta.errorMessage,
           !err.isEmpty {
            if shouldClear { store.pendingRequestID = nil }
            resetInlinePreviewState()
            refreshPendingRetryState()
            localResultTask?.cancel()
            localResultTask = nil
            activeTask?.cancel()
            activeTask = nil
            state = .error(err)
            return true
        }
        return false
    }

    private func handleDarwinEvent(_ event: SharedDarwinEvent) {
        switch event {
        case .companionStateChanged:
            engineMode = store.transcriptionEngineMode
            isLocalModelInstalled = store.localModelInstalled
            needsModelDownload = (engineMode == .local && !isLocalModelInstalled)
            if engineMode == .local {
                routeBadge = "iPhone"
                isMacReachable = true
                hasConfirmedMacOffline = false
            }
            if let reqID = pendingLocalStartRequestID,
               store.companionAckRequestID == reqID {
                pendingLocalStartRequestID = nil
                isCompanionConnected = true
                if engineMode == .remote {
                    isMacReachable = store.companionMacReachable || store.wasMacRecentlyReachable() || isMacReachable
                    hasConfirmedMacOffline = !isMacReachable && store.hasLocalHeartbeatBridge && !store.companionMacReachable
                }
                if case .starting = state {
                    inlineBaseContext = nil
                    insertedLivePreview = ""
                    let started = Date()
                    recordingStartedAt = started
                    store.markActiveRecording(requestId: reqID, startedAt: started.timeIntervalSince1970)
                    state = .recording(requestId: reqID)
                    startPreviewPolling(config: store.load(), requestId: reqID)
                }
                return
            }
            if store.isCompanionLocallyAlive() {
                isActivatingMic = false
                isCompanionConnected = true
                isSleepingForBattery = false
                needsCompanionWakeInApp = false
                if engineMode == .remote {
                    isMacReachable = store.companionMacReachable || isMacReachable
                    if store.companionMacReachable {
                        hasConfirmedMacOffline = false
                    }
                }
                macModelName = store.companionModelName
                if case .error = state, !hasPendingRetryAudio, store.companionState != "error" {
                    state = .idle
                }
                if store.companionState == "error", case .recording = state {
                    previewTask?.cancel()
                    previewTask = nil
                    localPreviewTask?.cancel()
                    localPreviewTask = nil
                    store.pendingRequestID = nil
                    resetInlinePreviewState()
                    state = .error(store.companionLastError ?? "Erro no microfone.")
                } else if store.companionState == "error", case .starting = state {
                    pendingLocalStartRequestID = nil
                    activeTask?.cancel()
                    activeTask = nil
                    store.pendingRequestID = nil
                    state = .error(store.companionLastError ?? "Erro no microfone.")
                } else if case .transcribing(let reqID) = state,
                          store.completedResultRequestID == reqID,
                          store.completedResultText != nil {
                    _ = consumeLocalCompletedResult(requestId: reqID, clearPending: true)
                } else if pendingAutoRecordOnWake {
                    pendingAutoRecordOnWake = false
                    if state == .idle,
                       hasOpenAccess,
                       !needsModelDownload,
                       store.autoRecordOnOpen,
                       store.micActivationMode == .alwaysReady {
                        startDictation()
                    }
                }
            } else if store.companionState == "offline" {
                isCompanionConnected = false
                let autoSleeping = store.hasLocalHeartbeatBridge && Self.isAutoSleep(store.companionSleepReason)
                isSleepingForBattery = autoSleeping
                needsCompanionWakeInApp = autoSleeping
            }
        case .previewUpdated:
            if case .recording(let reqID) = state,
               store.livePreviewRequestID == reqID,
               let text = store.livePreviewText?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty {
                livePreviewText = text
            }
        case .resultReady:
            if case .transcribing(let reqID) = state {
                _ = consumeLocalCompletedResult(requestId: reqID, clearPending: true)
            } else if case .recording(let reqID) = state {
                _ = consumeLocalCompletedResult(requestId: reqID, clearPending: true)
            } else if store.isCompletedResultFresh(),
                      let completedReqID = store.completedResultRequestID?.nilIfEmpty {
                _ = consumeLocalCompletedResult(requestId: completedReqID, clearPending: true)
            }
        case .localCommand:
            break
        }
    }

    private func refreshPing(config: PairingConfig) async {
        routeBadge = Self.routeBadge(for: config)
        do {
            let ping = try await client.ping(config: config)
            isMacReachable = ping.ok
            hasConfirmedMacOffline = !ping.ok
            if ping.ok {
                store.markMacReachable()
            }
            if store.micActivationMode == .onClick || store.hasLocalHeartbeatBridge {
                isCompanionConnected = store.isCompanionLocallyAlive()
            } else {
                isCompanionConnected = ping.companionConnected || store.isCompanionLocallyAlive()
            }
            macModelName = ping.modelName
        } catch {
            let locallyAlive = store.isCompanionLocallyAlive()
            isMacReachable = false
            hasConfirmedMacOffline = true
            isCompanionConnected = locallyAlive
        }
    }

    private static func isAutoSleep(_ reason: CompanionSleepReason?) -> Bool {
        switch reason {
        case .idleTimeout, .screenLocked, .lowPowerMode:
            return true
        case .manual, .none:
            return false
        }
    }

    private static func routeBadge(for config: PairingConfig?) -> String {
        guard let config else { return "Local" }
        return config.baseURL.lowercased().hasPrefix("https://") ? "VPS TLS" : "Local"
    }
}

private extension String {
    var nilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
