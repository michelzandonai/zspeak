package com.zspeak.android

import org.json.JSONObject

/** Resultado resumido de um ciclo de sincronização Cloud Sync. */
data class CloudSyncOutcome(
    val ok: Boolean,
    val pulledVocabulary: Int = 0,
    val pulledTranscriptions: Int = 0,
    val pushedVocabulary: Int = 0,
    val pushedTranscriptions: Int = 0,
    val pushedPreferences: Boolean = false,
    val pagesFetched: Int = 0,
    val sessionExpired: Boolean = false,
    val errorMessage: String? = null,
)

/**
 * Orquestrador completo do Cloud Sync no Android:
 * - Login / Cadastro (com `inviteCode` opcional) / Logout sem perda de dados locais
 * - Alteração de senha tratando `400/422` sem derrubar sessão
 * - Pull paginado com cursor `nextCursor` (`server_synced_at`) e `hasMore`
 * - Push guiado por dirty-flags locais (imune a clock skew e edições offline) + `pendingResync`
 * - HTTP 401 marca sessão expirada e pede re-login preservando 100% dos dados locais
 * - Checagem OTA priorizando `/api/ota/latest` com fallback para `/v1/ota/latest`
 */
class CloudSyncManager(
    val authStore: CloudAuthStore,
    private val pairingStore: PairingStore,
    private val historyStore: TranscriptionHistoryStore,
    private val vocabularyStore: AndroidVocabularyStore,
    private val cloudClient: CloudSyncClientApi = CloudSyncClient(),
    private val remoteApiClient: ZSpeakApiClient = ZSpeakApiClient(),
    private val appVersionProvider: () -> String = { "1.0.103" },
    private val deviceNameProvider: () -> String = { pairingStore.deviceName },
) {
    private val syncLock = Any()
    @Volatile
    private var isSyncing = false
    @Volatile
    private var pendingResync = false
    @Volatile
    private var suppressPreferenceDirty = false

    val isAuthenticated: Boolean
        get() = authStore.isAuthenticated

    val isSessionExpired: Boolean
        get() = authStore.sessionExpired

    val currentUser: CloudUserProfile?
        get() = authStore.currentUser

    val lastSyncAt: String?
        get() = authStore.lastSyncAt

    fun register(
        baseUrl: String,
        name: String,
        email: String,
        password: String,
        inviteCode: String? = null,
    ): CloudSyncOutcome {
        authStore.baseUrl = baseUrl
        val res = cloudClient.register(
            baseUrl = authStore.baseUrl,
            name = name,
            email = email,
            password = password,
            inviteCode = inviteCode,
            deviceName = deviceNameProvider(),
            appVersion = appVersionProvider(),
        )
        isolateAccountIfSwitched(res.user.id)
        authStore.saveAuthSession(res.token, res.user)
        // Inclui preferências atuais no primeiro sync após cadastro.
        authStore.markPreferencesDirty()
        return syncNow(userInitiated = true)
    }

    fun login(
        baseUrl: String,
        email: String,
        password: String,
    ): CloudSyncOutcome {
        authStore.baseUrl = baseUrl
        val res = cloudClient.login(
            baseUrl = authStore.baseUrl,
            email = email,
            password = password,
            deviceName = deviceNameProvider(),
            appVersion = appVersionProvider(),
        )
        isolateAccountIfSwitched(res.user.id)
        authStore.saveAuthSession(res.token, res.user)
        return syncNow(userInitiated = true)
    }

    /**
     * Garante isolamento multi-tenant: se o usuário autenticado mudou em relação ao último
     * sincronizado neste aparelho (mesmo após logout prévio), limpa stores locais e dirty-flags
     * antes do pull da nova conta. Re-login na mesma conta ou expiração 401 preserva tudo.
     */
    private fun isolateAccountIfSwitched(newUserId: String) {
        val previousUserId = authStore.lastSyncedUserId
        if (previousUserId != null && previousUserId != newUserId) {
            historyStore.clearAll()
            vocabularyStore.clearAll()
            authStore.resetForAccountSwitch()
            pairingStore.lastText = ""
            pairingStore.lastLatencyMs = null
        }
    }

    /**
     * Encerra a sessão na nuvem sem apagar histórico, vocabulário nem preferências locais.
     */
    fun logout() {
        val token = authStore.token
        val baseUrl = authStore.baseUrl
        if (!token.isNullOrBlank()) {
            runCatching { cloudClient.logout(baseUrl, token) }
        }
        authStore.clearSessionPreservingLocalData()
    }

    /**
     * Altera a senha mantendo a sessão intacta em caso de `400/422` (senha atual errada ou nova senha fraca).
     * Apenas HTTP `401` real marca a sessão como expirada (também sem apagar dados locais).
     */
    fun changePassword(
        currentPassword: String,
        newPassword: String,
        revokeOtherSessions: Boolean = false,
    ) {
        val token = authStore.token
        if (token.isNullOrBlank()) {
            authStore.markSessionExpired()
            throw CloudApiException.Unauthenticated()
        }
        try {
            cloudClient.changePassword(
                baseUrl = authStore.baseUrl,
                token = token,
                currentPassword = currentPassword,
                newPassword = newPassword,
                revokeOtherSessions = revokeOtherSessions,
            )
        } catch (e: CloudApiException.Unauthenticated) {
            authStore.markSessionExpired()
            throw e
        }
    }

    fun recordLocalTranscription(
        id: String,
        text: String,
        durationSeconds: Double? = null,
        processingMs: Int? = null,
        sourceApp: String? = "Android",
    ): String {
        val savedId = historyStore.append(
            id = id,
            text = text,
            durationSeconds = durationSeconds,
            processingMs = processingMs,
            sourceApp = sourceApp,
            deviceName = deviceNameProvider(),
            devicePlatform = "android",
        )
        if (savedId.isNotEmpty()) {
            authStore.markHistoryDirty(savedId)
        }
        return savedId
    }

    fun addOrMergeVocabulary(
        term: String,
        aliases: List<String> = emptyList(),
        context: String = "global",
    ): CloudVocabularyItem? {
        val saved = vocabularyStore.addOrMerge(term = term, aliases = aliases, context = context)
        if (saved != null) {
            authStore.markVocabularyDirty(saved.id)
        }
        return saved
    }

    fun deleteVocabulary(id: String): Boolean {
        val tombstoned = vocabularyStore.deleteById(id) ?: return false
        authStore.markVocabularyDirty(tombstoned.id)
        return true
    }

    fun notifyPreferencesChanged() {
        if (suppressPreferenceDirty) return
        authStore.markPreferencesDirty()
    }

    /**
     * Executa sync bidirecional completo (pull paginado -> merge -> push de dirty-flags).
     * Se chamado durante um sync em andamento, agenda `pendingResync` para rodar imediatamente ao concluir.
     */
    fun syncNow(userInitiated: Boolean = false, pageLimit: Int = DEFAULT_PAGE_LIMIT): CloudSyncOutcome {
        synchronized(syncLock) {
            if (isSyncing) {
                pendingResync = true
                return CloudSyncOutcome(ok = true)
            }
            isSyncing = true
        }

        var lastOutcome = CloudSyncOutcome(ok = true)
        try {
            while (true) {
                pendingResync = false
                lastOutcome = runSingleSyncCycle(pageLimit = pageLimit)
                val shouldRepeat = synchronized(syncLock) {
                    if (pendingResync && lastOutcome.ok && !lastOutcome.sessionExpired) {
                        true
                    } else {
                        isSyncing = false
                        false
                    }
                }
                if (!shouldRepeat) break
            }
        } catch (e: Throwable) {
            synchronized(syncLock) {
                isSyncing = false
                pendingResync = false
            }
            throw e
        }
        return lastOutcome
    }

    private fun runSingleSyncCycle(pageLimit: Int): CloudSyncOutcome {
        val user = authStore.currentUser
        val token = authStore.token
        if (user == null || token.isNullOrBlank()) {
            return CloudSyncOutcome(
                ok = false,
                sessionExpired = authStore.sessionExpired,
                errorMessage = if (authStore.sessionExpired) {
                    "Sessão expirada. Entre novamente para sincronizar."
                } else {
                    "Conta não conectada."
                },
            )
        }

        val baseUrl = authStore.baseUrl
        isolateAccountIfSwitched(user.id)
        val isInitialPull = authStore.lastSyncedUserId != user.id || authStore.lastSyncCursor.isNullOrBlank()
        var currentCursor: String? = if (isInitialPull) null else authStore.lastSyncCursor
        var totalPulledVocab = 0
        var totalPulledTrans = 0
        var pagesFetched = 0
        var latestServerTime: String? = null
        var latestPreferences: CloudPreferencesPayload? = null

        try {
            // 1) Pull paginado completo consumindo `nextCursor` enquanto `hasMore == true`.
            while (pagesFetched < MAX_PULL_PAGES) {
                val pull = cloudClient.pullSync(
                    baseUrl = baseUrl,
                    token = token,
                    cursor = currentCursor,
                    since = null,
                    limit = pageLimit,
                )
                pagesFetched += 1
                latestServerTime = pull.serverTime

                if (pull.vocabulary.isNotEmpty()) {
                    val mergedLocalDirtyIds = vocabularyStore.applyRemoteDelta(pull.vocabulary)
                    for (dirtyId in mergedLocalDirtyIds) {
                        authStore.markVocabularyDirty(dirtyId)
                    }
                    totalPulledVocab += pull.vocabulary.size
                }
                if (pull.transcriptions.isNotEmpty()) {
                    historyStore.applyRemoteItems(pull.transcriptions)
                    totalPulledTrans += pull.transcriptions.size
                }
                if (pull.preferences != null) {
                    latestPreferences = pull.preferences
                }

                val next = pull.nextCursor?.takeIf { it.isNotBlank() }
                val advancedCursor = next ?: pull.serverTime
                if (!pull.hasMore) {
                    currentCursor = advancedCursor
                    break
                }
                // Evita loop infinito caso o servidor devolva hasMore=true com o mesmo cursor.
                if (next == null || next == currentCursor) {
                    currentCursor = advancedCursor
                    break
                }
                currentCursor = next
            }

            if (latestPreferences != null) {
                applyRemotePreferences(latestPreferences)
            }

            // 2) Push guiado por dirty-flags locais (ou carga inicial completa no primeiro sync).
            val dirtyVocabSnapshot = authStore.dirtyVocabularyIds
            val dirtyHistorySnapshot = authStore.dirtyHistoryIds
            val prefsDirtySnapshot = authStore.preferencesDirty

            val vocabToPush = if (isInitialPull) {
                vocabularyStore.syncableRecords(dirtyIds = null)
            } else if (dirtyVocabSnapshot.isNotEmpty()) {
                vocabularyStore.syncableRecords(dirtyIds = dirtyVocabSnapshot)
            } else {
                emptyList()
            }

            val historyToPush = if (isInitialPull) {
                historyStore.syncableItems(dirtyIds = null)
            } else if (dirtyHistorySnapshot.isNotEmpty()) {
                historyStore.syncableItems(dirtyIds = dirtyHistorySnapshot)
            } else {
                emptyList()
            }

            val prefsToPush = if (prefsDirtySnapshot) {
                buildLocalPreferencesPayload()
            } else {
                null
            }

            var pushedVocab = 0
            var pushedTrans = 0
            var pushedPrefs = false

            if (vocabToPush.isNotEmpty() || historyToPush.isNotEmpty() || prefsToPush != null) {
                val pushRes = cloudClient.pushSync(
                    baseUrl = baseUrl,
                    token = token,
                    payload = CloudSyncPushRequest(
                        vocabulary = vocabToPush,
                        transcriptions = historyToPush,
                        preferences = prefsToPush,
                    ),
                )
                if (pushRes.rekeyedVocabularyIds.isNotEmpty()) {
                    vocabularyStore.applyRemoteDelta(
                        remoteItems = emptyList(),
                        rekeyedIds = pushRes.rekeyedVocabularyIds,
                    )
                }
                if (vocabToPush.isNotEmpty()) {
                    authStore.clearDirtyVocabularyIds(vocabToPush.map { it.id })
                    pushedVocab = vocabToPush.size
                }
                if (historyToPush.isNotEmpty()) {
                    authStore.clearDirtyHistoryIds(historyToPush.map { it.id })
                    pushedTrans = historyToPush.size
                }
                if (prefsToPush != null) {
                    authStore.clearPreferencesDirty()
                    pushedPrefs = true
                }
                if (latestServerTime.isNullOrBlank()) {
                    latestServerTime = pushRes.serverTime
                }
            }

            // Salva watermark retornado pelo pull (`nextCursor` com fallback `serverTime`),
            // evitando pular registros de outros aparelhos inseridos entre o pull e o push.
            authStore.lastSyncedUserId = user.id
            if (!currentCursor.isNullOrBlank()) {
                authStore.lastSyncCursor = currentCursor
            }
            authStore.lastSyncAt = latestServerTime ?: CloudIsoTime.nowIso()

            return CloudSyncOutcome(
                ok = true,
                pulledVocabulary = totalPulledVocab,
                pulledTranscriptions = totalPulledTrans,
                pushedVocabulary = pushedVocab,
                pushedTranscriptions = pushedTrans,
                pushedPreferences = pushedPrefs,
                pagesFetched = pagesFetched,
            )
        } catch (e: CloudApiException.Unauthenticated) {
            // CRÍTICO: em 401, NÃO apaga histórico, vocabulário nem preferências locais!
            authStore.markSessionExpired()
            return CloudSyncOutcome(
                ok = false,
                sessionExpired = true,
                errorMessage = e.message,
            )
        } catch (e: Exception) {
            return CloudSyncOutcome(
                ok = false,
                sessionExpired = false,
                errorMessage = e.message ?: "Falha ao sincronizar com a nuvem.",
            )
        }
    }

    /**
     * Consulta OTA priorizando `/api/ota/latest` (conta Cloud) e fazendo fallback para `/v1/ota/latest` (Remote Bridge).
     */
    fun fetchLatestOtaWithFallback(
        pairingConfig: PairingConfig? = pairingStore.load(),
        deviceId: String = pairingStore.deviceId,
        deviceName: String = deviceNameProvider(),
    ): OtaReleaseInfo? {
        val cloudToken = authStore.token
        if (!cloudToken.isNullOrBlank() && !authStore.sessionExpired) {
            val cloudRelease = try {
                cloudClient.fetchLatestOta(authStore.baseUrl, cloudToken)
            } catch (_: CloudApiException.Unauthenticated) {
                authStore.markSessionExpired()
                null
            } catch (_: Exception) {
                null
            }
            if (cloudRelease != null) {
                return cloudRelease
            }
        }
        val config = pairingConfig ?: return null
        return remoteApiClient.fetchLatestOta(
            config = config,
            deviceId = deviceId,
            deviceName = deviceName,
        )
    }

    private fun buildLocalPreferencesPayload(): CloudPreferencesPayload {
        val merged = linkedMapOf<String, Any>()
        val cachedRaw = authStore.cachedCloudPreferencesJson
        if (!cachedRaw.isNullOrBlank()) {
            runCatching { JSONObject(cachedRaw) }.getOrNull()?.let { obj ->
                val keys = obj.keys()
                while (keys.hasNext()) {
                    val key = keys.next()
                    val value = obj.opt(key)
                    if (value != null && value != JSONObject.NULL) {
                        merged[key] = value
                    }
                }
            }
        }
        merged[PREF_ANDROID_AUTO_RECORD] = pairingStore.autoRecordOnOpen
        merged[PREF_ANDROID_HAPTICS] = pairingStore.hapticEnabled
        merged[PREF_ANDROID_AUTO_SWITCH_BACK] = pairingStore.autoSwitchBack
        authStore.cachedCloudPreferencesJson = JSONObject(merged as Map<*, *>).toString()
        val updatedAt = authStore.preferencesUpdatedAt ?: CloudIsoTime.nowIso()
        return CloudPreferencesPayload(values = merged, updatedAt = updatedAt)
    }

    private fun applyRemotePreferences(remote: CloudPreferencesPayload) {
        val localUpdatedSec = CloudIsoTime.parseEpochSeconds(authStore.preferencesUpdatedAt)
        val remoteUpdatedSec = CloudIsoTime.parseEpochSeconds(remote.updatedAt)
        val localWinsAndroidPrefs = authStore.preferencesDirty &&
            localUpdatedSec != null &&
            remoteUpdatedSec != null &&
            localUpdatedSec > remoteUpdatedSec

        // Preserva todas as chaves não-Android vindas do remoto (ex.: `pasteMode` do Mac/Windows)
        // no cache local, mesmo quando uma edição offline no Android vence LWW para chaves `android.*`.
        val mergedCache = linkedMapOf<String, Any>()
        val existingRaw = authStore.cachedCloudPreferencesJson
        if (!existingRaw.isNullOrBlank()) {
            runCatching { JSONObject(existingRaw) }.getOrNull()?.let { obj ->
                val keys = obj.keys()
                while (keys.hasNext()) {
                    val key = keys.next()
                    val value = obj.opt(key)
                    if (value != null && value != JSONObject.NULL) {
                        mergedCache[key] = value
                    }
                }
            }
        }
        for ((key, value) in remote.values) {
            if (!localWinsAndroidPrefs || !key.startsWith(ANDROID_PREF_PREFIX)) {
                mergedCache[key] = value
            }
        }
        authStore.cachedCloudPreferencesJson = JSONObject(mergedCache as Map<*, *>).toString()

        if (localWinsAndroidPrefs) {
            return
        }

        val values = remote.values
        suppressPreferenceDirty = true
        try {
            (values[PREF_ANDROID_AUTO_RECORD] as? Boolean)?.let { pairingStore.autoRecordOnOpen = it }
            (values[PREF_ANDROID_HAPTICS] as? Boolean)?.let { pairingStore.hapticEnabled = it }
            (values[PREF_ANDROID_AUTO_SWITCH_BACK] as? Boolean)?.let { pairingStore.autoSwitchBack = it }
        } finally {
            suppressPreferenceDirty = false
        }
        authStore.preferencesUpdatedAt = remote.updatedAt
        authStore.clearPreferencesDirty()
    }

    companion object {
        const val DEFAULT_PAGE_LIMIT = 200
        private const val MAX_PULL_PAGES = 50
        private const val ANDROID_PREF_PREFIX = "android."
        internal const val PREF_ANDROID_AUTO_RECORD = "android.autoRecordOnOpen"
        internal const val PREF_ANDROID_HAPTICS = "android.hapticEnabled"
        internal const val PREF_ANDROID_AUTO_SWITCH_BACK = "android.autoSwitchBack"
    }
}
