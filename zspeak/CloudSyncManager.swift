import AppKit
import CryptoKit
import Darwin
import Foundation
import Observation
import os

/// Manifesto persistido com hashes de registros confirmados na nuvem por ID,
/// eliminando dependência de comparação de relógio local (`updatedAt > lastSyncAt`).
private struct SyncedRecordsManifest: Codable, Equatable, Sendable {
    var userId: String
    var vocabulary: [String: String] = [:]
    var transcriptions: [String: String] = [:]
    var prompts: [String: String] = [:]
}

/// Coordena autenticação multi-tenant e sincronização bidirecional offline-first do app macOS com a nuvem.
@MainActor
@Observable
final class CloudSyncManager {
    static let defaultSyncPageLimit = 200
    static let defaultPeriodicPullIntervalSeconds: TimeInterval = 120
    static let defaultBaseRetryDelaySeconds: TimeInterval = 5
    static let defaultMaxRetryDelaySeconds: TimeInterval = 300
    static let maxAutomaticRetries = 6
    nonisolated static let privateSyncDirectoryName = "cloud-sync-private"
    static let defaultPreCloudBackupRetention: TimeInterval = 30 * 24 * 60 * 60

    var user: MacCloudUserProfile?
    var sessions: [MacCloudSessionInfo] = []
    var isSyncing = false
    var isSessionExpired = false
    var lastSyncAt: String?
    var lastSyncSucceeded = false
    var errorMessage: String?
    var registrationMode: String?

    /// Espelha `accountStore.isTokenLoaded` para a UI reagir ao fim da leitura.
    private(set) var isTokenLoaded = false

    var isAuthenticated: Bool {
        user != nil && isTokenLoaded && !isSessionExpired && (accountStore.token?.isEmpty == false)
    }

    var baseURL: String {
        accountStore.baseURL
    }

    /// Indica se existe uma nova mutação local aguardando ciclo imediato ao término do sync em andamento.
    private(set) var pendingResync = false
    /// Contador de falhas transitórias consecutivas (controla backoff exponencial).
    private(set) var consecutiveSyncFailures = 0
    /// Quantidade de itens do último ciclo que perderam LWW (sem abortar o lote inteiro).
    private(set) var lastStaleConflictCount = 0

    private let accountStore: MacCloudAccountStore
    private let client: any MacCloudSyncClientProtocol
    private let userDefaults: UserDefaults
    private let appSupportDirectory: URL?
    private let periodicPullInterval: TimeInterval
    private let baseRetryDelaySeconds: TimeInterval
    private let maxRetryDelaySeconds: TimeInterval
    private let debounceIntervalSeconds: TimeInterval
    private let focusPullThrottleSeconds: TimeInterval

    private weak var appState: AppState?
    private var vocabularyStore: VocabularyStore?
    private var transcriptionStore: TranscriptionStore?
    private var promptStore: CorrectionPromptStore?

    @ObservationIgnored
    nonisolated(unsafe) private var debounceTask: Task<Void, Never>?
    @ObservationIgnored
    nonisolated(unsafe) private var periodicPullTask: Task<Void, Never>?
    @ObservationIgnored
    nonisolated(unsafe) private var retryTask: Task<Void, Never>?
    @ObservationIgnored
    nonisolated(unsafe) private var focusObserver: NSObjectProtocol?
    @ObservationIgnored
    nonisolated(unsafe) private var defaultsObserver: NSObjectProtocol?

    private var pendingUserInitiatedResync = false
    private var preferencesDirty = false
    private var isApplyingRemotePreferences = false
    private var lastObservedPreferencesValues: [String: MacCloudPreferenceValue] = [:]
    private var lastSuccessfulSyncDate: Date?
    private var hasLocalMutationInSession = false

    private var syncedManifest: SyncedRecordsManifest?
    private var manifestLoadedFromPersistence = false

    /// Fila serial de I/O fora da `@MainActor` para manifesto (`fsync`) e backups.
    @ObservationIgnored
    private let ioQueue = DispatchQueue(label: "com.zspeak.CloudSync.io", qos: .utility)
    @ObservationIgnored
    private var didEnsurePreCloudBackupsThisSession = false

    /// Hooks internos de teste para confirmar execução fora da Main Thread.
    @ObservationIgnored
    private let beforeDirtyDigestLock = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    @ObservationIgnored
    private let beforeManifestWriteLock = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

    var onBeforeDirtyDigestComputation: (@Sendable () -> Void)? {
        get { beforeDirtyDigestLock.withLock { $0 } }
        set { beforeDirtyDigestLock.withLock { $0 = newValue } }
    }

    var onBeforeManifestDiskWrite: (@Sendable () -> Void)? {
        get { beforeManifestWriteLock.withLock { $0 } }
        set { beforeManifestWriteLock.withLock { $0 = newValue } }
    }

    private static let manifestDefaultsKey = "zspeak.cloud.syncedManifest"
    private static let manifestFileName = "cloud-sync-state.json"

    init(
        accountStore: MacCloudAccountStore = MacCloudAccountStore(),
        client: any MacCloudSyncClientProtocol = MacCloudSyncClient(),
        userDefaults: UserDefaults = .standard,
        appSupportDirectory: URL? = nil,
        periodicPullInterval: TimeInterval = CloudSyncManager.defaultPeriodicPullIntervalSeconds,
        baseRetryDelaySeconds: TimeInterval = CloudSyncManager.defaultBaseRetryDelaySeconds,
        maxRetryDelaySeconds: TimeInterval = CloudSyncManager.defaultMaxRetryDelaySeconds,
        debounceIntervalSeconds: TimeInterval = 1.5,
        focusPullThrottleSeconds: TimeInterval = 15,
        observeSystemEvents: Bool = true
    ) {
        self.accountStore = accountStore
        self.client = client
        self.userDefaults = userDefaults
        self.periodicPullInterval = max(0, periodicPullInterval)
        self.baseRetryDelaySeconds = max(0.05, baseRetryDelaySeconds)
        self.maxRetryDelaySeconds = max(self.baseRetryDelaySeconds, maxRetryDelaySeconds)
        self.debounceIntervalSeconds = max(0.05, debounceIntervalSeconds)
        self.focusPullThrottleSeconds = max(0, focusPullThrottleSeconds)

        if let appSupportDirectory {
            self.appSupportDirectory = appSupportDirectory
        } else {
            self.appSupportDirectory = SafePath.firstURL(for: .applicationSupportDirectory)
                .appendingPathComponent("zspeak", isDirectory: true)
        }
        self.user = accountStore.currentUser
        self.lastSyncAt = accountStore.lastSyncAt
        self.isTokenLoaded = accountStore.isTokenLoaded
        self.isSessionExpired = isTokenLoaded && (self.user != nil) && (accountStore.token?.isEmpty != false)
        self.lastObservedPreferencesValues = currentPreferencesValues()
        self.loadSyncedManifest()

        if observeSystemEvents {
            setupObservers()
        }
    }

    deinit {
        debounceTask?.cancel()
        periodicPullTask?.cancel()
        retryTask?.cancel()
        if let focusObserver {
            NotificationCenter.default.removeObserver(focusObserver)
        }
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
        }
    }

    private func setupObservers() {
        focusObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.handleAppDidBecomeActive()
            }
        }

        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: userDefaults,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.handleUserDefaultsChanged()
            }
        }
    }

    func attach(
        appState: AppState,
        vocabularyStore: VocabularyStore,
        transcriptionStore: TranscriptionStore,
        promptStore: CorrectionPromptStore
    ) {
        self.appState = appState
        appState.cloudSyncManager = self
        self.vocabularyStore = vocabularyStore
        self.transcriptionStore = transcriptionStore
        transcriptionStore.trackPendingUploads = user != nil
        self.promptStore = promptStore

        vocabularyStore.onLocalMutation = { [weak self] in
            self?.handleStoreMutation()
        }
        transcriptionStore.onLocalMutation = { [weak self] in
            self?.handleStoreMutation()
        }
        promptStore.onLocalMutation = { [weak self] in
            self?.handleStoreMutation()
        }

        guard user != nil else { return }
        if isTokenLoaded {
            startBackgroundSyncIfAuthenticated()
        } else {
            Task { @MainActor [weak self] in
                await self?.accountStore.loadToken()
                self?.finishTokenLoading()
            }
        }
    }

    private func finishTokenLoading() {
        guard !isTokenLoaded else { return }
        isTokenLoaded = true
        isSessionExpired = user != nil && accountStore.token?.isEmpty != false
        startBackgroundSyncIfAuthenticated()
    }

    private func startBackgroundSyncIfAuthenticated() {
        guard isAuthenticated else { return }
        startPeriodicPullIfNeeded()
        Task { @MainActor [weak self] in
            await self?.syncNow(userInitiated: false)
        }
    }

    /// Consulta opcionalmente o modo de cadastro do servidor (`closed`, `invite_only`, `open`).
    func refreshAuthConfig() async {
        if let config = try? await client.authConfig(baseURL: accountStore.baseURL) {
            registrationMode = config.registrationMode
        }
    }

    func register(
        name: String,
        email: String,
        password: String,
        inviteCode: String? = nil
    ) async throws {
        let res = try await client.register(
            baseURL: accountStore.baseURL,
            name: name,
            email: email,
            password: password,
            inviteCode: inviteCode
        )
        try applyAuthenticatedSession(token: res.token, user: res.user)
        _ = await syncNow(userInitiated: true)
    }

    func login(email: String, password: String) async throws {
        let res = try await client.login(
            baseURL: accountStore.baseURL,
            email: email,
            password: password
        )
        try applyAuthenticatedSession(token: res.token, user: res.user)
        _ = await syncNow(userInitiated: true)
    }

    /// Logout explícito: revoga sessão e limpa registros sincronizados para isolar a conta,
    /// preservando arquivos WAV locais (respeitando a garantia de `AccountPage`).
    func logout() async {
        do {
            if let owner = user?.id ?? accountStore.lastSyncedUserId {
                try savePendingChanges(for: owner)
            }
        } catch {
            errorMessage = "Não foi possível guardar as pendências neste Mac. A conta continua aberta."
            return
        }
        let token = accountStore.token
        let baseURL = accountStore.baseURL
        stopBackgroundTasks()
        clearLocalAccountDataForExplicitLogout()
        if let token, !token.isEmpty {
            try? await client.logout(baseURL: baseURL, token: token)
        }
    }

    func changePassword(current: String, new: String, revokeOthers: Bool) async throws {
        guard let token = accountStore.token, !token.isEmpty, !isSessionExpired else {
            throw MacCloudAPIError.unauthenticated
        }
        do {
            try await client.changePassword(
                baseURL: accountStore.baseURL,
                token: token,
                currentPassword: current,
                newPassword: new,
                revokeOtherSessions: revokeOthers
            )
            await refreshSessions()
        } catch MacCloudAPIError.unauthenticated {
            handleSessionExpired()
            throw MacCloudAPIError.unauthenticated
        }
    }

    func refreshSessions() async {
        guard let token = accountStore.token, !token.isEmpty, !isSessionExpired else {
            sessions = []
            return
        }
        do {
            sessions = try await client.listSessions(baseURL: accountStore.baseURL, token: token)
        } catch MacCloudAPIError.unauthenticated {
            // CRÍTICO: 401 nunca apaga dados locais ou WAVs; apenas marca sessão expirada.
            handleSessionExpired()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func revokeSession(id: String) async {
        guard let token = accountStore.token, !token.isEmpty, !isSessionExpired else { return }
        do {
            try await client.revokeSession(baseURL: accountStore.baseURL, token: token, sessionId: id)
            await refreshSessions()
        } catch MacCloudAPIError.unauthenticated {
            handleSessionExpired()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Marca preferências locais como alteradas para envio no próximo ciclo de sync.
    func markPreferencesDirty(at updatedAt: Date = Date()) {
        lastObservedPreferencesValues = currentPreferencesValues()
        preferencesDirty = true
        accountStore.localPreferencesUpdatedAt = updatedAt
        scheduleSync()
    }

    /// Dispara pull leve quando o app volta ao foco (com throttle para evitar rajadas ao trocar de janela).
    func handleAppDidBecomeActive() {
        guard isAuthenticated, !isSyncing else { return }
        if !pendingResync && !preferencesDirty,
           let lastOk = lastSuccessfulSyncDate,
           Date().timeIntervalSince(lastOk) < focusPullThrottleSeconds {
            return
        }
        Task { @MainActor [weak self] in
            await self?.syncNow(userInitiated: false)
        }
    }

    func scheduleSync() {
        guard isAuthenticated else { return }
        if isSyncing {
            // Nunca descarta mutações ocorridas durante um ciclo em andamento.
            pendingResync = true
            return
        }
        debounceTask?.cancel()
        let delayMs = max(50, Int(debounceIntervalSeconds * 1000))
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled else { return }
            self?.debounceTask = nil
            await self?.syncNow(userInitiated: false)
        }
    }

    /// Executa sincronização completa (pull paginado por cursor `server_synced_at` + push apenas de itens dirty).
    /// Retorna `true` quando o ciclo concluiu sem erro; `false` se falhou ou não pôde executar.
    @discardableResult
    func syncNow(userInitiated: Bool = false) async -> Bool {
        guard user != nil,
              let token = accountStore.token,
              !token.isEmpty,
              !isSessionExpired else {
            if userInitiated {
                lastSyncSucceeded = false
                errorMessage = MacCloudAPIError.unauthenticated.localizedDescription
            }
            return false
        }

        if isSyncing {
            pendingResync = true
            if userInitiated {
                pendingUserInitiatedResync = true
            }
            return false
        }

        debounceTask?.cancel()
        debounceTask = nil
        retryTask?.cancel()
        retryTask = nil

        isSyncing = true
        var currentUserInitiated = userInitiated
        var overallSuccess = false

        defer {
            isSyncing = false
            pendingUserInitiatedResync = false
        }

        repeat {
            pendingResync = false
            let cycleSuccess = await performSyncCycle(userInitiated: currentUserInitiated)
            overallSuccess = cycleSuccess
            if !cycleSuccess {
                break
            }
            currentUserInitiated = pendingUserInitiatedResync
            pendingUserInitiatedResync = false
        } while pendingResync && isAuthenticated

        return overallSuccess
    }

    /// Calcula o atraso de backoff exponencial para erros transitórios (respeitando `Retry-After`).
    func nextBackoffDelay(attempt: Int, retryAfterSeconds: Int? = nil) -> TimeInterval {
        let clampedAttempt = max(1, attempt)
        let exponent = min(clampedAttempt - 1, 8)
        let exponential = min(maxRetryDelaySeconds, baseRetryDelaySeconds * pow(2.0, Double(exponent)))
        if let retryAfterSeconds, retryAfterSeconds > 0 {
            return min(maxRetryDelaySeconds, max(exponential, TimeInterval(retryAfterSeconds)))
        }
        return exponential
    }

    // MARK: - Ciclo interno de sincronização

    private func handleStoreMutation() {
        hasLocalMutationInSession = true
        scheduleSync()
    }

    private func handleUserDefaultsChanged() {
        guard !isApplyingRemotePreferences else { return }
        let current = currentPreferencesValues()
        guard current != lastObservedPreferencesValues else { return }
        lastObservedPreferencesValues = current
        preferencesDirty = true
        accountStore.localPreferencesUpdatedAt = Date()
        scheduleSync()
    }

    private func performSyncCycle(userInitiated: Bool) async -> Bool {
        guard let activeUser = user,
              let token = accountStore.token,
              !token.isEmpty,
              !isSessionExpired else {
            lastSyncSucceeded = false
            return false
        }

        if userInitiated {
            errorMessage = nil
        }

        guard transcriptionStore?.requiresRecovery != true else {
            lastSyncSucceeded = false
            errorMessage = "Sincronização pausada para proteger o histórico. Confira os arquivos neste Mac."
            return false
        }
        let sessionURL = accountStore.baseURL
        func sameSession() -> Bool {
            !Task.isCancelled && user?.id == activeUser.id && accountStore.token == token
                && accountStore.baseURL == sessionURL && !isSessionExpired
        }
        await ensurePreCloudBackupsAsync()
        guard sameSession() else { return false }

        do {
            let previousUserId = accountStore.lastSyncedUserId
            let isSwitchingAccount = (previousUserId != nil && previousUserId != activeUser.id)
            if isSwitchingAccount {
                if let previousUserId { try savePendingChanges(for: previousUserId) }
                resetStoresForSwitch()
                accountStore.clearSyncWatermarks()
                resetSyncedManifest(for: activeUser.id)
            }

            transcriptionStore?.trackPendingUploads = true
            let existingCursor = accountStore.syncCursor ?? accountStore.lastSyncAt
            let isInitialPull = previousUserId != activeUser.id || existingCursor == nil

            if syncedManifest?.userId != activeUser.id {
                syncedManifest = SyncedRecordsManifest(userId: activeUser.id)
                manifestLoadedFromPersistence = false
            }

            // 1. Pull paginado em loop até `hasMore == false` usando cursor baseado em `server_synced_at`.
            var pageCursor: String? = isInitialPull ? nil : existingCursor
            var pagesFetched = 0
            let maxPages = 200
            var latestPullServerTime: String?
            var latestPullCursor: String?

            var pulledVocab: [MacCloudVocabularyDTO] = []
            var pulledTranscriptions: [MacCloudTranscriptionDTO] = []
            var pulledPrompts: [MacCloudPromptDTO] = []
            var pulledPreferences: MacCloudPreferencesDTO?

            repeat {
                pagesFetched += 1
                let pullRes = try await client.pullSync(
                    baseURL: accountStore.baseURL,
                    token: token,
                    since: pageCursor,
                    cursor: pageCursor,
                    limit: Self.defaultSyncPageLimit
                )
                guard sameSession() else { return false }
                guard pullRes.ok else { throw MacCloudAPIError.serverError("Falha ao receber alterações da conta.") }
                latestPullServerTime = pullRes.serverTime
                if let next = pullRes.nextCursor, !next.isEmpty {
                    latestPullCursor = next
                } else {
                    latestPullCursor = pullRes.serverTime
                }

                pulledVocab.append(contentsOf: pullRes.vocabulary)
                pulledTranscriptions.append(contentsOf: pullRes.transcriptions)
                pulledPrompts.append(contentsOf: pullRes.correctionPrompts)
                if let remotePrefs = pullRes.preferences {
                    pulledPreferences = remotePrefs
                }

                guard pullRes.hasMore == true else { break }
                guard let nextCursor = pullRes.nextCursor, !nextCursor.isEmpty, nextCursor != pageCursor else {
                    throw MacCloudAPIError.serverError("A sincronização foi interrompida porque a próxima página não chegou.")
                }
                pageCursor = nextCursor
            } while pagesFetched < maxPages

            // Migração única de baseline para instalações que já tinham `lastSyncAt` antes do manifesto dirty-flag.
            if !isInitialPull && !manifestLoadedFromPersistence, let legacySince = existingCursor.flatMap(CloudISO8601.parse) {
                seedUpgradeBaselineManifestIfNeeded(userId: activeUser.id, legacySince: legacySince)
            }

            // 2. Aplica deltas remotos nos stores locais e registra no manifesto apenas o que ficou em paridade com a nuvem.
            let vocabChanged = vocabularyStore?.applyRemoteDelta(
                pulledVocab,
                isInitialAccountPull: isInitialPull
            ) ?? false
            _ = transcriptionStore?.applyRemoteRecords(pulledTranscriptions)
            transcriptionStore?.confirmUploaded(pulledTranscriptions)
            _ = promptStore?.applyRemotePrompts(
                pulledPrompts,
                isInitialAccountPull: isInitialPull
            )

            await recordPulledParityInManifestAsync(
                userId: activeUser.id,
                pulledVocab: pulledVocab,
                pulledTranscriptions: pulledTranscriptions,
                pulledPrompts: pulledPrompts
            )
            guard sameSession() else { return false }

            if let remotePrefs = pulledPreferences {
                let currentPrefsBeforePull = currentPreferencesValues()
                let syncedPrefsBeforePull = accountStore.lastSyncedPreferences
                let hasLocalPendingPrefChanges: Bool
                if let syncedPrefsBeforePull {
                    hasLocalPendingPrefChanges = preferencesDirty || currentPrefsBeforePull != syncedPrefsBeforePull
                } else {
                    hasLocalPendingPrefChanges = preferencesDirty
                }

                let remotePrefDate = CloudISO8601.parse(remotePrefs.updatedAt)
                let localPrefDate = accountStore.localPreferencesUpdatedAt ?? Date()
                let shouldApplyRemotePrefs: Bool
                if !hasLocalPendingPrefChanges {
                    shouldApplyRemotePrefs = true
                } else if let remotePrefDate, remotePrefDate > localPrefDate {
                    // Alteração remota estritamente mais nova vence LWW.
                    shouldApplyRemotePrefs = true
                } else {
                    // Preserva edições locais pendentes feitas offline (mais novas ou iguais) para envio na etapa 3.
                    shouldApplyRemotePrefs = false
                }

                if shouldApplyRemotePrefs {
                    applySyncablePreferences(remotePrefs.values)
                    let postApplyPrefs = currentPreferencesValues()
                    accountStore.lastSyncedPreferences = postApplyPrefs
                    accountStore.localPreferencesUpdatedAt = nil
                    lastObservedPreferencesValues = postApplyPrefs
                    preferencesDirty = false
                } else {
                    // Mescla chaves remotas que não foram alteradas localmente, preservando as edições offline locais.
                    var nonConflictingRemote: [String: MacCloudPreferenceValue] = [:]
                    for (key, remoteVal) in remotePrefs.values {
                        let baselineVal = syncedPrefsBeforePull?[key]
                        let localVal = currentPrefsBeforePull[key]
                        if localVal == baselineVal && remoteVal != localVal {
                            nonConflictingRemote[key] = remoteVal
                        }
                    }
                    if !nonConflictingRemote.isEmpty {
                        applySyncablePreferences(nonConflictingRemote)
                    }
                    preferencesDirty = true
                    if accountStore.localPreferencesUpdatedAt == nil {
                        accountStore.localPreferencesUpdatedAt = localPrefDate
                    }
                }
            }

            if vocabChanged {
                try? await appState?.applyVocabulary()
            }

            guard sameSession() else { return false }
            // 3. Seleciona registros locais dirty fora da @MainActor (JSONEncoder único + SHA-256).
            var manifest = syncedManifest ?? SyncedRecordsManifest(userId: activeUser.id)
            let allLocalVocab = vocabularyStore?.syncableRecords(since: nil) ?? []
            let allLocalTranscriptions = transcriptionStore?.syncableRecords(since: nil) ?? []
            let allLocalPrompts = promptStore?.syncablePrompts(since: nil) ?? []
            let manifestSnapshot = manifest
            let digestHook = onBeforeDirtyDigestComputation

            let dirtySelection = await Task.detached(priority: .utility) {
                digestHook?()
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]

                var vocab: [MacCloudVocabularyDTO] = []
                var vocabDigests: [String: String] = [:]
                for dto in allLocalVocab {
                    let digest = Self.recordDigest(dto, using: encoder)
                    if manifestSnapshot.vocabulary[dto.id] != digest {
                        vocab.append(dto)
                        vocabDigests[dto.id] = digest
                    }
                }

                var transcriptions: [MacCloudTranscriptionDTO] = []
                var transDigests: [String: String] = [:]
                for dto in allLocalTranscriptions {
                    let digest = Self.recordDigest(dto, using: encoder)
                    if manifestSnapshot.transcriptions[dto.id] != digest {
                        transcriptions.append(dto)
                        transDigests[dto.id] = digest
                    }
                }

                var prompts: [MacCloudPromptDTO] = []
                var promptDigests: [String: String] = [:]
                for dto in allLocalPrompts {
                    let digest = Self.recordDigest(dto, using: encoder)
                    if manifestSnapshot.prompts[dto.id] != digest {
                        prompts.append(dto)
                        promptDigests[dto.id] = digest
                    }
                }

                return (vocab, vocabDigests, transcriptions, transDigests, prompts, promptDigests)
            }.value
            guard sameSession() else { return false }

            let dirtyVocab = dirtySelection.0
            let sentVocabDigests = dirtySelection.1
            let dirtyTranscriptions = dirtySelection.2
            let sentTransDigests = dirtySelection.3
            let dirtyPrompts = dirtySelection.4
            let sentPromptDigests = dirtySelection.5

            // Preferências: nunca envia `updatedAt = Date()` a cada boot; só envia quando dirty ou no 1º registro sem prefs remotas.
            let currentPrefs = currentPreferencesValues()
            let syncedPrefs = accountStore.lastSyncedPreferences
            let shouldPushPreferences: Bool
            if let syncedPrefs {
                shouldPushPreferences = preferencesDirty || currentPrefs != syncedPrefs
            } else if isInitialPull {
                shouldPushPreferences = (pulledPreferences == nil) && !currentPrefs.isEmpty
            } else {
                shouldPushPreferences = preferencesDirty
            }
            let localPrefsUpdatedAt = accountStore.localPreferencesUpdatedAt ?? Date()
            let localPrefs: MacCloudPreferencesDTO? = shouldPushPreferences
                ? MacCloudPreferencesDTO(values: currentPrefs, updatedAt: CloudISO8601.string(from: localPrefsUpdatedAt))
                : nil

            var finalDisplaySyncTime = latestPullServerTime ?? CloudISO8601.string(from: Date())
            var staleConflictCount = 0
            var hasRejectedItems = false
            if !dirtyVocab.isEmpty || !dirtyTranscriptions.isEmpty || !dirtyPrompts.isEmpty || localPrefs != nil {
                let request = MacCloudSyncPushRequest(
                    vocabulary: dirtyVocab, transcriptions: dirtyTranscriptions,
                    correctionPrompts: dirtyPrompts, preferences: localPrefs
                )
                let batches = try request.batches()
                for (index, batch) in batches.enumerated() {
                    guard sameSession() else { return false }
                    let pushRes = try await client.pushSync(baseURL: accountStore.baseURL, token: token, payload: batch)
                    guard sameSession() else { return false }

                    let appliedVocab: [MacCloudVocabularyDTO]
                    let appliedTrans: [MacCloudTranscriptionDTO]
                    let appliedPrompts: [MacCloudPromptDTO]
                    let rekeyed: [String: String]
                    let prefsApplied: Bool

                    if let reconciliation = batch.reconcile(with: pushRes) {
                        appliedVocab = batch.vocabulary.filter { reconciliation.appliedVocabularyIDs.contains($0.id.lowercased()) }
                        appliedTrans = batch.transcriptions.filter { reconciliation.appliedTranscriptionIDs.contains($0.id.lowercased()) }
                        appliedPrompts = batch.correctionPrompts.filter { reconciliation.appliedPromptIDs.contains($0.id.lowercased()) }
                        rekeyed = reconciliation.rekeyedVocabularyIDs
                        prefsApplied = reconciliation.preferencesApplied
                        staleConflictCount += reconciliation.staleCount
                        if reconciliation.rejectedCount > 0 {
                            hasRejectedItems = true
                        }
                    } else {
                        guard batch.confirmed(by: pushRes) else {
                            throw MacCloudAPIError.serverError("Parte do envio ficou pendente. Sincronize novamente.")
                        }
                        appliedVocab = batch.vocabulary
                        appliedTrans = batch.transcriptions
                        appliedPrompts = batch.correctionPrompts
                        rekeyed = Dictionary(
                            (pushRes.rekeyedVocabularyIds ?? [:]).map { ($0.key.lowercased(), $0.value.lowercased()) },
                            uniquingKeysWith: { _, latest in latest }
                        )
                        prefsApplied = batch.preferences != nil
                    }

                    if !rekeyed.isEmpty {
                        let rekeyChanged = vocabularyStore?.applyRemoteDelta([], rekeyedIds: rekeyed) ?? false
                        if rekeyChanged {
                            try? await appState?.applyVocabulary()
                            guard sameSession() else { return false }
                        }
                    }

                    // Confirma no manifesto apenas os digests exatos que foram aceitos pelo servidor.
                    for word in appliedVocab {
                        let sentID = word.id
                        let sentDigest = sentVocabDigests[sentID]
                        if let canonicalID = rekeyed[sentID.lowercased()] {
                            manifest.vocabulary.removeValue(forKey: sentID)
                            let sentCanonical = MacCloudVocabularyDTO(
                                id: canonicalID, term: word.term, aliases: word.aliases, weight: word.weight,
                                context: word.context, isEnabled: word.isEnabled, createdAt: word.createdAt,
                                updatedAt: word.updatedAt, deletedAt: word.deletedAt
                            )
                            manifest.vocabulary[canonicalID] = Self.recordDigest(sentCanonical)
                        } else {
                            manifest.vocabulary[sentID] = sentDigest
                        }
                    }
                    if !appliedTrans.isEmpty {
                        transcriptionStore?.confirmUploaded(appliedTrans)
                    }
                    for text in appliedTrans {
                        manifest.transcriptions[text.id] = sentTransDigests[text.id]
                    }
                    for prompt in appliedPrompts {
                        manifest.prompts[prompt.id] = sentPromptDigests[prompt.id]
                    }

                    if prefsApplied {
                        accountStore.lastSyncedPreferences = currentPrefs
                        if currentPreferencesValues() == currentPrefs {
                            preferencesDirty = false
                            accountStore.localPreferencesUpdatedAt = nil
                            lastObservedPreferencesValues = currentPrefs
                        }
                    }

                    finalDisplaySyncTime = pushRes.serverTime
                    if hasRejectedItems || index + 1 < batches.count {
                        syncedManifest = manifest
                        manifestLoadedFromPersistence = true
                        await saveSyncedManifestAsync(manifest)
                    }
                    if hasRejectedItems {
                        lastStaleConflictCount = staleConflictCount
                        throw MacCloudAPIError.serverError("Parte do envio ficou pendente. Sincronize novamente.")
                    }
                }
            } else if accountStore.lastSyncedPreferences == nil {
                accountStore.lastSyncedPreferences = currentPrefs
                lastObservedPreferencesValues = currentPrefs
            }
            lastStaleConflictCount = staleConflictCount

            // Compacta o manifesto removendo IDs que não existem mais nos stores locais.
            pruneManifest(&manifest)
            syncedManifest = manifest
            manifestLoadedFromPersistence = true
            await saveSyncedManifestAsync(manifest)

            // IMPORTANTE: o cursor de pull avança apenas para o watermark do pull (`latestPullCursor`),
            // nunca para `pushRes.serverTime`, para não pular registros de outros aparelhos entre pull e push.
            accountStore.lastSyncedUserId = activeUser.id
            if let latestPullCursor, !latestPullCursor.isEmpty {
                accountStore.syncCursor = latestPullCursor
            }
            if let url = try? pendingURL(for: activeUser.id) { try? FileManager.default.removeItem(at: url) }
            if let legacyURL = try? legacyPendingURL(for: activeUser.id) { try? FileManager.default.removeItem(at: legacyURL) }
            cleanupOldPreCloudBackupsAsync()
            accountStore.lastSyncAt = finalDisplaySyncTime
            lastSyncAt = finalDisplaySyncTime
            lastSyncSucceeded = true
            lastSuccessfulSyncDate = Date()
            consecutiveSyncFailures = 0
            errorMessage = nil
            return true
        } catch MacCloudAPIError.unauthenticated {
            guard sameSession() else { return false }
            // CRÍTICO: em 401 (sessão expirada), NUNCA chamar resetForAccountSwitch() nem apagar dados/WAVs locais!
            handleSessionExpired()
            return false
        } catch is CancellationError {
            return false
        } catch {
            guard sameSession() else { return false }
            lastSyncSucceeded = false
            if userInitiated {
                errorMessage = error.localizedDescription
            }
            scheduleRetryIfTransient(for: error)
            return false
        }
    }

    private func scheduleRetryIfTransient(for error: Error) {
        guard isAuthenticated else { return }
        guard let apiError = error as? MacCloudAPIError, apiError.isTransient else { return }

        consecutiveSyncFailures += 1
        guard consecutiveSyncFailures <= Self.maxAutomaticRetries else { return }

        let delay = nextBackoffDelay(
            attempt: consecutiveSyncFailures,
            retryAfterSeconds: apiError.retryAfterSeconds
        )
        let delayMs = max(50, Int(delay * 1000))

        retryTask?.cancel()
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled, let self, self.isAuthenticated else { return }
            self.retryTask = nil
            await self.syncNow(userInitiated: false)
        }
    }

    private func startPeriodicPullIfNeeded() {
        periodicPullTask?.cancel()
        periodicPullTask = nil
        guard periodicPullInterval > 0, isAuthenticated else { return }
        let intervalMs = max(100, Int(periodicPullInterval * 1000))
        periodicPullTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(intervalMs))
                guard !Task.isCancelled, let self, self.isAuthenticated else { break }
                await self.syncNow(userInitiated: false)
            }
        }
    }

    private func stopBackgroundTasks() {
        debounceTask?.cancel()
        debounceTask = nil
        retryTask?.cancel()
        retryTask = nil
        periodicPullTask?.cancel()
        periodicPullTask = nil
    }

    private struct PendingChanges: Codable {
        let owner: String
        let vocabulary: [MacCloudVocabularyDTO]
        let transcriptions: [MacCloudTranscriptionDTO]
        let prompts: [MacCloudPromptDTO]
        let privateRecords: [TranscriptionRecord]
        let preferences: MacCloudPreferencesDTO?

        var isEmpty: Bool {
            vocabulary.isEmpty && transcriptions.isEmpty && prompts.isEmpty &&
                privateRecords.isEmpty && preferences == nil
        }
    }

    nonisolated static func privateSyncDirectory(in appSupportDirectory: URL) -> URL {
        appSupportDirectory.appendingPathComponent(privateSyncDirectoryName, isDirectory: true)
    }

    nonisolated private static func ensurePrivateDirectory(at directory: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    /// Grava o arquivo já com permissão `0o600` na criação do arquivo temporário e faz
    /// `rename` atômico para eliminar qualquer janela `0o644` em disco.
    nonisolated static func writePrivateFile(
        _ data: Data,
        to url: URL,
        enforceDirectoryPermissions: Bool = true
    ) throws {
        let directory = url.deletingLastPathComponent()
        if enforceDirectoryPermissions {
            try ensurePrivateDirectory(at: directory)
        } else {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        let tempURL = directory.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        var moved = false
        defer {
            if !moved {
                unlink(tempURL.path)
            }
        }

        guard fchmod(fd, 0o600) == 0 else {
            let err = errno
            close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                let written = Darwin.write(fd, baseAddress.advanced(by: offset), rawBuffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    let err = errno
                    close(fd)
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
                }
                offset += written
            }
        }

        _ = fsync(fd)
        guard close(fd) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        guard rename(tempURL.path, url.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        moved = true
    }

    func pendingURL(for owner: String) throws -> URL {
        guard let appSupportDirectory else { throw CocoaError(.fileNoSuchFile) }
        let key = Self.recordDigest([accountStore.baseURL, owner])
        return Self.privateSyncDirectory(in: appSupportDirectory).appendingPathComponent("pending-\(key).json")
    }

    private func legacyPendingURL(for owner: String) throws -> URL {
        guard let appSupportDirectory else { throw CocoaError(.fileNoSuchFile) }
        let key = Self.recordDigest([accountStore.baseURL, owner])
        return appSupportDirectory.appendingPathComponent("pending-\(key).json")
    }

    /// Não libera os dados da sessão anterior até confirmar a cópia local das edições offline.
    private func savePendingChanges(for owner: String) throws {
        guard transcriptionStore?.requiresRecovery != true else { throw CocoaError(.fileReadCorruptFile) }
        let manifest = syncedManifest?.userId == owner ? syncedManifest : nil
        let url = try pendingURL(for: owner)
        let legacyURL = try legacyPendingURL(for: owner)
        let prefs = currentPreferencesValues()
        let dirtyPrefs = preferencesDirty || accountStore.localPreferencesUpdatedAt != nil
            || (accountStore.lastSyncedPreferences.map { $0 != prefs } ?? false)
        let pending = PendingChanges(
            owner: owner,
            vocabulary: (vocabularyStore?.syncableRecords() ?? []).filter { manifest?.vocabulary[$0.id] != Self.recordDigest($0) },
            transcriptions: (transcriptionStore?.syncableRecords() ?? []).filter { manifest?.transcriptions[$0.id] != Self.recordDigest($0) },
            prompts: (promptStore?.syncablePrompts() ?? []).filter { manifest?.prompts[$0.id] != Self.recordDigest($0) },
            privateRecords: transcriptionStore?.records.filter(\.localOnly) ?? [],
            preferences: dirtyPrefs ? MacCloudPreferencesDTO(
                values: prefs, updatedAt: CloudISO8601.string(from: accountStore.localPreferencesUpdatedAt ?? Date())
            ) : nil
        )
        if pending.isEmpty {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            if FileManager.default.fileExists(atPath: legacyURL.path) { try FileManager.default.removeItem(at: legacyURL) }
            return
        }
        let data = try JSONEncoder().encode(pending)
        try Self.writePrivateFile(data, to: url)
        if FileManager.default.fileExists(atPath: legacyURL.path) {
            try? FileManager.default.removeItem(at: legacyURL)
        }
        guard try Data(contentsOf: url) == data else { throw CocoaError(.fileWriteUnknown) }
    }

    private func applyAuthenticatedSession(token: String, user newUser: MacCloudUserProfile) throws {
        guard transcriptionStore?.requiresRecovery != true else {
            throw MacCloudAPIError.serverError("Recupere o histórico local antes de trocar de conta.")
        }
        let url = try pendingURL(for: newUser.id)
        let legacyURL = try legacyPendingURL(for: newUser.id)
        var pending: PendingChanges?
        do {
            pending = try JSONDecoder().decode(PendingChanges.self, from: Data(contentsOf: url))
            guard pending?.owner == newUser.id else { throw CocoaError(.fileReadCorruptFile) }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            do {
                pending = try JSONDecoder().decode(PendingChanges.self, from: Data(contentsOf: legacyURL))
                guard pending?.owner == newUser.id else { throw CocoaError(.fileReadCorruptFile) }
            } catch let legacyError as CocoaError where legacyError.code == .fileReadNoSuchFile {
                pending = nil
            }
        }
        if let previous = user?.id ?? accountStore.lastSyncedUserId, previous != newUser.id {
            try savePendingChanges(for: previous)
            stopBackgroundTasks()
            clearLocalAccountDataForExplicitLogout()
            resetSyncedManifest(for: newUser.id)
        }
        transcriptionStore?.trackPendingUploads = true
        if let pending {
            transcriptionStore?.protectPending(pending.transcriptions)
            try transcriptionStore?.restorePrivateRecords(pending.privateRecords)
            _ = vocabularyStore?.applyRemoteDelta(pending.vocabulary)
            _ = transcriptionStore?.applyRemoteRecords(pending.transcriptions)
            _ = promptStore?.applyRemotePrompts(pending.prompts)
            if let prefs = pending.preferences {
                applySyncablePreferences(prefs.values)
                accountStore.localPreferencesUpdatedAt = CloudISO8601.parse(prefs.updatedAt)
                preferencesDirty = true
            }
        }
        accountStore.saveAuthSession(token: token, user: newUser)
        isTokenLoaded = true
        self.user = newUser
        self.isSessionExpired = false
        self.consecutiveSyncFailures = 0
        self.errorMessage = nil
        startPeriodicPullIfNeeded()
    }

    /// Trata 401 (sessão expirada): limpa apenas o token no Keychain e pede re-login mantendo todos os dados/WAVs locais intactos.
    private func handleSessionExpired() {
        stopBackgroundTasks()
        consecutiveSyncFailures = 0
        accountStore.clearTokenOnly()
        sessions = []
        isSessionExpired = true
        lastSyncSucceeded = false
        errorMessage = MacCloudAPIError.unauthenticated.localizedDescription
    }

    /// Logout explícito: isola registros sincronizados do Mac preservando arquivos WAV e backups locais.
    private func clearLocalAccountDataForExplicitLogout() {
        accountStore.clearSession()
        user = nil
        sessions = []
        lastSyncAt = nil
        isSessionExpired = false
        lastSyncSucceeded = false
        pendingResync = false
        preferencesDirty = false
        consecutiveSyncFailures = 0
        errorMessage = nil
        clearSyncedManifestPersistence()
        resetStoresForSwitch()
    }

    private func resetStoresForSwitch() {
        vocabularyStore?.resetForAccountSwitch()
        // TranscriptionStore.resetForAccountSwitch() não remove arquivos WAV locais em audio/ (garantia de AccountPage).
        transcriptionStore?.resetForAccountSwitch()
        promptStore?.resetForAccountSwitch()
        appState?.lastTranscription = ""
        appState?.lastTranscriptionRecordID = nil
    }

    private func ensurePreCloudBackupsAsync() async {
        guard !didEnsurePreCloudBackupsThisSession else { return }
        didEnsurePreCloudBackupsThisSession = true
        guard let dir = appSupportDirectory else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            ioQueue.async {
                Self.createPreCloudBackups(in: dir)
                continuation.resume()
            }
        }
    }

    nonisolated private static func createPreCloudBackups(in dir: URL) {
        let fm = FileManager.default
        let privateDir = Self.privateSyncDirectory(in: dir)
        for filename in ["vocabulary.json", "history.json", "correction-prompts.json"] {
            let backupName = "\(filename).pre-cloud-sync.bak"
            let source = dir.appendingPathComponent(filename)
            let legacyBackup = dir.appendingPathComponent(backupName)
            let backup = privateDir.appendingPathComponent(backupName)

            if fm.fileExists(atPath: legacyBackup.path), !fm.fileExists(atPath: backup.path) {
                do {
                    let data = try Data(contentsOf: legacyBackup)
                    try Self.writePrivateFile(data, to: backup)
                    try fm.removeItem(at: legacyBackup)
                } catch {
                    StoreLog.shared.log("CloudSyncManager: falha ao migrar backup \(backupName): \(error)")
                }
                continue
            }

            if fm.fileExists(atPath: source.path), !fm.fileExists(atPath: backup.path) {
                do {
                    let data = try Data(contentsOf: source)
                    try Self.writePrivateFile(data, to: backup)
                } catch {
                    StoreLog.shared.log("CloudSyncManager: falha ao criar backup privado \(backupName): \(error)")
                }
            }
        }
    }

    private func cleanupOldPreCloudBackupsAsync(
        olderThan maxAge: TimeInterval = CloudSyncManager.defaultPreCloudBackupRetention,
        referenceDate: Date = Date()
    ) {
        guard let dir = appSupportDirectory else { return }
        ioQueue.async {
            _ = Self.cleanupOldPreCloudBackups(in: dir, olderThan: maxAge, referenceDate: referenceDate)
        }
    }

    /// Remove backups `.pre-cloud-sync.bak` mais antigos que `maxAge` (tanto no diretório
    /// privado `0o700` quanto no diretório legado de `appSupportDirectory`).
    @discardableResult
    func cleanupOldPreCloudBackups(
        olderThan maxAge: TimeInterval = CloudSyncManager.defaultPreCloudBackupRetention,
        referenceDate: Date = Date()
    ) -> Int {
        guard let dir = appSupportDirectory else { return 0 }
        return Self.cleanupOldPreCloudBackups(in: dir, olderThan: maxAge, referenceDate: referenceDate)
    }

    @discardableResult
    nonisolated private static func cleanupOldPreCloudBackups(
        in dir: URL,
        olderThan maxAge: TimeInterval,
        referenceDate: Date
    ) -> Int {
        let fm = FileManager.default
        let cutoff = referenceDate.addingTimeInterval(-max(0, maxAge))
        let searchDirs = [
            Self.privateSyncDirectory(in: dir),
            dir,
        ]
        var removed = 0
        for searchDir in searchDirs {
            guard let items = try? fm.contentsOfDirectory(
                at: searchDir,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for url in items where url.lastPathComponent.hasSuffix(".pre-cloud-sync.bak") {
                let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                if let modified, modified < cutoff {
                    do {
                        try fm.removeItem(at: url)
                        removed += 1
                    } catch {
                        StoreLog.shared.log("CloudSyncManager: falha ao remover backup antigo \(url.lastPathComponent): \(error)")
                    }
                }
            }
        }
        return removed
    }

    // MARK: - Manifesto de estado sincronizado (dirty tracking)

    private func seedUpgradeBaselineManifestIfNeeded(userId: String, legacySince: Date) {
        guard !hasLocalMutationInSession else { return }
        var manifest = syncedManifest ?? SyncedRecordsManifest(userId: userId)
        for dto in vocabularyStore?.syncableRecords(since: nil) ?? [] {
            if let updated = CloudISO8601.parse(dto.updatedAt), updated < legacySince {
                manifest.vocabulary[dto.id] = Self.recordDigest(dto)
            }
        }
        for dto in transcriptionStore?.syncableRecords(since: nil) ?? [] {
            if let updated = CloudISO8601.parse(dto.updatedAt), updated < legacySince {
                manifest.transcriptions[dto.id] = Self.recordDigest(dto)
            }
        }
        for dto in promptStore?.syncablePrompts(since: nil) ?? [] {
            if let updated = CloudISO8601.parse(dto.updatedAt), updated < legacySince {
                manifest.prompts[dto.id] = Self.recordDigest(dto)
            }
        }
        syncedManifest = manifest
    }

    private func recordPulledParityInManifestAsync(
        userId: String,
        pulledVocab: [MacCloudVocabularyDTO],
        pulledTranscriptions: [MacCloudTranscriptionDTO],
        pulledPrompts: [MacCloudPromptDTO]
    ) async {
        guard !pulledVocab.isEmpty || !pulledTranscriptions.isEmpty || !pulledPrompts.isEmpty else {
            if syncedManifest == nil {
                syncedManifest = SyncedRecordsManifest(userId: userId)
            }
            return
        }
        let manifestSnapshot = syncedManifest ?? SyncedRecordsManifest(userId: userId)
        let localVocab = pulledVocab.isEmpty ? [] : (vocabularyStore?.syncableRecords(since: nil) ?? [])
        let localTrans = pulledTranscriptions.isEmpty ? [] : (transcriptionStore?.syncableRecords(since: nil) ?? [])
        let localPrompts = pulledPrompts.isEmpty ? [] : (promptStore?.syncablePrompts(since: nil) ?? [])

        let updatedManifest = await Task.detached(priority: .utility) {
            var manifest = manifestSnapshot
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]

            if !pulledVocab.isEmpty {
                let localByID = Dictionary(localVocab.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                for remote in pulledVocab {
                    if let local = localByID[remote.id], Self.vocabularyMatchesRemote(local: local, remote: remote) {
                        manifest.vocabulary[remote.id] = Self.recordDigest(local, using: encoder)
                    }
                }
            }

            if !pulledTranscriptions.isEmpty {
                let localByID = Dictionary(localTrans.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                for remote in pulledTranscriptions {
                    if let local = localByID[remote.id], Self.transcriptionMatchesRemote(local: local, remote: remote) {
                        manifest.transcriptions[remote.id] = Self.recordDigest(local, using: encoder)
                    }
                }
            }

            if !pulledPrompts.isEmpty {
                let localByID = Dictionary(localPrompts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                for remote in pulledPrompts {
                    if let local = localByID[remote.id], Self.promptMatchesRemote(local: local, remote: remote) {
                        manifest.prompts[remote.id] = Self.recordDigest(local, using: encoder)
                    }
                }
            }

            return manifest
        }.value

        syncedManifest = updatedManifest
    }

    private func pruneManifest(_ manifest: inout SyncedRecordsManifest) {
        let validVocabIDs = Set((vocabularyStore?.syncableRecords(since: nil) ?? []).map(\.id))
        manifest.vocabulary = manifest.vocabulary.filter { validVocabIDs.contains($0.key) }

        let validTransIDs = Set((transcriptionStore?.syncableRecords(since: nil) ?? []).map(\.id))
        manifest.transcriptions = manifest.transcriptions.filter { validTransIDs.contains($0.key) }

        let validPromptIDs = Set((promptStore?.syncablePrompts(since: nil) ?? []).map(\.id))
        manifest.prompts = manifest.prompts.filter { validPromptIDs.contains($0.key) }
    }

    nonisolated static func vocabularyMatchesRemote(local: MacCloudVocabularyDTO, remote: MacCloudVocabularyDTO) -> Bool {
        let localWeight = local.weight ?? 10.0
        let remoteWeight = remote.weight ?? 10.0
        return local.term == remote.term
            && Set(local.aliases) == Set(remote.aliases)
            && abs(localWeight - remoteWeight) < 0.001
            && local.isEnabled == remote.isEnabled
            && (local.context ?? "global") == (remote.context ?? "global")
            && (local.deletedAt != nil) == (remote.deletedAt != nil)
    }

    nonisolated static func transcriptionMatchesRemote(local: MacCloudTranscriptionDTO, remote: MacCloudTranscriptionDTO) -> Bool {
        let normalizeApp: (String?) -> String? = { value in
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }
        let durationMatches: Bool
        switch (local.durationSeconds, remote.durationSeconds) {
        case (nil, nil): durationMatches = true
        case (let lhs?, let rhs?): durationMatches = abs(lhs - rhs) < 0.001
        default: durationMatches = false
        }
        return local.text == remote.text
            && local.modelName == remote.modelName
            && normalizeApp(local.targetAppName) == normalizeApp(remote.targetAppName)
            && durationMatches
            && local.speakerNames == remote.speakerNames
            && (local.deletedAt != nil) == (remote.deletedAt != nil)
    }

    nonisolated private static func promptMatchesRemote(local: MacCloudPromptDTO, remote: MacCloudPromptDTO) -> Bool {
        local.name == remote.name
            && local.systemPrompt == remote.systemPrompt
            && local.isActive == remote.isActive
            && (local.deletedAt != nil) == (remote.deletedAt != nil)
    }

    nonisolated private static func recordDigest<T: Encodable>(_ value: T, using encoder: JSONEncoder) -> String {
        guard let data = try? encoder.encode(value) else { return "" }
        let hash = SHA256.hash(data: data)
        return hash.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func recordDigest<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return recordDigest(value, using: encoder)
    }

    private var manifestFileURL: URL? {
        appSupportDirectory?.appendingPathComponent(Self.manifestFileName)
    }

    private func loadSyncedManifest() {
        if let fileURL = manifestFileURL,
           let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(SyncedRecordsManifest.self, from: data) {
            syncedManifest = decoded
            manifestLoadedFromPersistence = true
            return
        }
        if let data = userDefaults.data(forKey: Self.manifestDefaultsKey),
           let decoded = try? JSONDecoder().decode(SyncedRecordsManifest.self, from: data) {
            syncedManifest = decoded
            manifestLoadedFromPersistence = true
        }
    }

    private func saveSyncedManifestAsync(_ manifest: SyncedRecordsManifest) async {
        guard let fileURL = manifestFileURL else {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if let data = try? encoder.encode(manifest) {
                userDefaults.set(data, forKey: Self.manifestDefaultsKey)
            }
            return
        }
        let writeHook = onBeforeManifestDiskWrite
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            ioQueue.async {
                Self.writeSyncedManifest(manifest, to: fileURL, beforeWrite: writeHook)
                continuation.resume()
            }
        }
    }

    private func saveSyncedManifest(_ manifest: SyncedRecordsManifest) {
        guard let fileURL = manifestFileURL else {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if let data = try? encoder.encode(manifest) {
                userDefaults.set(data, forKey: Self.manifestDefaultsKey)
            }
            return
        }
        let writeHook = onBeforeManifestDiskWrite
        ioQueue.async {
            Self.writeSyncedManifest(manifest, to: fileURL, beforeWrite: writeHook)
        }
    }

    nonisolated private static func writeSyncedManifest(
        _ manifest: SyncedRecordsManifest,
        to fileURL: URL,
        beforeWrite: (@Sendable () -> Void)?
    ) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(manifest) else { return }
        beforeWrite?()
        do {
            try Self.writePrivateFile(data, to: fileURL, enforceDirectoryPermissions: false)
        } catch {
            StoreLog.shared.log("CloudSyncManager: falha ao gravar manifesto \(fileURL.lastPathComponent): \(error)")
        }
    }

    private func resetSyncedManifest(for userId: String) {
        let fresh = SyncedRecordsManifest(userId: userId)
        syncedManifest = fresh
        manifestLoadedFromPersistence = true
        saveSyncedManifest(fresh)
    }

    private func clearSyncedManifestPersistence() {
        syncedManifest = nil
        manifestLoadedFromPersistence = false
        if let fileURL = manifestFileURL {
            ioQueue.async {
                try? FileManager.default.removeItem(at: fileURL)
            }
        }
        userDefaults.removeObject(forKey: Self.manifestDefaultsKey)
    }

    // MARK: - Preferências sincronizáveis

    private func currentPreferencesValues() -> [String: MacCloudPreferenceValue] {
        var values: [String: MacCloudPreferenceValue] = [:]
        if let pasteMode = userDefaults.string(forKey: "pasteMode") {
            values["pasteMode"] = .string(pasteMode)
        }
        if userDefaults.object(forKey: "playRecordingSounds") != nil {
            values["playRecordingSounds"] = .bool(userDefaults.bool(forKey: "playRecordingSounds"))
        }
        if userDefaults.object(forKey: "showOverlayLatency") != nil {
            values["showOverlayLatency"] = .bool(userDefaults.bool(forKey: "showOverlayLatency"))
        }
        if userDefaults.object(forKey: TrayLivePreview.enabledDefaultsKey) != nil {
            values[TrayLivePreview.enabledDefaultsKey] = .bool(userDefaults.bool(forKey: TrayLivePreview.enabledDefaultsKey))
        }
        if userDefaults.object(forKey: TranscriptionStoreRetention.limitKey) != nil {
            values[TranscriptionStoreRetention.limitKey] = .int(userDefaults.integer(forKey: TranscriptionStoreRetention.limitKey))
        }
        return values
    }

    func buildPreferencesDTO(now: Date = Date()) -> MacCloudPreferencesDTO {
        MacCloudPreferencesDTO(values: currentPreferencesValues(), updatedAt: CloudISO8601.string(from: now))
    }

    func applySyncablePreferences(_ values: [String: MacCloudPreferenceValue]) {
        isApplyingRemotePreferences = true
        defer {
            lastObservedPreferencesValues = currentPreferencesValues()
            isApplyingRemotePreferences = false
        }

        if case .string(let v)? = values["pasteMode"] {
            userDefaults.set(v, forKey: "pasteMode")
        }
        if case .bool(let v)? = values["playRecordingSounds"] {
            userDefaults.set(v, forKey: "playRecordingSounds")
        }
        if case .bool(let v)? = values["showOverlayLatency"] {
            userDefaults.set(v, forKey: "showOverlayLatency")
        }
        if case .bool(let v)? = values[TrayLivePreview.enabledDefaultsKey] {
            userDefaults.set(v, forKey: TrayLivePreview.enabledDefaultsKey)
        }
        if case .int(let v)? = values[TranscriptionStoreRetention.limitKey] {
            transcriptionStore?.receiveRemoteRetention(v)
        }
    }
}
