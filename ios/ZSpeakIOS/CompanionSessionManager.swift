import CryptoKit
import Darwin
import Foundation
import Observation
import UIKit
import UserNotifications

/// Orquestra a sessão em background do App Companheiro iOS:
/// executa transcrição 100% local (Parakeet Ultra via ANE) ou remota (Mac/VPS) sob demanda do teclado.
@MainActor
@Observable
final class CompanionSessionManager {
    enum SessionPhase: Equatable {
        case idle
        case standby
        case recording(requestId: String)
        case transcribing(requestId: String)
        case error(String)
    }

    static let warmWindowSeconds: TimeInterval = 60 * 60

    var pairingConfig: PairingConfig?
    var phase: SessionPhase = .idle
    var isMacReachable = false
    var macModelName = "Parakeet Ultra"
    var isMacModelReady = false
    var livePreviewText = ""
    var lastTranscriptionText = ""
    var lastProcessingMs: Int?
    var statusMessage = "Baixe o modelo Parakeet Ultra para ditar 100% offline no iPhone."
    var warmSessionExpiresAt: Date?
    var routeBadge: String {
        if engineMode == .local {
            return "iPhone ANE"
        }
        return pairingConfig?.baseURL.lowercased().hasPrefix("https://") == true ? "VPS TLS" : "Local"
    }
    var activeModelDisplayName: String {
        engineMode == .local ? (localEngine?.modelDisplayName ?? "Parakeet Ultra") : macModelName
    }
    var canActivateBackgroundSession: Bool {
        if engineMode == .local {
            return localModelStatus.isInstalled || store.localModelInstalled
        }
        return pairingConfig != nil
    }
    var engineMode: TranscriptionEngineMode {
        didSet {
            guard oldValue != engineMode else { return }
            store.transcriptionEngineMode = engineMode
            handleEngineModeChanged(from: oldValue, to: engineMode)
        }
    }
    var localLivePreviewEnabled: Bool {
        didSet {
            store.localLivePreviewEnabled = localLivePreviewEnabled
        }
    }
    var localModelStatus: LocalModelStatus = .notDownloaded
    var localModelDiskBytes: Int64 = 0
    var shouldPresentVocabularySheet = false
    let vocabularyStore: IOSVocabularyStore

    // MARK: - Conta Multi-Tenant & Nuvem

    var cloudUser: CloudUserProfile?
    var cloudSessions: [CloudSessionInfo] = []
    var isCloudSyncing = false
    var isCloudSessionExpired = false
    var lastCloudSyncAt: String?
    var cloudErrorMessage: String?
    var isCloudAuthenticated: Bool {
        cloudUser != nil && (cloudAccountStore.token?.isEmpty == false) && !isCloudSessionExpired
    }

    var hapticEnabled: Bool {
        didSet {
            store.hapticEnabled = hapticEnabled
        }
    }
    var autoRecordOnOpen: Bool {
        didSet {
            store.autoRecordOnOpen = autoRecordOnOpen
        }
    }
    var micActivationMode: MicActivationMode {
        didSet {
            store.micActivationMode = micActivationMode
            if micActivationMode == .onClick {
                if autoRecordOnOpen {
                    autoRecordOnOpen = false
                }
                if isBackgroundSessionActive {
                    deactivateBackgroundSession(reason: .manual)
                } else {
                    statusMessage = "Microfone configurado para abrir apenas ao clicar em Falar."
                }
            } else {
                Task {
                    await ensureBackgroundSessionIfAuthorized()
                }
            }
        }
    }
    var micSleepTimeout: MicSleepTimeoutOption {
        didSet {
            store.micSleepTimeout = micSleepTimeout
            if micSleepTimeout == .never && sleepOnScreenLock {
                sleepOnScreenLock = false
            }
            if oldValue != micSleepTimeout && isBackgroundSessionActive {
                touchActivity()
            } else {
                scheduleAutoSleepTimer()
            }
        }
    }
    var sleepOnScreenLock: Bool {
        didSet {
            store.sleepOnScreenLock = sleepOnScreenLock
            if !sleepOnScreenLock {
                screenLockedAt = nil
            }
            scheduleAutoSleepTimer()
        }
    }
    private(set) var isLowPowerModeEnabled = ProcessInfo.processInfo.isLowPowerModeEnabled
    private(set) var isBackgroundSessionActive = false
    var hasPendingRetryAudio = false
    var pendingRetryDurationSeconds: Double = 0
    var pendingRetryError: String?
    var isExternalCapturePresented = false
    var externalCaptureCompletedText: String?
    var isActivatedReturnPromptVisible = false
    var liveAudioLevel: Float = 0
    var recordingStartedAt: Date?
    var availableUpdate: RemoteOTAReleaseInfo?
    var isCheckingUpdate = false
    var isInstallingUpdate = false
    var updateStatusMessage: String?
    var otaInstallStage: OTAInstallStage = .idle
    var recentlyInstalledVersion: String?

    private let store: PairingConfigStore
    private let retryStore: PendingAudioRetryStore
    private let historyStore: TranscriptionHistoryStore
    private let client: ZSpeakAPIClient
    private let cloudAccountStore: CloudAccountStore
    private let cloudSyncClient: any CloudSyncClientProtocol
    private let localEngine: (any LocalASREngineProtocol)?
    private let recorder = BackgroundAudioRecorder()
    private let sessionID = UUID().uuidString
    private let enableRemotePollFallback: Bool
    private let otaHandoffDelayMs: UInt64
    private let modelIdleUnloadDelaySeconds: TimeInterval
    private let shouldScheduleOTANotification: Bool
    private let onTerminateForOTAInstall: @MainActor () -> Void
    private var pollTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var levelMeterTask: Task<Void, Never>?
    private var autoSleepTask: Task<Void, Never>?
    private var modelIdleUnloadTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var otaProgressTask: Task<Void, Never>?
    private var modelDownloadTask: Task<Void, Never>?
    private var modelWarmLoadTask: Task<Bool, Error>?
    private var modelWarmUpTask: Task<Void, Never>?
    private var cloudSyncDebounceTask: Task<Void, Never>?
    private var pendingCloudResync = false
    private var localLiveSession: LocalLiveTranscriptionSession?
    private var localLiveAudioPipe: LocalLiveAudioChunkPipe?
    private var localLiveStartTask: Task<Void, Never>?
    private var localLivePumpTask: Task<Void, Never>?
    private var localLiveSessionID: String?
    private var darwinObserver: SharedDarwinObserver?
    nonisolated(unsafe) private var appLifecycleObservers: [NSObjectProtocol] = []
    private var activeRequestID: String?
    private var startingRequestID: String?
    private var pendingStopRequestID: String?
    private var pendingCancelRequestID: String?
    private var startTask: Task<Void, Never>?
    private var transcriptionTask: Task<Void, Never>?
    private var cancelledRequestIDs: Set<String> = []
    private var backgroundActivationTask: Task<Void, Never>?
    private var lastActivityAt = Date()
    private var screenLockedAt: Date?
    private var lastUpdateCheckAt: Date?
    private var isRecoveringEngine = false
    private var sawSystemInstallPrompt = false
    private var pendingInstallTarget: (version: String, build: Int)?
    private let currentAppVersion: String
    private let currentAppBuild: Int

    init(
        store: PairingConfigStore = PairingConfigStore(),
        retryStore: PendingAudioRetryStore? = nil,
        historyStore: TranscriptionHistoryStore = TranscriptionHistoryStore(),
        client: ZSpeakAPIClient = ZSpeakAPIClient(),
        cloudAccountStore: CloudAccountStore = CloudAccountStore(),
        cloudSyncClient: any CloudSyncClientProtocol = CloudSyncClient(),
        localEngine: (any LocalASREngineProtocol)? = nil,
        vocabularyStore: IOSVocabularyStore? = nil,
        enableRemotePollFallback: Bool = !PairingConfigStore.isSharedAppGroupAvailable,
        otaHandoffDelayMs: UInt64 = OTAInstallProgressEstimator.handoffDelayMs,
        modelIdleUnloadDelaySeconds: TimeInterval = BatterySleepPolicy.modelIdleUnloadSeconds,
        shouldScheduleOTANotification: Bool = true,
        currentAppVersion: String? = nil,
        currentAppBuild: Int? = nil,
        onTerminateForOTAInstall: @escaping @MainActor () -> Void = { Darwin.exit(0) }
    ) {
        self.currentAppVersion = currentAppVersion
            ?? (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0")
        self.currentAppBuild = currentAppBuild
            ?? (Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0") ?? 0)
        self.store = store
        if store.micActivationMode == .onClick {
            store.micActivationMode = .alwaysReady
        }
        self.retryStore = retryStore ?? PendingAudioRetryStore(configStore: store, cloudAccountStore: cloudAccountStore)
        self.historyStore = historyStore
        self.client = client
        self.cloudAccountStore = cloudAccountStore
        self.cloudSyncClient = cloudSyncClient
        self.localEngine = localEngine
        self.vocabularyStore = vocabularyStore ?? IOSVocabularyStore()
        self.cloudUser = cloudAccountStore.currentUser
        self.isCloudSessionExpired = cloudAccountStore.sessionExpired
        self.lastCloudSyncAt = cloudAccountStore.lastSyncAt
        self.enableRemotePollFallback = enableRemotePollFallback
        self.otaHandoffDelayMs = otaHandoffDelayMs
        self.modelIdleUnloadDelaySeconds = modelIdleUnloadDelaySeconds
        self.shouldScheduleOTANotification = shouldScheduleOTANotification
        self.onTerminateForOTAInstall = onTerminateForOTAInstall
        self.pairingConfig = store.load()
        self.engineMode = store.transcriptionEngineMode
        self.localLivePreviewEnabled = store.localLivePreviewEnabled
        self.lastTranscriptionText = store.lastText ?? ""
        self.lastProcessingMs = store.lastLatencyMs
        self.hapticEnabled = store.hapticEnabled
        self.autoRecordOnOpen = store.autoRecordOnOpen
        self.micActivationMode = .alwaysReady
        self.micSleepTimeout = store.micSleepTimeout
        self.sleepOnScreenLock = store.sleepOnScreenLock
        self.darwinObserver = SharedDarwinObserver(events: [.localCommand]) { [weak self] _ in
            self?.handleLocalControlIfPending()
        }
        self.recorder.onEngineRecovered = { [weak self] in
            guard let self, self.isBackgroundSessionActive else { return }
            self.publishHeartbeat()
            SharedDarwinBridge.post(.companionStateChanged)
        }
        self.recorder.onSessionDeactivatedBySystem = { [weak self] in
            guard let self else { return }
            self.autoSleepTask?.cancel()
            self.autoSleepTask = nil
            self.modelIdleUnloadTask?.cancel()
            self.modelIdleUnloadTask = nil
            self.isBackgroundSessionActive = false
            self.warmSessionExpiresAt = nil
            self.store.companionSleepReason = .idleTimeout
            switch self.phase {
            case .transcribing, .recording:
                // Deixa o fluxo de finalização concluir e publicar offline ao terminar.
                break
            default:
                self.phase = .idle
                self.statusMessage = "Áudio externo retomado. Toque em Falar para religar o microfone."
                self.publishHeartbeat(stateOverride: "offline")
                SharedDarwinBridge.post(.companionStateChanged)
                Task {
                    await self.unloadLocalModelIfLoaded()
                }
            }
        }

        if let completedVer = store.consumeCompletedOTAInstall(
            currentVersion: self.currentAppVersion,
            currentBuild: self.currentAppBuild
        ) {
            if shouldScheduleOTANotification {
                UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["zspeak.ota.installed"])
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["zspeak.ota.installed"])
            }
            self.recentlyInstalledVersion = completedVer
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(8))
                if self?.recentlyInstalledVersion == completedVer {
                    self?.recentlyInstalledVersion = nil
                }
            }
        }
        registerLifecycleObservers()
        refreshPendingRetryState()
        self.vocabularyStore.onLocalRecordMutated = { [weak self] id in
            self?.cloudAccountStore.markVocabularyDirty(id.uuidString)
        }
        self.vocabularyStore.onLocalMutation = { [weak self] in
            self?.scheduleCloudSync()
        }

        if isCloudAuthenticated {
            Task { @MainActor [weak self] in
                await self?.syncCloudNow(userInitiated: false)
            }
        }

        if engineMode == .local {
            statusMessage = store.localModelInstalled
                ? "Parakeet Ultra pronto para ditar offline no iPhone."
                : "Baixe o modelo Parakeet Ultra para ditar 100% offline no iPhone."
            Task {
                await refreshLocalModelState()
                await ensureBackgroundSessionIfAuthorized()
                if pairingConfig != nil {
                    await refreshConnection()
                }
            }
        } else if pairingConfig != nil {
            statusMessage = micActivationMode == .alwaysReady
                ? "Pareado com o Mac. Ative a sessão para ditar direto do teclado."
                : "Pareado com o Mac. O microfone abre apenas ao clicar em Falar."
            Task {
                await refreshLocalModelState()
                await ensureBackgroundSessionIfAuthorized()
                await refreshConnection()
            }
        } else {
            statusMessage = "Conecte ao zspeak do seu Mac ou alterne para Local (iPhone)."
            Task {
                await refreshLocalModelState()
            }
        }
    }

    deinit {
        let center = NotificationCenter.default
        for observer in appLifecycleObservers {
            center.removeObserver(observer)
        }
    }

    // MARK: - Motor Local (Parakeet Ultra)

    func refreshLocalModelState() async {
        guard let localEngine else {
            if store.localModelInstalled {
                localModelStatus = store.localModelLoaded ? .ready(diskBytes: localModelDiskBytes) : .downloadedUnloaded(diskBytes: localModelDiskBytes)
            } else {
                localModelStatus = .notDownloaded
            }
            return
        }
        if case .downloading = localModelStatus {
            return
        }

        let installed = await localEngine.isModelInstalled()
        let loaded = installed ? await localEngine.isModelLoaded() : false
        let bytes = installed ? await localEngine.modelDiskSizeBytes() : 0

        localModelDiskBytes = bytes
        store.localModelInstalled = installed
        store.localModelLoaded = loaded

        if installed {
            localModelStatus = loaded ? .ready(diskBytes: bytes) : .downloadedUnloaded(diskBytes: bytes)
            if engineMode == .local, !isBackgroundSessionActive, case .idle = phase {
                statusMessage = "Parakeet Ultra pronto para ditar offline no iPhone."
            }
        } else {
            localModelStatus = .notDownloaded
            if engineMode == .local, !isBackgroundSessionActive, case .idle = phase {
                statusMessage = "Baixe o modelo Parakeet Ultra para ditar 100% offline no iPhone."
            }
        }

        if isBackgroundSessionActive {
            publishHeartbeat()
        } else {
            store.updateCompanionHeartbeat(
                state: "offline",
                macReachable: engineMode == .local ? true : isMacReachable,
                modelName: activeModelDisplayName
            )
        }
        SharedDarwinBridge.post(.companionStateChanged)
    }

    func downloadLocalModel() {
        guard let localEngine else {
            localModelStatus = .error("Motor local indisponível neste build.")
            return
        }
        guard !localModelStatus.isDownloading else { return }

        modelDownloadTask?.cancel()
        localModelStatus = .downloading(progress: 0.01, detail: "Conectando ao repositório...")
        statusMessage = "Baixando Parakeet Ultra para o iPhone..."
        UIApplication.shared.isIdleTimerDisabled = true

        modelDownloadTask = Task { @MainActor [weak self] in
            defer {
                UIApplication.shared.isIdleTimerDisabled = false
                self?.modelDownloadTask = nil
            }
            guard let self else { return }
            do {
                try await localEngine.downloadAndLoad { progress in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if case .downloading = self.localModelStatus {
                            let detail = Self.describeDownloadProgress(progress)
                            self.localModelStatus = .downloading(
                                progress: max(0.01, min(1.0, progress.fractionCompleted)),
                                detail: detail
                            )
                        }
                    }
                }
                try Task.checkCancellation()
                let bytes = await localEngine.modelDiskSizeBytes()
                self.localModelDiskBytes = bytes
                self.store.localModelInstalled = true
                self.store.localModelLoaded = true
                self.localModelStatus = .ready(diskBytes: bytes)
                if case .error = self.phase {
                    self.phase = self.isBackgroundSessionActive ? .standby : .idle
                }
                self.statusMessage = "Parakeet Ultra instalado e pronto no Neural Engine!"
                self.publishHeartbeat(stateOverride: self.isBackgroundSessionActive ? nil : "offline")
                SharedDarwinBridge.post(.companionStateChanged)
                await self.ensureBackgroundSessionIfAuthorized()
            } catch is CancellationError {
                await self.refreshLocalModelState()
                self.statusMessage = "Download do modelo cancelado."
            } catch {
                self.store.localModelLoaded = false
                let installed = await localEngine.isModelInstalled()
                self.store.localModelInstalled = installed
                self.localModelStatus = .error(error.localizedDescription)
                self.statusMessage = "Falha ao baixar modelo: \(error.localizedDescription)"
                SharedDarwinBridge.post(.companionStateChanged)
            }
        }
    }

    func cancelLocalModelDownload() {
        modelDownloadTask?.cancel()
        modelDownloadTask = nil
        UIApplication.shared.isIdleTimerDisabled = false
        Task {
            await refreshLocalModelState()
        }
    }

    func loadLocalModelIntoMemory() async {
        do {
            let loaded = try await ensureLocalModelLoaded()
            if loaded {
                await localEngine?.warmUpIfLoaded()
                statusMessage = "Parakeet Ultra carregado no Neural Engine."
            }
        } catch {
            localModelStatus = .error(error.localizedDescription)
            statusMessage = error.localizedDescription
        }
    }

    func unloadLocalModel() async {
        await unloadLocalModelIfLoaded()
        if engineMode == .local {
            statusMessage = "Modelo liberado da RAM (continua salvo no iPhone)."
        }
    }

    func deleteLocalModel() async {
        modelDownloadTask?.cancel()
        modelDownloadTask = nil
        modelWarmUpTask?.cancel()
        modelWarmUpTask = nil
        modelWarmLoadTask?.cancel()
        modelWarmLoadTask = nil
        if engineMode == .local, isBackgroundSessionActive {
            deactivateBackgroundSession(reason: .manual)
        }
        guard let localEngine else { return }
        do {
            try await localEngine.deleteModelFromDisk()
            localModelDiskBytes = 0
            store.localModelInstalled = false
            store.localModelLoaded = false
            localModelStatus = .notDownloaded
            if engineMode == .local {
                statusMessage = "Modelo Parakeet Ultra removido do iPhone."
            }
            SharedDarwinBridge.post(.companionStateChanged)
        } catch {
            localModelStatus = .error(error.localizedDescription)
        }
    }

    @discardableResult
    private func ensureLocalModelLoaded() async throws -> Bool {
        guard let localEngine else { return false }
        if await localEngine.isModelLoaded() {
            let bytes = await localEngine.modelDiskSizeBytes()
            localModelDiskBytes = bytes
            store.localModelInstalled = true
            store.localModelLoaded = true
            localModelStatus = .ready(diskBytes: bytes)
            return true
        }
        if let existingTask = modelWarmLoadTask {
            return try await existingTask.value
        }

        localModelStatus = .loading
        let task = Task<Bool, Error> {
            try await localEngine.loadFromDiskIfInstalled()
        }
        modelWarmLoadTask = task
        defer {
            if modelWarmLoadTask == task {
                modelWarmLoadTask = nil
            }
        }

        let loaded = try await task.value
        let bytes = loaded ? await localEngine.modelDiskSizeBytes() : 0
        localModelDiskBytes = bytes
        store.localModelInstalled = loaded
        store.localModelLoaded = loaded
        localModelStatus = loaded ? .ready(diskBytes: bytes) : .notDownloaded
        SharedDarwinBridge.post(.companionStateChanged)
        return loaded
    }

    private func warmLoadLocalModelInBackground(includeWarmup: Bool = true) {
        guard engineMode == .local, localEngine != nil else { return }
        modelWarmUpTask?.cancel()
        modelWarmUpTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let loaded = (try? await self.ensureLocalModelLoaded()) ?? false
            guard !Task.isCancelled, loaded, self.engineMode == .local else { return }
            if includeWarmup {
                if case .transcribing = self.phase {
                    return
                }
                await self.localEngine?.warmUpIfLoaded()
            }
            guard !Task.isCancelled, self.isBackgroundSessionActive else { return }
            switch self.phase {
            case .recording, .transcribing:
                break
            default:
                // Agenda descarga da RAM após inatividade para impedir que o Jetsam do iOS mate o app em background.
                self.scheduleModelIdleUnload()
            }
        }
    }

    private func unloadLocalModelIfLoaded() async {
        modelWarmUpTask?.cancel()
        modelWarmUpTask = nil
        modelWarmLoadTask?.cancel()
        modelWarmLoadTask = nil
        guard let localEngine else { return }
        let wasLoaded = await localEngine.isModelLoaded()
        guard wasLoaded else { return }
        await localEngine.unloadFromMemory()
        store.localModelLoaded = false
        let installed = await localEngine.isModelInstalled()
        store.localModelInstalled = installed
        let bytes = installed ? await localEngine.modelDiskSizeBytes() : 0
        localModelDiskBytes = bytes
        localModelStatus = installed ? .downloadedUnloaded(diskBytes: bytes) : .notDownloaded
        SharedDarwinBridge.post(.companionStateChanged)
    }

    private static func describeDownloadProgress(_ progress: LocalModelProgress) -> String {
        switch progress.phase {
        case .idle, .listing:
            return "Listando arquivos do Parakeet Ultra..."
        case .downloading(let completed, let total):
            if total > 0 {
                return "Baixando arquivos (\(completed)/\(total))..."
            }
            return "Baixando pesos do Parakeet Ultra (~603 MB)..."
        case .compiling(let modelName):
            return "Compilando \(modelName) para o Neural Engine..."
        }
    }

    private func handleEngineModeChanged(from oldMode: TranscriptionEngineMode, to newMode: TranscriptionEngineMode) {
        if newMode == .local {
            pollTask?.cancel()
            pollTask = nil
            statusMessage = store.localModelInstalled
                ? "Modo local ativo (Parakeet Ultra no iPhone)."
                : "Baixe o modelo Parakeet Ultra para ditar 100% offline no iPhone."
            if isBackgroundSessionActive && !canActivateBackgroundSession {
                deactivateBackgroundSession(reason: .manual)
            } else {
                Task {
                    await refreshLocalModelState()
                    await ensureBackgroundSessionIfAuthorized()
                }
            }
        } else {
            Task {
                await unloadLocalModelIfLoaded()
            }
            if let config = pairingConfig {
                statusMessage = "Modo remoto ativo (Mac/VPS)."
                if isBackgroundSessionActive && enableRemotePollFallback {
                    startPollLoop(config: config)
                }
                Task {
                    await refreshConnection()
                }
            } else {
                if isBackgroundSessionActive {
                    deactivateBackgroundSession(reason: .manual)
                }
                statusMessage = "Pareie com o Mac para usar o modo remoto."
            }
        }
        publishHeartbeat(stateOverride: isBackgroundSessionActive ? nil : "offline")
        SharedDarwinBridge.post(.companionStateChanged)
    }

    // MARK: - Pareamento e URLs

    func applyPairingString(_ raw: String) -> Bool {
        guard let parsed = PairingConfig.parse(pairingString: raw) else {
            phase = .error("Código de pareamento inválido. Use o QR Code do Mac.")
            return false
        }
        store.save(parsed)
        pairingConfig = parsed
        phase = isBackgroundSessionActive ? .standby : .idle
        statusMessage = "Pareado com \(parsed.baseURL)"
        Task {
            await refreshConnection()
        }
        return true
    }

    func pairWithLocalSimulatorMac() {
        let local = PairingConfig(
            baseURL: "http://127.0.0.1:48731",
            token: pairingConfig?.token ?? "simulator-token"
        )
        store.save(local)
        pairingConfig = local
        Task {
            await refreshConnection()
        }
    }

    func clearPairing() {
        if engineMode == .remote {
            deactivateBackgroundSession()
        }
        store.clear()
        pairingConfig = nil
        isMacReachable = false
        if engineMode == .remote {
            phase = .idle
            statusMessage = "Pareamento removido."
        } else {
            statusMessage = "Pareamento com o Mac removido. Modo local segue ativo."
        }
    }

    func copyPairingCodeToPasteboard() {
        guard let pairingConfig else { return }
        UIPasteboard.general.string = pairingConfig.pairingURLString
        statusMessage = "Código copiado. Abra o teclado zspeak e toque em \"Colar código\"."
    }

    func handleIncomingURL(_ url: URL) {
        let raw = url.absoluteString
        let host = url.host?.lowercased()
        if host == "pair" {
            _ = applyPairingString(raw)
            return
        }

        if host == "download-model" {
            isExternalCapturePresented = false
            externalCaptureCompletedText = nil
            if engineMode != .local {
                engineMode = .local
            }
            Task {
                await refreshLocalModelState()
                if !self.localModelStatus.isInstalled && !self.localModelStatus.isDownloading {
                    self.downloadLocalModel()
                }
            }
            return
        }

        if host == "vocabulary" {
            isExternalCapturePresented = false
            shouldPresentVocabularySheet = true
            return
        }

        if host == "activate" {
            store.micSessionExplicitlyDisabled = false
            store.companionSleepReason = nil
            isExternalCapturePresented = false
            externalCaptureCompletedText = nil
            isActivatedReturnPromptVisible = false
            Task {
                await activateBackgroundSession()
                if self.isBackgroundSessionActive, UIApplication.shared.applicationState != .background {
                    self.isActivatedReturnPromptVisible = true
                }
            }
            return
        }

        if host == "settings" {
            isExternalCapturePresented = false
            Task {
                await refreshLocalModelState()
                if pairingConfig != nil {
                    await refreshConnection()
                }
            }
            return
        }

        if host == "record" {
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let reqID = components?.queryItems?.first(where: { $0.name == "req" })?.value ?? UUID().uuidString
            store.micSessionExplicitlyDisabled = false
            store.companionSleepReason = nil
            isActivatedReturnPromptVisible = false
            isExternalCapturePresented = true
            externalCaptureCompletedText = nil
            startTask?.cancel()
            transcriptionTask?.cancel()
            transcriptionTask = nil
            if recorder.isCapturing {
                recorder.cancelCapture()
            }
            cancelledRequestIDs.remove(reqID)
            pendingStopRequestID = nil
            pendingCancelRequestID = nil
            startTask = Task {
                await handleColdStartRecord(requestId: reqID)
            }
        }
    }

    // MARK: - Sessão em Background

    func ensureBackgroundSessionIfAuthorized() async {
        guard micActivationMode == .alwaysReady,
              !store.micSessionExplicitlyDisabled,
              canActivateBackgroundSession,
              recorder.hasMicrophonePermission() else {
            return
        }
        if !isBackgroundSessionActive {
            await activateBackgroundSession()
        } else if !recorder.isLiveAudioRunning {
            try? await recorder.warmUp()
            publishHeartbeat()
            SharedDarwinBridge.post(.companionStateChanged)
            touchActivity()
        } else {
            touchActivity()
        }
    }

    func notifyEnteredBackground() {
        isActivatedReturnPromptVisible = false
        switch phase {
        case .recording, .transcribing:
            break
        default:
            if isExternalCapturePresented && externalCaptureCompletedText != nil {
                isExternalCapturePresented = false
                externalCaptureCompletedText = nil
            }
            if engineMode == .local && store.localModelLoaded {
                scheduleModelIdleUnload()
            }
        }
        guard isBackgroundSessionActive, recorder.isLiveAudioRunning else { return }
        publishHeartbeat()
        SharedDarwinBridge.post(.companionStateChanged)
    }

    func dismissActivatedReturnPrompt() {
        isActivatedReturnPromptVisible = false
    }

    func toggleBackgroundSession() {
        if isBackgroundSessionActive {
            store.micSessionExplicitlyDisabled = true
            deactivateBackgroundSession(reason: .manual)
        } else {
            store.micSessionExplicitlyDisabled = false
            store.companionSleepReason = nil
            Task {
                await activateBackgroundSession()
            }
        }
    }

    func activateBackgroundSession() async {
        if let existing = backgroundActivationTask {
            await existing.value
            return
        }
        var createdTask: Task<Void, Never>?
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if let createdTask, self.backgroundActivationTask == createdTask {
                    self.backgroundActivationTask = nil
                }
            }
            await self.performActivateBackgroundSession()
        }
        createdTask = task
        backgroundActivationTask = task
        await task.value
    }

    private func performActivateBackgroundSession() async {
        if isBackgroundSessionActive && recorder.isLiveAudioRunning {
            switch phase {
            case .recording, .transcribing:
                return
            default:
                break
            }
        }
        if engineMode == .local {
            guard await ensureLocalModelInstalledOrReportError() else { return }
        } else if pairingConfig == nil {
            phase = .error("Pareie com o Mac antes de ativar a sessão.")
            return
        }

        do {
            try await recorder.warmUp()
        } catch {
            phase = .error(error.localizedDescription)
            return
        }

        store.micSessionExplicitlyDisabled = false
        store.companionSleepReason = nil
        screenLockedAt = nil
        isLowPowerModeEnabled = ProcessInfo.processInfo.isLowPowerModeEnabled
        isBackgroundSessionActive = true
        phase = .standby
        statusMessage = engineMode == .local
            ? "Sessão local pronta! Pode ditar direto do teclado em qualquer app."
            : "Sessão ativa! Pode voltar ao app onde quer escrever."

        touchActivity()
        publishHeartbeat(stateOverride: "ready")
        SharedDarwinBridge.post(.companionStateChanged)

        if engineMode == .local {
            // Pré-carrega o Parakeet Ultra ao ativar; aquece o grafo completo em foreground fora da captura imediata.
            let shouldWarmUp = !isExternalCapturePresented && UIApplication.shared.applicationState != .background
            warmLoadLocalModelInBackground(includeWarmup: shouldWarmUp)
        } else if let config = pairingConfig {
            if enableRemotePollFallback {
                startPollLoop(config: config)
            }
            await refreshConnection()
        }
    }

    func deactivateBackgroundSession(reason: CompanionSleepReason = .manual) {
        startTask?.cancel()
        startTask = nil
        transcriptionTask?.cancel()
        transcriptionTask = nil
        modelWarmUpTask?.cancel()
        modelWarmUpTask = nil
        startingRequestID = nil
        pendingStopRequestID = nil
        pendingCancelRequestID = nil
        previewTask?.cancel()
        previewTask = nil
        watchdogTask?.cancel()
        watchdogTask = nil
        autoSleepTask?.cancel()
        autoSleepTask = nil
        modelIdleUnloadTask?.cancel()
        modelIdleUnloadTask = nil
        livePreviewText = ""
        pollTask?.cancel()
        pollTask = nil
        stopLevelMeter()
        recorder.onCapturedSamples = nil
        isBackgroundSessionActive = false
        activeRequestID = nil
        recordingStartedAt = nil
        warmSessionExpiresAt = nil
        screenLockedAt = nil
        store.companionStartingRequestID = nil
        store.companionAckRequestID = nil
        store.clearActiveRecording()
        store.publishAudioLevel(0)
        recorder.stopEngine()
        store.companionSleepReason = reason
        store.updateCompanionHeartbeat(
            state: "offline",
            macReachable: engineMode == .local ? true : isMacReachable,
            modelName: activeModelDisplayName
        )
        SharedDarwinBridge.post(.companionStateChanged)

        Task {
            await cancelLocalLivePreview()
            await unloadLocalModelIfLoaded()
        }

        if engineMode == .remote, enableRemotePollFallback, let config = pairingConfig {
            Task {
                try? await client.sendStatus(config: config, requestId: nil, state: "offline")
            }
        }
        phase = .idle
        switch reason {
        case .idleTimeout:
            statusMessage = "Microfone desligado automaticamente após inatividade para economizar bateria."
        case .screenLocked:
            statusMessage = "Microfone desligado após bloquear a tela para economizar bateria."
        case .lowPowerMode:
            statusMessage = "Microfone desligado no Modo Pouca Energia para economizar bateria."
        case .manual:
            statusMessage = "Sessão em background encerrada."
        }
    }

    private func touchActivity() {
        lastActivityAt = Date()
        scheduleAutoSleepTimer()
    }

    private func scheduleAutoSleepTimer() {
        autoSleepTask?.cancel()
        autoSleepTask = nil

        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        isLowPowerModeEnabled = lowPower

        guard isBackgroundSessionActive else {
            warmSessionExpiresAt = nil
            return
        }

        guard let next = BatterySleepPolicy.nextSleepDeadline(
            lastActivityAt: lastActivityAt,
            screenLockedAt: screenLockedAt,
            option: micSleepTimeout,
            sleepOnScreenLock: sleepOnScreenLock,
            isLowPowerMode: lowPower
        ) else {
            warmSessionExpiresAt = nil
            return
        }

        warmSessionExpiresAt = next.deadline
        let delaySeconds = max(0.5, next.deadline.timeIntervalSinceNow)
        autoSleepTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delaySeconds))
            guard let self, !Task.isCancelled, self.isBackgroundSessionActive else { return }
            if self.recorder.isCapturing { return }
            switch self.phase {
            case .recording, .transcribing:
                return
            default:
                break
            }
            guard let fresh = BatterySleepPolicy.nextSleepDeadline(
                lastActivityAt: self.lastActivityAt,
                screenLockedAt: self.screenLockedAt,
                option: self.micSleepTimeout,
                sleepOnScreenLock: self.sleepOnScreenLock,
                isLowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled
            ) else {
                self.warmSessionExpiresAt = nil
                return
            }
            if Date() >= fresh.deadline {
                self.deactivateBackgroundSession(reason: fresh.reason)
            } else {
                self.scheduleAutoSleepTimer()
            }
        }
    }

    private func scheduleModelIdleUnload() {
        modelIdleUnloadTask?.cancel()
        modelIdleUnloadTask = nil
        // Libera o modelo Core ML (~603 MB) da RAM após inatividade mesmo em sessões longas (20 min / Nunca),
        // mantendo o áudio keep-alive (~25 MB) ativo para o Jetsam do iOS não encerrar o app em segundo plano.
        guard engineMode == .local,
              localEngine != nil else {
            return
        }
        let delay = max(0.01, modelIdleUnloadDelaySeconds)
        modelIdleUnloadTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            if self.recorder.isCapturing { return }
            switch self.phase {
            case .recording, .transcribing:
                return
            default:
                await self.unloadLocalModelIfLoaded()
            }
        }
    }

    // MARK: - Gravação Direta e Cold Start

    func toggleManualRecording() {
        Task {
            switch phase {
            case .recording(let reqID):
                await finishAndTranscribe(requestId: reqID)
            default:
                let reqID = UUID().uuidString
                await beginRecording(requestId: reqID)
            }
        }
    }

    private func handleColdStartRecord(requestId: String) async {
        guard !Task.isCancelled, !cancelledRequestIDs.contains(requestId) else { return }
        if micActivationMode == .alwaysReady {
            await activateBackgroundSession()
            guard !Task.isCancelled, !cancelledRequestIDs.contains(requestId) else { return }
            if isBackgroundSessionActive {
                await beginRecording(requestId: requestId)
            } else if engineMode == .remote, let config = pairingConfig, case .error(let msg) = phase {
                try? await client.sendStatus(config: config, requestId: requestId, state: "error", detail: msg)
            }
            return
        }

        await beginRecording(requestId: requestId)
    }

    func retryPendingTranscription() {
        guard let reqID = retryStore.metadata?.requestId.nilIfEmpty,
              let pcmData = retryStore.load(ifMatching: reqID) else {
            refreshPendingRetryState()
            return
        }

        if engineMode == .local {
            let samples = PCM16AudioEncoder.decodePCM16LE(pcmData)
            cancelledRequestIDs.remove(reqID)
            transcriptionTask?.cancel()
            transcriptionTask = Task {
                await processLocalTranscription(samples: samples, requestId: reqID)
            }
            return
        }

        guard let config = pairingConfig else {
            phase = .error("Pareie com o Mac antes de reenviar.")
            return
        }
        cancelledRequestIDs.remove(reqID)
        transcriptionTask?.cancel()
        transcriptionTask = Task {
            await sendFinalTranscription(config: config, pcmData: pcmData, requestId: reqID)
        }
    }

    func discardPendingRetry() {
        retryStore.clear()
        refreshPendingRetryState()
        if case .error = phase {
            phase = isBackgroundSessionActive ? .standby : .idle
            statusMessage = "Gravação pendente descartada."
        }
    }

    private func markRequestCancelled(_ requestId: String?) {
        guard let requestId, !requestId.isEmpty else { return }
        if cancelledRequestIDs.count > 64 {
            cancelledRequestIDs.removeAll(keepingCapacity: true)
        }
        cancelledRequestIDs.insert(requestId)
        if store.completedResultRequestID == requestId {
            store.clearCompletedResult()
        }
    }

    func cancelActiveRecording(requestId explicitRequestID: String? = nil) {
        let transcribingReq: String?
        if case .transcribing(let reqID) = phase {
            transcribingReq = reqID
        } else {
            transcribingReq = nil
        }
        let canceledReq = explicitRequestID ?? activeRequestID ?? startingRequestID ?? transcribingReq
        markRequestCancelled(explicitRequestID)
        markRequestCancelled(activeRequestID)
        markRequestCancelled(startingRequestID)
        markRequestCancelled(transcribingReq)

        startTask?.cancel()
        startTask = nil
        transcriptionTask?.cancel()
        transcriptionTask = nil
        startingRequestID = nil
        pendingStopRequestID = nil
        pendingCancelRequestID = nil
        previewTask?.cancel()
        previewTask = nil
        watchdogTask?.cancel()
        watchdogTask = nil
        stopLevelMeter()
        recorder.onCapturedSamples = nil
        livePreviewText = ""
        store.clearLivePreview()
        store.clearLocalControl()
        store.companionStartingRequestID = nil
        store.companionAckRequestID = nil
        if let canceledReq, store.pendingRequestID == canceledReq {
            store.pendingRequestID = nil
        }
        recorder.cancelCapture()
        if micActivationMode == .onClick && !isBackgroundSessionActive {
            recorder.stopEngine()
        }
        activeRequestID = nil
        recordingStartedAt = nil
        store.clearActiveRecording()
        phase = isBackgroundSessionActive ? .standby : .idle
        statusMessage = "Gravação cancelada."
        isExternalCapturePresented = false
        externalCaptureCompletedText = nil
        if isBackgroundSessionActive {
            touchActivity()
            scheduleModelIdleUnload()
        }
        publishHeartbeat(stateOverride: isBackgroundSessionActive ? "ready" : "offline")
        SharedDarwinBridge.post(.companionStateChanged)
        Task {
            await cancelLocalLivePreview()
        }
        if engineMode == .remote, enableRemotePollFallback, let config = pairingConfig {
            let hadBackgroundSession = isBackgroundSessionActive
            Task {
                if hadBackgroundSession, let canceledReq {
                    try? await client.sendStatus(config: config, requestId: canceledReq, state: "idle")
                } else {
                    try? await client.sendStatus(config: config, requestId: nil, state: "offline")
                }
            }
        }
    }

    private func publishHeartbeat(stateOverride: String? = nil, error: String? = nil) {
        if stateOverride == nil,
           isBackgroundSessionActive,
           !recorder.isLiveAudioRunning,
           !store.micSessionExplicitlyDisabled,
           !isRecoveringEngine {
            isRecoveringEngine = true
            Task { @MainActor [weak self] in
                defer { self?.isRecoveringEngine = false }
                guard let self, self.isBackgroundSessionActive, !self.store.micSessionExplicitlyDisabled else { return }
                try? await self.recorder.warmUp(keepSessionActive: true)
                if self.recorder.isLiveAudioRunning {
                    self.publishHeartbeat()
                } else {
                    self.publishHeartbeat(stateOverride: "offline")
                }
                SharedDarwinBridge.post(.companionStateChanged)
            }
        }

        let resolvedState: String
        if let stateOverride {
            resolvedState = stateOverride
        } else if isBackgroundSessionActive, !recorder.isLiveAudioRunning {
            if isRecoveringEngine {
                return
            }
            resolvedState = "offline"
        } else {
            switch phase {
            case .recording:
                resolvedState = "recording"
            case .transcribing:
                resolvedState = "transcribing"
            case .error:
                resolvedState = isBackgroundSessionActive ? "error" : "offline"
            case .standby:
                resolvedState = "ready"
            case .idle:
                resolvedState = isBackgroundSessionActive ? "ready" : "offline"
            }
        }
        store.updateCompanionHeartbeat(
            state: resolvedState,
            macReachable: engineMode == .local ? true : isMacReachable,
            modelName: activeModelDisplayName,
            error: error
        )
    }

    private func handleLocalControlIfPending() {
        guard let action = store.localControlAction,
              let reqID = store.localControlRequestID,
              !reqID.isEmpty else {
            return
        }
        switch action {
        case "ping":
            store.clearLocalControl()
            guard isBackgroundSessionActive else {
                if UIApplication.shared.applicationState == .active,
                   store.companionSleepReason == nil,
                   micActivationMode == .alwaysReady,
                   !store.micSessionExplicitlyDisabled,
                   canActivateBackgroundSession,
                   recorder.hasMicrophonePermission() {
                    Task {
                        await self.activateBackgroundSession()
                    }
                    return
                }
                publishHeartbeat(stateOverride: "offline")
                SharedDarwinBridge.post(.companionStateChanged)
                return
            }
            if engineMode == .local && !store.localModelLoaded && UIApplication.shared.applicationState == .active {
                warmLoadLocalModelInBackground(includeWarmup: true)
            }
            if recorder.isLiveAudioRunning {
                publishHeartbeat()
                SharedDarwinBridge.post(.companionStateChanged)
            } else {
                Task {
                    try? await self.recorder.warmUp(keepSessionActive: true)
                    self.publishHeartbeat()
                    SharedDarwinBridge.post(.companionStateChanged)
                }
            }
        case "activate":
            store.clearLocalControl()
            store.micSessionExplicitlyDisabled = false
            store.companionSleepReason = nil
            Task {
                await self.activateBackgroundSession()
            }
        case "deactivate":
            store.clearLocalControl()
            store.micSessionExplicitlyDisabled = true
            deactivateBackgroundSession(reason: .manual)
        case "start":
            store.clearLocalControl()
            let canStartInline: Bool
            if isBackgroundSessionActive {
                canStartInline = true
            } else if micActivationMode == .alwaysReady,
                      recorder.hasMicrophonePermission(),
                      UIApplication.shared.applicationState != .background {
                canStartInline = true
            } else {
                canStartInline = false
            }
            guard canStartInline else {
                // Em background sem sessão ativa, o iOS impede reativar AVAudioSession.
                // Sinaliza "offline" na hora para o teclado abrir zspeak://record no mesmo 1º toque.
                store.companionStartingRequestID = nil
                store.companionAckRequestID = nil
                publishHeartbeat(stateOverride: "offline")
                SharedDarwinBridge.post(.companionStateChanged)
                return
            }
            startTask?.cancel()
            transcriptionTask?.cancel()
            transcriptionTask = nil
            if recorder.isCapturing {
                recorder.cancelCapture()
            }
            cancelledRequestIDs.remove(reqID)
            startingRequestID = reqID
            pendingStopRequestID = nil
            pendingCancelRequestID = nil
            // ACK imediato via Darwin (< 20 ms) provando que o app está vivo e abrindo o microfone,
            // evitando falso "iOS encerrou o mic" quando Bluetooth HFP ou AVAudioSession demoram > 500 ms.
            store.companionStartingRequestID = reqID
            store.companionAckRequestID = nil
            publishHeartbeat(stateOverride: "starting")
            SharedDarwinBridge.post(.companionStateChanged)
            startTask = Task {
                self.store.micSessionExplicitlyDisabled = false
                self.store.companionSleepReason = nil
                if !self.isBackgroundSessionActive {
                    await self.activateBackgroundSession()
                }
                guard !Task.isCancelled, self.startingRequestID == reqID else {
                    if self.startingRequestID == reqID {
                        self.startingRequestID = nil
                    }
                    if self.store.companionStartingRequestID == reqID {
                        self.store.companionStartingRequestID = nil
                    }
                    return
                }
                guard self.isBackgroundSessionActive else {
                    if self.startingRequestID == reqID {
                        self.startingRequestID = nil
                    }
                    if self.store.companionStartingRequestID == reqID {
                        self.store.companionStartingRequestID = nil
                    }
                    self.publishHeartbeat(stateOverride: "offline")
                    SharedDarwinBridge.post(.companionStateChanged)
                    return
                }
                await self.beginRecording(requestId: reqID)
            }
        case "stop":
            if activeRequestID == reqID && recorder.isCapturing {
                store.clearLocalControl()
                transcriptionTask?.cancel()
                transcriptionTask = Task {
                    await self.finishAndTranscribe(requestId: reqID)
                }
            } else if startingRequestID == reqID || activeRequestID == reqID {
                // `beginRecording` ainda está subindo o `AVAudioEngine`: enfileira o stop para executar assim que o tap abrir.
                store.clearLocalControl()
                pendingStopRequestID = reqID
            }
        case "retry":
            store.clearLocalControl()
            retryPendingTranscription()
        case "cancel":
            let isTranscribingSameReq: Bool
            if case .transcribing(let currentReq) = phase, currentReq == reqID {
                isTranscribingSameReq = true
            } else {
                isTranscribingSameReq = false
            }
            if startingRequestID == reqID {
                store.clearLocalControl()
                pendingCancelRequestID = reqID
                markRequestCancelled(reqID)
                startTask?.cancel()
            } else if activeRequestID == reqID || isTranscribingSameReq || activeRequestID == nil {
                store.clearLocalControl()
                cancelActiveRecording(requestId: reqID)
            }
        default:
            break
        }
    }

    func dismissExternalCapture() {
        isExternalCapturePresented = false
        externalCaptureCompletedText = nil
    }

    private func startLevelMeter() {
        levelMeterTask?.cancel()
        liveAudioLevel = 0
        levelMeterTask = Task { @MainActor [weak self] in
            var lastHeartbeatAt = CFAbsoluteTimeGetCurrent()
            while !Task.isCancelled {
                guard let self else { return }
                let level = self.recorder.currentLevel()
                self.liveAudioLevel = level
                // Nível RMS já é publicado pelo SampleAccumulator no canal binário compartilhado
                // (zero escrita repetida em UserDefaults/cfprefsd a cada 55 ms).
                let now = CFAbsoluteTimeGetCurrent()
                if (now - lastHeartbeatAt) >= 1.0 {
                    lastHeartbeatAt = now
                    self.publishHeartbeat(stateOverride: "recording")
                }
                if let activeReq = self.activeRequestID,
                   self.store.localControlRequestID == activeReq,
                   let action = self.store.localControlAction {
                    self.store.clearLocalControl()
                    if action == "stop" {
                        Task {
                            await self.finishAndTranscribe(requestId: activeReq)
                        }
                        return
                    } else if action == "cancel" {
                        self.cancelActiveRecording()
                        return
                    }
                }
                try? await Task.sleep(for: .milliseconds(55))
            }
        }
    }

    private func stopLevelMeter() {
        levelMeterTask?.cancel()
        levelMeterTask = nil
        liveAudioLevel = 0
        store.publishAudioLevel(0)
    }

    private func refreshPendingRetryState() {
        hasPendingRetryAudio = retryStore.hasPendingAudio
        if let meta = retryStore.metadata {
            pendingRetryDurationSeconds = meta.durationSeconds
            pendingRetryError = meta.errorMessage
        } else {
            pendingRetryDurationSeconds = 0
            pendingRetryError = nil
        }
    }

    func refreshConnection() async {
        guard let config = pairingConfig else {
            isMacReachable = false
            return
        }
        do {
            let ping = try await client.ping(config: config)
            isMacReachable = ping.ok
            macModelName = ping.modelName
            isMacModelReady = ping.modelReady
            if ping.ok {
                store.markMacReachable()
            }
            if engineMode == .remote, case .error = phase {
                phase = isBackgroundSessionActive ? .standby : .idle
            }
            if isBackgroundSessionActive {
                publishHeartbeat()
                SharedDarwinBridge.post(.companionStateChanged)
            }
            if ping.ok {
                if engineMode == .remote {
                    triggerAutoRetryIfNeeded()
                }
                await checkForUpdates(force: false)
            }
        } catch {
            isMacReachable = false
            if isBackgroundSessionActive {
                publishHeartbeat()
            }
            if engineMode == .remote, case .idle = phase {
                statusMessage = error.localizedDescription
            }
        }
    }

    func checkForUpdates(force: Bool = false) async {
        guard !isCheckingUpdate else { return }
        if !force, let lastUpdateCheckAt, Date().timeIntervalSince(lastUpdateCheckAt) < 60 {
            return
        }

        let currentVersion = currentAppVersion
        let currentBuild = currentAppBuild

        isCheckingUpdate = true
        defer { isCheckingUpdate = false }
        lastUpdateCheckAt = Date()

        do {
            let release: RemoteOTAReleaseInfo?
            if let config = pairingConfig {
                release = try await client.fetchLatestOTA(config: config)
            } else if let token = cloudAccountStore.token, !token.isEmpty {
                release = try await cloudSyncClient.fetchLatestOTA(
                    baseURL: cloudAccountStore.baseURL,
                    token: token
                )
            } else {
                return
            }

            if let release,
               let ios = release.ios,
               AppVersionComparator.isNewer(
                   remoteVersion: ios.version,
                   remoteBuild: ios.build,
                   thanVersion: currentVersion,
                   currentBuild: currentBuild
               ) {
                availableUpdate = release
            } else {
                availableUpdate = nil
                isInstallingUpdate = false
                updateStatusMessage = nil
            }
        } catch {
            // Falha na checagem OTA nunca interrompe o uso normal do teclado nem do ditado.
        }
    }

    func installAvailableUpdate() {
        guard let ios = availableUpdate?.ios else { return }
        guard ios.installUrl.hasPrefix("itms-services://?action=download-manifest&url=https"),
              let url = URL(string: ios.installUrl) else {
            openAvailableUpdatePage()
            return
        }

        otaProgressTask?.cancel()
        otaProgressTask = nil
        pendingInstallTarget = (ios.version, ios.build)
        sawSystemInstallPrompt = false
        isInstallingUpdate = true
        otaInstallStage = .requestingPrompt(version: ios.version)
        updateStatusMessage = "Confirme em Instalar no alerta do iOS."

        UIApplication.shared.open(url, options: [:]) { [weak self] success in
            Task { @MainActor in
                guard let self else { return }
                if !success {
                    self.pendingInstallTarget = nil
                    self.sawSystemInstallPrompt = false
                    self.otaInstallStage = .idle
                    self.isInstallingUpdate = false
                    self.openAvailableUpdatePage()
                }
            }
        }
    }

    func cancelPendingOTAInstall() {
        otaProgressTask?.cancel()
        otaProgressTask = nil
        pendingInstallTarget = nil
        sawSystemInstallPrompt = false
        store.clearPendingOTAInstall()
        if shouldScheduleOTANotification {
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["zspeak.ota.installed"])
        }
        otaInstallStage = .idle
        isInstallingUpdate = false
        updateStatusMessage = nil
        Task {
            await ensureBackgroundSessionIfAuthorized()
        }
    }

    func dismissRecentlyInstalledBanner() {
        recentlyInstalledVersion = nil
    }

    func openAvailableUpdatePage() {
        guard let ios = availableUpdate?.ios,
              ios.pageUrl.lowercased().hasPrefix("https://"),
              let url = URL(string: ios.pageUrl) else {
            return
        }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }

    private func registerLifecycleObservers() {
        let center = NotificationCenter.default
        let resignObs = center.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if case .requestingPrompt = self.otaInstallStage {
                    self.sawSystemInstallPrompt = true
                }
            }
        }
        let activeObs = center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.sawSystemInstallPrompt,
                      case .requestingPrompt = self.otaInstallStage,
                      let target = self.pendingInstallTarget else {
                    return
                }
                self.beginMonitoringSystemOTAInstall(version: target.version, build: target.build)
            }
        }
        let protectedUnavailableObs = center.addObserver(
            forName: UIApplication.protectedDataWillBecomeUnavailableNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isBackgroundSessionActive, self.sleepOnScreenLock else { return }
                if self.screenLockedAt == nil {
                    self.screenLockedAt = Date()
                }
                self.scheduleAutoSleepTimer()
            }
        }
        let protectedAvailableObs = center.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.screenLockedAt = nil
                if self.isBackgroundSessionActive {
                    self.scheduleAutoSleepTimer()
                }
            }
        }
        let lowPowerObs = center.addObserver(
            forName: Notification.Name.NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isLowPowerModeEnabled = ProcessInfo.processInfo.isLowPowerModeEnabled
                guard self.isBackgroundSessionActive else { return }
                self.scheduleAutoSleepTimer()
            }
        }
        let memoryWarningObs = center.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch self.phase {
                case .recording, .transcribing:
                    return
                default:
                    await self.unloadLocalModelIfLoaded()
                }
            }
        }
        appLifecycleObservers = [
            resignObs,
            activeObs,
            protectedUnavailableObs,
            protectedAvailableObs,
            lowPowerObs,
            memoryWarningObs,
        ]
    }

    private func releaseSessionForOTAInstall() {
        previewTask?.cancel()
        previewTask = nil
        watchdogTask?.cancel()
        watchdogTask = nil
        autoSleepTask?.cancel()
        autoSleepTask = nil
        modelIdleUnloadTask?.cancel()
        modelIdleUnloadTask = nil
        pollTask?.cancel()
        pollTask = nil
        stopLevelMeter()
        recorder.onCapturedSamples = nil
        isBackgroundSessionActive = false
        activeRequestID = nil
        recordingStartedAt = nil
        warmSessionExpiresAt = nil
        screenLockedAt = nil
        store.companionStartingRequestID = nil
        store.companionAckRequestID = nil
        store.clearActiveRecording()
        store.publishAudioLevel(0)
        recorder.stopEngine()
        store.companionSleepReason = nil
        store.updateCompanionHeartbeat(
            state: "offline",
            macReachable: engineMode == .local ? true : isMacReachable,
            modelName: activeModelDisplayName
        )
        SharedDarwinBridge.post(.companionStateChanged)
        if phase != .idle {
            phase = .idle
        }
        Task {
            await cancelLocalLivePreview()
            await unloadLocalModelIfLoaded()
        }
    }

    func beginMonitoringSystemOTAInstall(version: String, build: Int) {
        sawSystemInstallPrompt = false
        releaseSessionForOTAInstall()
        store.markPendingOTAInstall(version: version, build: build)
        otaInstallStage = .installing(
            version: version,
            progress: 0.45,
            elapsedSeconds: 0,
            statusText: "Preparando instalação da v\(version)..."
        )

        otaProgressTask?.cancel()
        otaProgressTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.scheduleOTACompletionNotification(version: version)
            guard !Task.isCancelled else { return }

            self.otaInstallStage = .installing(
                version: version,
                progress: 0.85,
                elapsedSeconds: 1,
                statusText: "Fechando o app para o iOS concluir a v\(version)..."
            )
            try? await Task.sleep(for: .milliseconds(self.otaHandoffDelayMs))
            guard !Task.isCancelled else { return }

            self.otaInstallStage = .installing(
                version: version,
                progress: 0.96,
                elapsedSeconds: 1,
                statusText: "Concluindo instalação da v\(version)..."
            )
            self.onTerminateForOTAInstall()
        }
    }

    private func scheduleOTACompletionNotification(version: String) async {
        guard shouldScheduleOTANotification else { return }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()

        let allowed: Bool
        switch settings.authorizationStatus {
        case .notDetermined:
            allowed = (try? await center.requestAuthorization(options: [.alert, .sound, .provisional])) ?? false
        case .authorized, .provisional:
            allowed = true
        default:
            allowed = false
        }
        guard allowed else { return }

        let content = UNMutableNotificationContent()
        content.title = "zspeak v\(version) instalado"
        content.body = "Toque para abrir a nova versão e continuar usando o teclado."
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 7, repeats: false)
        let request = UNNotificationRequest(
            identifier: "zspeak.ota.installed",
            content: content,
            trigger: trigger
        )
        center.removePendingNotificationRequests(withIdentifiers: ["zspeak.ota.installed"])
        try? await center.add(request)
    }

    // MARK: - Loop de Long-Poll Remoto

    private func startPollLoop(config: PairingConfig) {
        pollTask?.cancel()
        guard engineMode == .remote else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                guard self.engineMode == .remote else { return }

                do {
                    let event = try await self.client.pollCompanion(
                        config: config,
                        sessionID: self.sessionID,
                        waitSeconds: 25
                    )
                    self.isMacReachable = true
                    self.store.markMacReachable()
                    self.triggerAutoRetryIfNeeded()
                    await self.handleCompanionEvent(event)
                } catch is CancellationError {
                    return
                } catch {
                    self.isMacReachable = false
                    try? await Task.sleep(for: .seconds(1.5))
                }
            }
        }
    }

    private func handleCompanionEvent(_ event: RemoteCompanionEvent) async {
        switch event.type {
        case "start":
            let reqID = event.requestId ?? UUID().uuidString
            await beginRecording(requestId: reqID)
        case "stop":
            let reqID = event.requestId ?? activeRequestID ?? ""
            guard !reqID.isEmpty, activeRequestID == reqID else { return }
            await finishAndTranscribe(requestId: reqID)
        case "cancel":
            if let reqID = event.requestId, let current = activeRequestID, reqID != current {
                return
            }
            previewTask?.cancel()
            previewTask = nil
            stopLevelMeter()
            recorder.onCapturedSamples = nil
            livePreviewText = ""
            store.clearLivePreview()
            store.clearLocalControl()
            recorder.cancelCapture()
            if micActivationMode == .onClick && !isBackgroundSessionActive {
                recorder.stopEngine()
            }
            activeRequestID = nil
            recordingStartedAt = nil
            store.clearActiveRecording()
            phase = isBackgroundSessionActive ? .standby : .idle
            if isBackgroundSessionActive {
                touchActivity()
            }
            statusMessage = "Gravação cancelada."
            isExternalCapturePresented = false
            await cancelLocalLivePreview()
        default:
            break
        }
    }

    private func ensureLocalModelInstalledOrReportError() async -> Bool {
        guard let localEngine else {
            let msg = "Motor local indisponível neste build."
            phase = .error(msg)
            statusMessage = msg
            return false
        }
        let installed = await localEngine.isModelInstalled()
        store.localModelInstalled = installed
        guard installed else {
            localModelStatus = .notDownloaded
            store.localModelLoaded = false
            let msg = "Baixe o modelo Parakeet Ultra no app zspeak."
            phase = .error(msg)
            statusMessage = msg
            publishHeartbeat(stateOverride: "error", error: msg)
            SharedDarwinBridge.post(.companionStateChanged)
            return false
        }
        return true
    }

    private func beginRecording(requestId: String) async {
        startingRequestID = requestId
        defer {
            if startingRequestID == requestId {
                startingRequestID = nil
            }
            if store.companionStartingRequestID == requestId {
                store.companionStartingRequestID = nil
            }
        }
        guard !Task.isCancelled, !cancelledRequestIDs.contains(requestId) else { return }
        if engineMode == .local {
            guard await ensureLocalModelInstalledOrReportError() else { return }
        } else if pairingConfig == nil {
            let msg = "Pareie com o Mac antes de gravar no modo remoto."
            phase = .error(msg)
            statusMessage = msg
            publishHeartbeat(stateOverride: "error", error: msg)
            SharedDarwinBridge.post(.companionStateChanged)
            return
        }
        guard !Task.isCancelled, startingRequestID == requestId, !cancelledRequestIDs.contains(requestId) else {
            return
        }

        previewTask?.cancel()
        previewTask = nil
        watchdogTask?.cancel()
        watchdogTask = nil
        await cancelLocalLivePreview()

        guard !Task.isCancelled, startingRequestID == requestId else { return }
        if pendingCancelRequestID == requestId || cancelledRequestIDs.contains(requestId) {
            pendingCancelRequestID = nil
            pendingStopRequestID = nil
            cancelActiveRecording(requestId: requestId)
            return
        }

        touchActivity()
        screenLockedAt = nil
        modelIdleUnloadTask?.cancel()
        modelIdleUnloadTask = nil
        activeRequestID = requestId
        livePreviewText = ""
        store.clearLivePreview()
        store.clearCompletedResult()
        if store.localControlRequestID == requestId && store.localControlAction == "start" {
            store.clearLocalControl()
        }
        store.companionAckRequestID = nil
        store.publishAudioLevel(0)
        externalCaptureCompletedText = nil

        if engineMode == .local {
            if localLivePreviewEnabled && store.localModelLoaded {
                prepareLocalLivePreview(requestId: requestId)
            } else {
                // Sobrepõe o carregamento Core ML ao tempo em que o usuário está falando (sem competir com prévia),
                // eliminando a espera longa na primeira transcrição mesmo em segundo plano.
                recorder.onCapturedSamples = nil
                if !store.localModelLoaded {
                    warmLoadLocalModelInBackground(includeWarmup: false)
                }
            }
        } else {
            recorder.onCapturedSamples = nil
        }

        // Aplica teto de captura tanto no modo remoto quanto no local para evitar crescimento ilimitado de RAM.
        recorder.onRemoteLimitReached = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.activeRequestID == requestId else { return }
                await self.finishAndTranscribe(requestId: requestId)
            }
        }
        do {
            try await recorder.startCapture()
            if Task.isCancelled || startingRequestID != requestId || pendingCancelRequestID == requestId || cancelledRequestIDs.contains(requestId) {
                recorder.cancelCapture()
                if startingRequestID == requestId {
                    pendingCancelRequestID = nil
                    pendingStopRequestID = nil
                    cancelActiveRecording(requestId: requestId)
                }
                return
            }
            guard recorder.isLiveAudioRunning else {
                throw BackgroundAudioRecorderError.invalidInputFormat
            }
            let started = Date()
            recordingStartedAt = started
            store.markActiveRecording(requestId: requestId, startedAt: started.timeIntervalSince1970)
            phase = .recording(requestId: requestId)
            statusMessage = "Ouvindo você pelo iPhone..."
            store.companionStartingRequestID = nil
            store.companionAckRequestID = requestId
            publishHeartbeat(stateOverride: "recording")
            SharedDarwinBridge.post(.companionStateChanged)
            startLevelMeter()
            startAudioSignalWatchdog(config: pairingConfig, requestId: requestId)

            if engineMode == .remote, let config = pairingConfig {
                if enableRemotePollFallback && isBackgroundSessionActive {
                    Task { [weak self] in
                        try? await self?.client.sendStatus(config: config, requestId: requestId, state: "recording")
                    }
                }
                startPreviewLoop(config: config, requestId: requestId)
            }

            if pendingStopRequestID == requestId {
                pendingStopRequestID = nil
                transcriptionTask?.cancel()
                transcriptionTask = Task {
                    await self.finishAndTranscribe(requestId: requestId)
                }
                return
            }
        } catch {
            stopLevelMeter()
            recorder.onCapturedSamples = nil
            await cancelLocalLivePreview()
            activeRequestID = nil
            recordingStartedAt = nil
            store.clearActiveRecording()
            store.companionStartingRequestID = nil
            store.companionAckRequestID = nil
            let isPermissionError: Bool
            if case BackgroundAudioRecorderError.microphonePermissionDenied = error {
                isPermissionError = true
            } else {
                isPermissionError = false
            }
            if !isPermissionError && UIApplication.shared.applicationState == .background {
                // Em background, se o iOS recusar a captura após interrupção externa, publica "offline"
                // para o teclado abrir zspeak://record automaticamente no mesmo 1º toque.
                isBackgroundSessionActive = false
                warmSessionExpiresAt = nil
                phase = .idle
                statusMessage = "Sessão de áudio encerrada pelo iOS. Reativando pelo app..."
                publishHeartbeat(stateOverride: "offline")
                SharedDarwinBridge.post(.companionStateChanged)
                return
            }
            let msg = error.localizedDescription
            phase = .error(msg)
            statusMessage = msg
            publishHeartbeat(stateOverride: "error", error: msg)
            SharedDarwinBridge.post(.companionStateChanged)
            if engineMode == .remote, enableRemotePollFallback, isBackgroundSessionActive, let config = pairingConfig {
                try? await client.sendStatus(config: config, requestId: requestId, state: "error", detail: msg)
            }
        }
    }

    private func startAudioSignalWatchdog(config: PairingConfig?, requestId: String) {
        watchdogTask?.cancel()
        watchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard let self, !Task.isCancelled, self.activeRequestID == requestId else { return }
            if self.recorder.hasReceivedAudioBuffers { return }

            try? await self.recorder.warmUp(keepSessionActive: true)
            try? await self.recorder.startCapture()

            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, self.activeRequestID == requestId else { return }
            guard !self.recorder.hasReceivedAudioBuffers else { return }

            self.previewTask?.cancel()
            self.previewTask = nil
            self.stopLevelMeter()
            self.recorder.onCapturedSamples = nil
            self.recorder.cancelCapture()
            await self.cancelLocalLivePreview()
            self.activeRequestID = nil
            self.recordingStartedAt = nil
            self.store.clearActiveRecording()
            self.store.companionAckRequestID = nil
            let err = "Microfone sem sinal do iOS. Reative no app zspeak."
            self.phase = .error(err)
            self.statusMessage = err
            self.publishHeartbeat(stateOverride: "error", error: err)
            SharedDarwinBridge.post(.companionStateChanged)
            if self.engineMode == .remote, self.enableRemotePollFallback, let config {
                try? await self.client.sendStatus(config: config, requestId: requestId, state: "error", detail: err)
            }
        }
    }

    // MARK: - Prévia ao Vivo Local (mesma janela incremental do MacBook)

    private func prepareLocalLivePreview(requestId: String) {
        guard let localEngine else { return }
        let pipe = LocalLiveAudioChunkPipe()
        let replacements = vocabularyStore.currentReplacementsSnapshot()
        let protectedLowercase = vocabularyStore.protectedLowercaseTerms()
        localLiveSessionID = requestId
        localLiveAudioPipe = pipe
        recorder.onCapturedSamples = { [pipe] samples in
            pipe.yield(samples)
        }

        localLiveStartTask = Task { @MainActor [weak self, pipe, localEngine] in
            do {
                guard let self else { return }
                let loaded = try await self.ensureLocalModelLoaded()
                guard loaded else { return }
                let rawPreviewTranscriber = try await localEngine.makeLivePreviewTranscriber()
                let previewTranscriber: LocalLiveTranscriptionSession.PreviewTranscriber = { samples in
                    let sanitized = LocalAudioSampleSanitizer.sanitize(samples)
                    let filtered = LocalSpeechSignalConditioner.highPassFiltered(sanitized)
                    return try await rawPreviewTranscriber(filtered)
                }

                let liveSession = LocalLiveTranscriptionSession(
                    transcribePreview: previewTranscriber,
                    onUpdate: { [weak self] update in
                        let replaced = replacements.apply(to: update.text)
                        let normalized = IOSPTBRTextNormalizer.normalize(
                            replaced,
                            options: .init(
                                convertNumbers: true,
                                capitalizeSentences: true,
                                protectedLowercaseTerms: protectedLowercase
                            )
                        ).trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !normalized.isEmpty else { return }

                        Task { @MainActor [weak self] in
                            guard let self,
                                  self.localLiveSessionID == requestId,
                                  case .recording(let activeReq) = self.phase,
                                  activeReq == requestId else {
                                return
                            }
                            self.livePreviewText = normalized
                            self.store.livePreviewRequestID = requestId
                            self.store.livePreviewText = normalized
                            SharedDarwinBridge.post(.previewUpdated)
                        }
                    }
                )

                // Prioridade `.userInitiated` evita throttling severo do iOS em background durante o dreno da prévia.
                let pumpTask = Task(priority: .userInitiated) { [pipe, liveSession] in
                    for await chunk in pipe.stream {
                        await liveSession.append(chunk)
                    }
                }

                guard self.localLiveSessionID == requestId,
                      case .recording(let activeReq) = self.phase,
                      activeReq == requestId else {
                    pipe.finish()
                    pumpTask.cancel()
                    await liveSession.cancel()
                    return
                }
                self.localLiveSession = liveSession
                self.localLivePumpTask = pumpTask
            } catch {
                // Prévia é best-effort; gravação e transcrição final seguem intactas.
            }
        }
    }

    private func finishLocalLivePreview() async {
        recorder.onCapturedSamples = nil
        localLiveAudioPipe?.finish()

        guard localLiveSession != nil || localLivePumpTask != nil || localLiveStartTask != nil else {
            localLiveSessionID = nil
            localLiveAudioPipe = nil
            return
        }

        // Cancela inicialização pendente da prévia para não atrasar a transcrição final criando sessão descartável.
        localLiveStartTask?.cancel()
        await localLiveStartTask?.value
        localLiveStartTask = nil

        if let session = localLiveSession {
            _ = await session.finish()
        }
        localLivePumpTask?.cancel()
        await localLivePumpTask?.value
        localLiveSession = nil
        localLivePumpTask = nil
        localLiveAudioPipe = nil
        localLiveSessionID = nil
    }

    private func cancelLocalLivePreview() async {
        recorder.onCapturedSamples = nil
        localLiveAudioPipe?.finish()

        guard localLiveSession != nil || localLivePumpTask != nil || localLiveStartTask != nil else {
            localLiveSessionID = nil
            localLiveAudioPipe = nil
            return
        }

        localLiveStartTask?.cancel()
        await localLiveStartTask?.value
        localLiveStartTask = nil

        if let session = localLiveSession {
            await session.cancel()
        }
        localLivePumpTask?.cancel()
        await localLivePumpTask?.value
        localLiveSession = nil
        localLivePumpTask = nil
        localLiveAudioPipe = nil
        localLiveSessionID = nil
    }

    // MARK: - Prévia Remota

    private func startPreviewLoop(config: PairingConfig, requestId: String) {
        previewTask?.cancel()
        previewTask = Task { [weak self] in
            var lastSampleCount = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1_200))
                guard let self, !Task.isCancelled else { return }
                guard case .recording(let activeReq) = self.phase, activeReq == requestId else {
                    return
                }
                let snap = self.recorder.snapshotPCM16ForPreview(maxDurationSeconds: 5)
                guard snap.totalSamples >= 8_000,
                      snap.totalSamples - lastSampleCount >= 16_000,
                      !snap.data.isEmpty
                else {
                    continue
                }
                lastSampleCount = snap.totalSamples
                do {
                    let result = try await self.client.transcribePCM16(
                        config: config,
                        pcmData: snap.data,
                        requestId: requestId,
                        sourceApp: "iPhone",
                        mode: "preview"
                    )
                    guard !Task.isCancelled,
                          case .recording(let currentReq) = self.phase,
                          currentReq == requestId
                    else {
                        return
                    }
                    let trimmed = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        let formattedPreview = snap.truncated ? "… \(trimmed)" : trimmed
                        self.livePreviewText = formattedPreview
                        self.store.livePreviewRequestID = requestId
                        self.store.livePreviewText = formattedPreview
                        SharedDarwinBridge.post(.previewUpdated)
                    }
                } catch {
                    // Prévia é melhor-esforço; não interrompe gravação em andamento.
                }
            }
        }
    }

    // MARK: - Finalização e Transcrição

    private func finishAndTranscribe(requestId: String) async {
        guard activeRequestID == requestId || activeRequestID == nil else { return }
        guard recorder.isCapturing || activeRequestID == requestId else { return }
        activeRequestID = nil
        recordingStartedAt = nil
        store.activeRecordingRequestID = requestId
        previewTask?.cancel()
        previewTask = nil
        watchdogTask?.cancel()
        watchdogTask = nil
        stopLevelMeter()
        livePreviewText = ""
        store.clearLivePreview()
        store.clearLocalControl()
        store.companionStartingRequestID = nil
        store.companionAckRequestID = nil
        lastActivityAt = Date()
        warmSessionExpiresAt = nil

        if engineMode == .local {
            let rawSamples = recorder.stopCaptureSamples()
            let hadBackgroundSession = isBackgroundSessionActive
            if micActivationMode == .onClick && !hadBackgroundSession {
                recorder.stopEngine()
            }
            touchActivity()
            // Publica "transcribing" imediatamente antes de drenar a prévia ao vivo para o teclado não dar timeout.
            phase = .transcribing(requestId: requestId)
            statusMessage = "Transcrevendo localmente no iPhone..."
            publishHeartbeat(stateOverride: "transcribing")
            SharedDarwinBridge.post(.companionStateChanged)

            // Drena qualquer inferência de prévia em andamento antes de usar o ANE para a transcrição final.
            await finishLocalLivePreview()
            guard !Task.isCancelled, !cancelledRequestIDs.contains(requestId) else {
                return
            }

            guard !rawSamples.isEmpty else {
                store.clearActiveRecording()
                store.completeWithoutSpeech(requestId: requestId)
                phase = hadBackgroundSession ? .standby : .idle
                statusMessage = "Nenhuma fala detectada."
                publishHeartbeat(stateOverride: hadBackgroundSession ? "ready" : "offline")
                SharedDarwinBridge.post(.resultReady)
                return
            }

            let guardDecision = AccidentalCaptureGuard.evaluate(samples: rawSamples)
            guard guardDecision.isValid else {
                store.clearActiveRecording()
                store.completeWithoutSpeech(requestId: requestId)
                externalCaptureCompletedText = nil
                phase = hadBackgroundSession ? .standby : .idle
                statusMessage = "Captura muito curta ou sem fala detectada."
                publishHeartbeat(stateOverride: hadBackgroundSession ? "ready" : "offline")
                SharedDarwinBridge.post(.resultReady)
                return
            }

            let duration = Double(rawSamples.count) / Double(LocalASRAudioPreparer.sampleRate)
            // Libera buffers temporários de normalização/codificação antes da inferência Core ML.
            let savedBackup: Bool = autoreleasepool {
                let normalizedForBackup = PCM16AudioEncoder.normalizeForSpeech(rawSamples)
                let pcmBackup = PCM16AudioEncoder.encodePCM16LE(normalizedForBackup)
                guard !pcmBackup.isEmpty else { return false }
                retryStore.save(pcmData: pcmBackup, requestId: requestId, durationSeconds: duration)
                return true
            }
            if savedBackup {
                refreshPendingRetryState()
            }

            await processLocalTranscription(samples: rawSamples, requestId: requestId)
            return
        }

        guard let config = pairingConfig else { return }
        let rawSamples = recorder.stopCaptureSamples()
        let hadBackgroundSession = isBackgroundSessionActive
        if micActivationMode == .onClick && !hadBackgroundSession {
            recorder.stopEngine()
        }
        touchActivity()

        guard !rawSamples.isEmpty else {
            store.clearActiveRecording()
            store.completeWithoutSpeech(requestId: requestId)
            phase = hadBackgroundSession ? .standby : .idle
            statusMessage = "Nenhuma fala detectada."
            publishHeartbeat(stateOverride: hadBackgroundSession ? "ready" : "offline")
            SharedDarwinBridge.post(.resultReady)
            if enableRemotePollFallback {
                try? await client.sendStatus(
                    config: config,
                    requestId: hadBackgroundSession ? requestId : nil,
                    state: hadBackgroundSession ? "error" : "offline",
                    detail: hadBackgroundSession ? "Nenhum áudio capturado." : nil
                )
            }
            return
        }

        let remoteGuard = AccidentalCaptureGuard.evaluate(samples: rawSamples)
        guard remoteGuard.isValid else {
            store.clearActiveRecording()
            store.completeWithoutSpeech(requestId: requestId)
            externalCaptureCompletedText = nil
            phase = hadBackgroundSession ? .standby : .idle
            statusMessage = "Captura muito curta ou sem fala detectada."
            publishHeartbeat(stateOverride: hadBackgroundSession ? "ready" : "offline")
            SharedDarwinBridge.post(.resultReady)
            return
        }

        let trimmedRemote = LocalSpeechSampleTrimmer.trimForASR(rawSamples)
        let samplesForUpload = trimmedRemote.samples.count >= LocalASRAudioPreparer.minimumFinalSpeechSamples
            ? trimmedRemote.samples
            : rawSamples
        let normalizedRemote = PCM16AudioEncoder.normalizeForSpeech(samplesForUpload)
        let pcmData = PCM16AudioEncoder.encodePCM16LE(normalizedRemote)
        guard !pcmData.isEmpty else {
            store.clearActiveRecording()
            store.completeWithoutSpeech(requestId: requestId)
            phase = hadBackgroundSession ? .standby : .idle
            statusMessage = "Nenhuma fala detectada."
            publishHeartbeat(stateOverride: hadBackgroundSession ? "ready" : "offline")
            SharedDarwinBridge.post(.resultReady)
            return
        }

        let duration = Double(pcmData.count) / 2.0 / PCM16AudioEncoder.targetSampleRate
        retryStore.save(pcmData: pcmData, requestId: requestId, durationSeconds: duration)
        refreshPendingRetryState()

        await sendFinalTranscription(config: config, pcmData: pcmData, requestId: requestId)
    }

    private func processLocalTranscription(samples: [Float], requestId: String) async {
        phase = .transcribing(requestId: requestId)
        statusMessage = "Transcrevendo localmente no iPhone..."
        publishHeartbeat(stateOverride: "transcribing")
        SharedDarwinBridge.post(.companionStateChanged)

        let transcribingHeartbeat = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1200))
                guard let self, !Task.isCancelled else { return }
                self.publishHeartbeat(stateOverride: "transcribing")
            }
        }
        defer {
            transcribingHeartbeat.cancel()
        }

        final class BackgroundTaskBox: @unchecked Sendable {
            var id: UIBackgroundTaskIdentifier = .invalid
        }
        let bgBox = BackgroundTaskBox()
        bgBox.id = UIApplication.shared.beginBackgroundTask(withName: "zspeak.transcribe") {
            Task { @MainActor in
                if bgBox.id != .invalid {
                    UIApplication.shared.endBackgroundTask(bgBox.id)
                    bgBox.id = .invalid
                }
            }
        }
        defer {
            if bgBox.id != .invalid {
                UIApplication.shared.endBackgroundTask(bgBox.id)
                bgBox.id = .invalid
            }
        }

        do {
            guard let localEngine else {
                throw NSError(
                    domain: "com.michelzandonai.zspeak",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Motor local indisponível neste build."]
                )
            }
            let started = ContinuousClock.now
            let loaded = try await ensureLocalModelLoaded()
            guard loaded else {
                throw NSError(
                    domain: "com.michelzandonai.zspeak",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Baixe o modelo Parakeet Ultra no app zspeak."]
                )
            }

            let durationSeconds = Double(samples.count) / Double(LocalASRAudioPreparer.sampleRate)
            let finalText: String
            if AccidentalCaptureGuard.evaluate(samples: samples).isValid,
               let prepared = LocalASRAudioPreparer.prepareFinal(samples) {
                let rawText = try await localEngine.transcribeFinal(prepared)
                let replaced = vocabularyStore.applyReplacements(to: rawText)
                finalText = IOSPTBRTextNormalizer.normalize(
                    replaced,
                    options: .init(
                        convertNumbers: true,
                        capitalizeSentences: true,
                        protectedLowercaseTerms: vocabularyStore.protectedLowercaseTerms()
                    )
                ).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                finalText = ""
            }

            let elapsed = ContinuousClock.now - started
            let processingMs = max(
                1,
                Int(elapsed.components.seconds) * 1000
                    + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
            )

            // Se o usuário cancelou ou iniciou outro ditado durante a transcrição, descarta sem gravar nem colar.
            guard !Task.isCancelled,
                  !cancelledRequestIDs.contains(requestId),
                  case .transcribing(let currentReq) = phase,
                  currentReq == requestId else {
                retryStore.clear(ifMatching: requestId)
                refreshPendingRetryState()
                return
            }

            let nextSeq = store.lastSequence + 1

            if !finalText.isEmpty {
                lastTranscriptionText = finalText
                lastProcessingMs = processingMs
                store.lastText = finalText
                store.lastLatencyMs = processingMs
                store.lastSequence = nextSeq
                // Grava o histórico antes de sinalizar o resultado pronto (em O(N) sem regex), evitando
                // corrida no arquivo compartilhado e dispensando I/O pesado na extensão de teclado.
                historyStore.append(
                    id: requestId,
                    text: finalText,
                    durationSeconds: durationSeconds,
                    processingMs: processingMs,
                    sourceApp: "iPhone",
                    modelName: activeModelDisplayName,
                    origin: "mobile",
                    deviceName: UIDevice.current.name,
                    devicePlatform: "ios",
                    preservingIDs: cloudAccountStore.dirtyHistoryIDs
                )
                cloudAccountStore.markHistoryDirty(requestId)
                store.publishCompletedResult(
                    requestId: requestId,
                    text: finalText,
                    latencyMs: processingMs
                )
                scheduleCloudSync()
                UIPasteboard.general.string = finalText
                if isExternalCapturePresented {
                    externalCaptureCompletedText = finalText
                }
            } else {
                store.completeWithoutSpeech(requestId: requestId)
                externalCaptureCompletedText = nil
            }

            retryStore.clear(ifMatching: requestId)
            refreshPendingRetryState()
            store.clearActiveRecording()
            let hadBackgroundSession = isBackgroundSessionActive
            phase = hadBackgroundSession ? .standby : .idle
            if hadBackgroundSession {
                touchActivity()
                scheduleModelIdleUnload()
            } else {
                Task {
                    await self.unloadLocalModelIfLoaded()
                }
            }
            publishHeartbeat(stateOverride: hadBackgroundSession ? "ready" : "offline")
            SharedDarwinBridge.post(.resultReady)

            if finalText.isEmpty {
                statusMessage = "Nenhuma fala detectada."
            } else {
                statusMessage = "Transcrito localmente em \(processingMs) ms."
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, !cancelledRequestIDs.contains(requestId) else {
                retryStore.clear(ifMatching: requestId)
                refreshPendingRetryState()
                return
            }
            let msg = error.localizedDescription
            retryStore.updateError(msg, ifMatching: requestId)
            refreshPendingRetryState()
            store.clearActiveRecording()
            phase = .error(msg)
            statusMessage = msg
            let hadBackgroundSession = isBackgroundSessionActive
            if hadBackgroundSession {
                touchActivity()
            }
            publishHeartbeat(stateOverride: hadBackgroundSession ? "ready" : "offline", error: msg)
            SharedDarwinBridge.post(.resultReady)
        }
    }

    private func triggerAutoRetryIfNeeded() {
        guard retryStore.hasPendingAudio, !recorder.isCapturing else { return }
        switch phase {
        case .recording, .transcribing:
            return
        default:
            retryPendingTranscription()
        }
    }

    private func sendFinalTranscription(config: PairingConfig, pcmData: Data, requestId: String) async {
        phase = .transcribing(requestId: requestId)
        statusMessage = "Transcrevendo no Mac (\(macModelName))..."
        publishHeartbeat(stateOverride: "transcribing")
        SharedDarwinBridge.post(.companionStateChanged)

        let transcribingHeartbeat = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1200))
                guard let self, !Task.isCancelled else { return }
                self.publishHeartbeat(stateOverride: "transcribing")
            }
        }
        defer {
            transcribingHeartbeat.cancel()
        }

        final class BackgroundTaskBox: @unchecked Sendable {
            var id: UIBackgroundTaskIdentifier = .invalid
        }
        let bgBox = BackgroundTaskBox()
        bgBox.id = UIApplication.shared.beginBackgroundTask(withName: "zspeak.transcribe") {
            Task { @MainActor in
                if bgBox.id != .invalid {
                    UIApplication.shared.endBackgroundTask(bgBox.id)
                    bgBox.id = .invalid
                }
            }
        }
        defer {
            if bgBox.id != .invalid {
                UIApplication.shared.endBackgroundTask(bgBox.id)
                bgBox.id = .invalid
            }
        }

        let retryDelays: [Duration] = [
            .milliseconds(800),
            .milliseconds(1500),
            .milliseconds(2500),
            .milliseconds(4000),
        ]

        let uploadPayload: RemoteAudioUploadPayload = autoreleasepool {
            M4AAudioEncoder.chooseUploadPayload(pcmData: pcmData)
        }

        for attempt in 0...retryDelays.count {
            if Task.isCancelled { return }
            do {
                let result = try await client.transcribeAudio(
                    config: config,
                    audioData: uploadPayload.data,
                    contentType: uploadPayload.contentType,
                    audioFormatHeader: uploadPayload.audioFormatHeader,
                    requestId: requestId,
                    sourceApp: "iPhone",
                    mode: "final"
                )
                guard !Task.isCancelled,
                      !cancelledRequestIDs.contains(requestId),
                      case .transcribing(let currentReq) = phase,
                      currentReq == requestId else {
                    retryStore.clear(ifMatching: requestId)
                    refreshPendingRetryState()
                    return
                }
                isMacReachable = true
                store.markMacReachable()
                if !result.text.isEmpty {
                    lastTranscriptionText = result.text
                    lastProcessingMs = result.processingMs
                    store.lastText = result.text
                    store.lastLatencyMs = result.processingMs
                    store.lastSequence = result.sequence
                    historyStore.append(
                        id: requestId,
                        text: result.text,
                        durationSeconds: result.durationSeconds,
                        processingMs: result.processingMs,
                        sourceApp: "iPhone",
                        modelName: macModelName,
                        origin: "mobile",
                        deviceName: UIDevice.current.name,
                        devicePlatform: "ios",
                        preservingIDs: cloudAccountStore.dirtyHistoryIDs
                    )
                    cloudAccountStore.markHistoryDirty(requestId)
                    store.publishCompletedResult(
                        requestId: requestId,
                        text: result.text,
                        latencyMs: result.processingMs
                    )
                    scheduleCloudSync()
                    UIPasteboard.general.string = result.text
                    if isExternalCapturePresented {
                        externalCaptureCompletedText = result.text
                    }
                } else {
                    store.completeWithoutSpeech(requestId: requestId)
                    externalCaptureCompletedText = nil
                }
                retryStore.clear(ifMatching: requestId)
                refreshPendingRetryState()
                store.clearActiveRecording()
                let hadBackgroundSession = isBackgroundSessionActive
                phase = hadBackgroundSession ? .standby : .idle
                if hadBackgroundSession {
                    touchActivity()
                }
                publishHeartbeat(stateOverride: hadBackgroundSession ? "ready" : "offline")
                SharedDarwinBridge.post(.resultReady)
                if enableRemotePollFallback && !hadBackgroundSession {
                    Task {
                        try? await client.sendStatus(config: config, requestId: nil, state: "offline")
                    }
                }
                if result.text.isEmpty {
                    statusMessage = "Nenhuma fala detectada."
                } else if micActivationMode == .onClick && !hadBackgroundSession {
                    statusMessage = "Transcrito em \(result.processingMs) ms. Volte ao app anterior para inserir."
                } else {
                    statusMessage = "Transcrito em \(result.processingMs) ms."
                }
                return
            } catch is CancellationError {
                return
            } catch {
                let shouldRetry: Bool
                if case ZSpeakAPIError.networkError = error {
                    shouldRetry = true
                } else if error is URLError {
                    shouldRetry = true
                } else {
                    shouldRetry = false
                }

                if shouldRetry && attempt < retryDelays.count {
                    isMacReachable = false
                    statusMessage = "Aguardando conexão com o Mac para enviar..."
                    publishHeartbeat(stateOverride: "transcribing")
                    SharedDarwinBridge.post(.companionStateChanged)
                    try? await Task.sleep(for: retryDelays[attempt])
                    continue
                }

                let msg = error.localizedDescription
                guard !Task.isCancelled, !cancelledRequestIDs.contains(requestId) else {
                    retryStore.clear(ifMatching: requestId)
                    refreshPendingRetryState()
                    return
                }
                if shouldRetry {
                    isMacReachable = false
                }
                retryStore.updateError(msg, ifMatching: requestId)
                refreshPendingRetryState()
                store.clearActiveRecording()
                phase = .error(msg)
                statusMessage = msg
                let hadBackgroundSession = isBackgroundSessionActive
                if hadBackgroundSession {
                    touchActivity()
                }
                publishHeartbeat(stateOverride: hadBackgroundSession ? "ready" : "offline", error: msg)
                SharedDarwinBridge.post(.resultReady)
                if enableRemotePollFallback {
                    try? await client.sendStatus(
                        config: config,
                        requestId: hadBackgroundSession ? requestId : nil,
                        state: hadBackgroundSession ? "error" : "offline",
                        detail: hadBackgroundSession ? msg : nil
                    )
                }
                return
            }
        }
    }

    // MARK: - Autenticação & Sincronização Multi-Tenant

    func cloudRegister(name: String, email: String, password: String, inviteCode: String? = nil) async throws {
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.111"
        let res = try await cloudSyncClient.register(
            baseURL: cloudAccountStore.baseURL,
            name: name,
            email: email,
            password: password,
            inviteCode: inviteCode,
            deviceName: UIDevice.current.name,
            appVersion: appVersion
        )
        try applyAuthenticatedSession(token: res.token, user: res.user)
        await syncCloudNow(userInitiated: true)
    }

    func cloudLogin(email: String, password: String) async throws {
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.111"
        let res = try await cloudSyncClient.login(
            baseURL: cloudAccountStore.baseURL,
            email: email,
            password: password,
            deviceName: UIDevice.current.name,
            appVersion: appVersion
        )
        try applyAuthenticatedSession(token: res.token, user: res.user)
        await syncCloudNow(userInitiated: true)
    }

    func cloudLogout() async {
        cloudSyncDebounceTask?.cancel()
        cloudSyncDebounceTask = nil
        pendingCloudResync = false
        do {
            try preservePendingChanges()
        } catch {
            cloudErrorMessage = "Não foi possível guardar as alterações pendentes. Libere espaço e tente sair novamente."
            return
        }
        let token = cloudAccountStore.token
        let baseURL = cloudAccountStore.baseURL
        clearLocalAccountData(reseedDefaults: false)
        if let token {
            try? await cloudSyncClient.logout(baseURL: baseURL, token: token)
        }
    }

    func cloudChangePassword(current: String, new: String, revokeOthers: Bool) async throws {
        guard let token = cloudAccountStore.token, !token.isEmpty else {
            markCloudSessionExpiredWithoutWipe()
            throw CloudAPIError.unauthenticated
        }
        do {
            try await cloudSyncClient.changePassword(
                baseURL: cloudAccountStore.baseURL,
                token: token,
                currentPassword: current,
                newPassword: new,
                revokeOtherSessions: revokeOthers
            )
            await cloudRefreshSessions()
        } catch CloudAPIError.unauthenticated {
            markCloudSessionExpiredWithoutWipe()
            throw CloudAPIError.unauthenticated
        }
    }

    func cloudRefreshSessions() async {
        guard let token = cloudAccountStore.token, !token.isEmpty else {
            cloudSessions = []
            return
        }
        do {
            cloudSessions = try await cloudSyncClient.listSessions(
                baseURL: cloudAccountStore.baseURL,
                token: token
            )
        } catch CloudAPIError.unauthenticated {
            markCloudSessionExpiredWithoutWipe()
        } catch {
            cloudErrorMessage = error.localizedDescription
        }
    }

    func cloudRevokeSession(id: String) async {
        guard let token = cloudAccountStore.token, !token.isEmpty else { return }
        do {
            try await cloudSyncClient.revokeSession(
                baseURL: cloudAccountStore.baseURL,
                token: token,
                sessionId: id
            )
            await cloudRefreshSessions()
        } catch CloudAPIError.unauthenticated {
            markCloudSessionExpiredWithoutWipe()
        } catch {
            cloudErrorMessage = error.localizedDescription
        }
    }

    func scheduleCloudSync() {
        guard isCloudAuthenticated else { return }
        cloudSyncDebounceTask?.cancel()
        cloudSyncDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled else { return }
            await self?.syncCloudNow(userInitiated: false)
        }
    }

    func syncCloudNow(userInitiated: Bool = false) async {
        if isCloudSyncing {
            pendingCloudResync = true
            return
        }
        guard let user = cloudUser,
              let token = cloudAccountStore.token,
              !token.isEmpty,
              !isCloudSessionExpired else {
            return
        }

        isCloudSyncing = true
        if userInitiated {
            cloudErrorMessage = nil
        }
        defer {
            isCloudSyncing = false
            if isCloudAuthenticated && cloudAccountStore.token != token { scheduleCloudSync() }
        }

        repeat {
            pendingCloudResync = false
            let shouldContinue = await runSingleCloudSyncCycle(user: user, token: token, userInitiated: userInitiated)
            if !shouldContinue {
                pendingCloudResync = false
                break
            }
        } while pendingCloudResync && isCloudAuthenticated
    }

    private func runSingleCloudSyncCycle(user: CloudUserProfile, token: String, userInitiated: Bool) async -> Bool {
        do {
            let previousUserId = cloudAccountStore.lastSyncedUserId
            let existingCursor = cloudAccountStore.lastSyncCursor ?? cloudAccountStore.lastSyncAt
            let isInitialPull = previousUserId != user.id || existingCursor == nil
            if let previousUserId, previousUserId != user.id {
                vocabularyStore.resetForAccountSwitch(seedDefaults: false)
                historyStore.clearAll()
                cloudAccountStore.lastSyncAt = nil
                cloudAccountStore.lastSyncCursor = nil
                cloudAccountStore.dirtyVocabularyIDs = []
                cloudAccountStore.dirtyHistoryIDs = []
            }

            // Identifica antes do pull o que foi criado neste aparelho para não devolver o lote baixado.
            let initialVocabIDs = isInitialPull ? Set(vocabularyStore.syncableRecords().map(\.id)) : []
            let initialHistoryIDs = isInitialPull ? Set(historyStore.syncableItems().map(\.id)) : []
            // 1) Pull paginado consumindo `nextCursor` (`server_synced_at`) enquanto `hasMore == true`.
            var currentCursor: String? = isInitialPull ? nil : existingCursor
            var latestServerTime: String?
            var pageCount = 0
            let maxPages = 50

            while pageCount < maxPages {
                let pullRes = try await cloudSyncClient.pullSync(
                    baseURL: cloudAccountStore.baseURL,
                    token: token,
                    since: nil,
                    cursor: currentCursor,
                    limit: 200
                )
                guard cloudUser?.id == user.id, cloudAccountStore.token == token else { return false }
                pageCount += 1
                latestServerTime = pullRes.serverTime

                if !pullRes.vocabulary.isEmpty {
                    vocabularyStore.applyRemoteDelta(
                        pullRes.vocabulary,
                        isInitialAccountPull: isInitialPull && pageCount == 1
                    )
                }
                if !pullRes.transcriptions.isEmpty {
                    historyStore.applyRemoteItems(pullRes.transcriptions, preservingIDs: cloudAccountStore.dirtyHistoryIDs.union(initialHistoryIDs))
                }

                let next = pullRes.nextCursor?.nilIfEmpty
                let advancedCursor = next ?? pullRes.serverTime
                if pullRes.hasMore != true {
                    currentCursor = advancedCursor
                    break
                }
                // Guarda anti-loop infinito caso o servidor repita o mesmo cursor.
                if next == nil || next == currentCursor {
                    currentCursor = advancedCursor
                    break
                }
                currentCursor = next
            }

            let vocabIDs = cloudAccountStore.dirtyVocabularyIDs.union(initialVocabIDs)
            let historyIDs = cloudAccountStore.dirtyHistoryIDs.union(initialHistoryIDs)
            let payload = CloudSyncPushRequest(
                vocabulary: vocabIDs.isEmpty ? [] : vocabularyStore.syncableRecords(ids: vocabIDs),
                transcriptions: historyIDs.isEmpty ? [] : historyStore.syncableItems(ids: historyIDs)
            )
            let batches = try await Task.detached(priority: .utility) { try payload.batches() }.value
            for batch in batches {
                guard cloudUser?.id == user.id, cloudAccountStore.token == token else { return false }
                let pushRes = try await cloudSyncClient.pushSync(
                    baseURL: cloudAccountStore.baseURL,
                    token: token,
                    payload: batch
                )
                guard cloudUser?.id == user.id, cloudAccountStore.token == token else { return false }
                guard pushRes.ok, (pushRes.applied.skippedCrossTenant ?? 0) == 0 else {
                    throw CloudAPIError.serverError("Há alterações que não foram aceitas pela nuvem.")
                }
                // Uma edição feita durante a requisição precisa continuar pendente, mesmo com o mesmo ID.
                let sentTerms = Set(batch.vocabulary.map(\.id))
                let sentTexts = Set(batch.transcriptions.map(\.id))
                let currentTerms = vocabularyStore.syncableRecords(ids: sentTerms)
                let currentTexts = sentTexts.isEmpty ? [] : historyStore.syncableItems(ids: sentTexts)
                let termsByID = Dictionary(currentTerms.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
                let textsByID = Dictionary(currentTexts.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
                cloudAccountStore.clearDirtyVocabularyIDs(batch.vocabulary.filter { termsByID[$0.id] == $0 }.map(\.id))
                cloudAccountStore.clearDirtyHistoryIDs(batch.transcriptions.filter { textsByID[$0.id] == $0 }.map(\.id))
                if let rekeyed = pushRes.rekeyedVocabularyIds, !rekeyed.isEmpty {
                    vocabularyStore.applyRemoteDelta([], rekeyedIds: rekeyed, isInitialAccountPull: false)
                    for (oldID, newID) in rekeyed where cloudAccountStore.dirtyVocabularyIDs.contains(oldID) {
                        cloudAccountStore.markVocabularyDirty(newID)
                        cloudAccountStore.clearDirtyVocabularyIDs([oldID])
                    }
                }
                if latestServerTime == nil { latestServerTime = pushRes.serverTime }
            }

            guard cloudUser?.id == user.id, cloudAccountStore.token == token else { return false }
            let archive = pendingChangesURL(userID: user.id)
            if FileManager.default.fileExists(atPath: archive.path) {
                try FileManager.default.removeItem(at: archive)
            }
            // Salva o watermark do pull (`nextCursor` com fallback `serverTime`) para não pular registros concorrentes.
            cloudAccountStore.lastSyncedUserId = user.id
            if let currentCursor, !currentCursor.isEmpty {
                cloudAccountStore.lastSyncCursor = currentCursor
            }
            if let finalSyncTime = latestServerTime {
                cloudAccountStore.lastSyncAt = finalSyncTime
                lastCloudSyncAt = finalSyncTime
            }
            cloudErrorMessage = nil
            return true
        } catch CloudAPIError.unauthenticated {
            guard cloudUser?.id == user.id, cloudAccountStore.token == token else { return false }
            // CRÍTICO: em 401, preserva 100% dos dados locais e dirty-flags e pede re-login sem wipe!
            markCloudSessionExpiredWithoutWipe()
            return false
        } catch {
            if userInitiated {
                cloudErrorMessage = error.localizedDescription
            }
            return false
        }
    }

    /// As pendências ficam separadas por servidor e conta, sem credenciais, até a confirmação do envio.
    private func pendingChangesURL(userID: String) -> URL {
        let key = Data((cloudAccountStore.baseURL + "\n" + userID).utf8)
        let digest = SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
        return vocabularyStore.baseDirectory.appendingPathComponent("pending-sync-\(digest).json")
    }

    private func preservePendingChanges() throws {
        guard let userID = cloudUser?.id ?? cloudAccountStore.lastSyncedUserId else { return }
        let pending = CloudSyncPushRequest(
            vocabulary: vocabularyStore.syncableRecords(ids: cloudAccountStore.dirtyVocabularyIDs),
            transcriptions: historyStore.syncableItems(ids: cloudAccountStore.dirtyHistoryIDs)
        )
        guard !pending.vocabulary.isEmpty || !pending.transcriptions.isEmpty else { return }
        let data = try JSONEncoder().encode(pending)
        try data.write(to: pendingChangesURL(userID: userID), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func applyAuthenticatedSession(token: String, user: CloudUserProfile) throws {
        let archive = pendingChangesURL(userID: user.id)
        let pending = FileManager.default.fileExists(atPath: archive.path)
            ? try JSONDecoder().decode(CloudSyncPushRequest.self, from: Data(contentsOf: archive)) : nil
        if let previousUserId = cloudUser?.id ?? cloudAccountStore.lastSyncedUserId, previousUserId != user.id {
            try preservePendingChanges()
            cloudAccountStore.lastSyncedUserId = nil
            vocabularyStore.resetForAccountSwitch(seedDefaults: false)
            historyStore.clearAll()
            cloudAccountStore.lastSyncAt = nil
            cloudAccountStore.lastSyncCursor = nil
            cloudAccountStore.dirtyVocabularyIDs = []
            cloudAccountStore.dirtyHistoryIDs = []
            lastTranscriptionText = ""
            store.lastText = nil
        }
        if let pending {
            vocabularyStore.applyRemoteDelta(pending.vocabulary)
            historyStore.applyRemoteItems(pending.transcriptions, preservingIDs: Set(pending.transcriptions.map(\.id)))
            cloudAccountStore.dirtyVocabularyIDs.formUnion(pending.vocabulary.map(\.id))
            cloudAccountStore.dirtyHistoryIDs.formUnion(pending.transcriptions.map(\.id))
        }
        cloudAccountStore.saveAuthSession(token: token, user: user)
        cloudUser = user
        refreshPendingRetryState()
        isCloudSessionExpired = false
        cloudErrorMessage = nil
    }

    private func markCloudSessionExpiredWithoutWipe() {
        cloudSyncDebounceTask?.cancel()
        cloudSyncDebounceTask = nil
        pendingCloudResync = false
        cloudAccountStore.markSessionExpired()
        isCloudSessionExpired = true
        cloudSessions = []
        cloudErrorMessage = CloudAPIError.unauthenticated.localizedDescription
    }

    private func clearLocalAccountData(reseedDefaults: Bool) {
        cloudAccountStore.clearSession()
        cloudUser = nil
        refreshPendingRetryState()
        isCloudSessionExpired = false
        cloudSessions = []
        lastCloudSyncAt = nil
        vocabularyStore.resetForAccountSwitch(seedDefaults: reseedDefaults)
        historyStore.clearAll()
        lastTranscriptionText = ""
        lastProcessingMs = nil
        store.lastText = nil
        store.lastLatencyMs = nil
        store.clearCompletedResult()
    }

    private static func parseCloudISO(_ raw: String) -> Date? {
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return withFrac.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
    }
}

private extension String {
    var nilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
