package com.zspeak.android

import org.json.JSONObject
import java.io.File
import java.util.UUID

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
    private val appVersionProvider: () -> String = { "1.0.108" },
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
        val endpoint = PairingConfig.normalizeBaseUrl(baseUrl).ifEmpty { CloudAuthStore.DEFAULT_BASE_URL }
        val res = cloudClient.register(
            baseUrl = endpoint,
            name = name,
            email = email,
            password = password,
            inviteCode = inviteCode,
            deviceName = deviceNameProvider(),
            appVersion = appVersionProvider(),
        )
        activateSession(endpoint, res)
        // Inclui preferências atuais no primeiro sync após cadastro.
        authStore.markPreferencesDirty()
        return syncNow(userInitiated = true)
    }

    fun login(
        baseUrl: String,
        email: String,
        password: String,
    ): CloudSyncOutcome {
        val endpoint = PairingConfig.normalizeBaseUrl(baseUrl).ifEmpty { CloudAuthStore.DEFAULT_BASE_URL }
        val res = cloudClient.login(
            baseUrl = endpoint,
            email = email,
            password = password,
            deviceName = deviceNameProvider(),
            appVersion = appVersionProvider(),
        )
        activateSession(endpoint, res)
        return syncNow(userInitiated = true)
    }

    private fun pendingFile(owner: String) = File(
        historyStore.directory, "pending-sync-${UUID.nameUUIDFromBytes(owner.toByteArray())}.json",
    )

    /** Só a mesma conta no mesmo servidor pode recuperar alterações ainda sem confirmação. */
    private fun activateSession(endpoint: String, session: CloudAuthResponse) = synchronized(CloudAuthStore.localDataLock) {
        val previous = authStore.localOwner
        val owner = "$endpoint\n${session.user.id}"
        val switching = previous != null && previous != owner
        val saved = pendingFile(owner)
        val restored = if (switching && saved.exists()) {
            CloudSyncPushRequest.fromArchive(JSONObject(saved.readText()))
        } else null
        if (previous != null && switching) {
            val pending = CloudSyncPushRequest(
                vocabulary = vocabularyStore.syncableRecords(authStore.dirtyVocabularyIds),
                transcriptions = historyStore.syncableItems(authStore.dirtyHistoryIds),
                preferences = if (authStore.preferencesDirty) buildLocalPreferencesPayload() else null,
            )
            if (pending.vocabulary.isNotEmpty() || pending.transcriptions.isNotEmpty() || pending.preferences != null) {
                atomicWrite(pendingFile(previous), pending.toJson().toString().toByteArray())
            }
            historyStore.clearAll()
            vocabularyStore.clearAll()
            authStore.resetForAccountSwitch()
            pairingStore.lastText = ""
            pairingStore.lastLatencyMs = null
        }
        authStore.baseUrl = endpoint
        authStore.saveAuthSession(session.token, session.user)
        authStore.lastSyncedUserId = session.user.id
        if (previous == null) {
            PendingAudioRetryStore(historyStore.directory).assignFirstAccount(owner)
        }
        if (restored != null) {
            vocabularyStore.applyRemoteDelta(restored.vocabulary)
            restored.vocabulary.forEach { authStore.markVocabularyDirty(it.id) }
            restored.transcriptions.forEach { authStore.markHistoryDirty(it.id) }
            historyStore.applyRemoteItems(restored.transcriptions)
            restored.preferences?.let {
                applyRemotePreferences(it)
                authStore.markPreferencesDirty(it.updatedAt)
            }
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
        val owner = "$baseUrl\n${user.id}"
        fun requireCurrentSession() {
            check(authStore.localOwner == owner && authStore.token == token) { "A conta mudou durante a sincronização." }
        }
        val isInitialPull = authStore.lastSyncedUserId != user.id || authStore.lastSyncCursor.isNullOrBlank()
        // Não devolve ao servidor o histórico que acabamos de baixar.
        val initialTerms = if (isInitialPull) vocabularyStore.syncableRecords().map { it.id }.toSet() else emptySet()
        val initialTexts = if (isInitialPull) historyStore.syncableItems().map { it.id }.toSet() else emptySet()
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
                synchronized(CloudAuthStore.localDataLock) {
                    requireCurrentSession()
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
                }
                pagesFetched += 1
                latestServerTime = pull.serverTime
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

            val request = synchronized(CloudAuthStore.localDataLock) {
                requireCurrentSession()
                if (latestPreferences != null) {
                    applyRemotePreferences(latestPreferences)
                }
                val terms = authStore.dirtyVocabularyIds + initialTerms
                val texts = authStore.dirtyHistoryIds + initialTexts
                CloudSyncPushRequest(
                    vocabulary = if (terms.isEmpty()) emptyList() else vocabularyStore.syncableRecords(terms),
                    transcriptions = if (texts.isEmpty()) emptyList() else historyStore.syncableItems(texts),
                    preferences = if (authStore.preferencesDirty) buildLocalPreferencesPayload() else null,
                )
            }
            var pushedVocab = 0
            var pushedTrans = 0
            var pushedPrefs = false
            for (batch in request.batches()) {
                requireCurrentSession()
                val response = cloudClient.pushSync(baseUrl, token, batch)
                requireCurrentSession()
                if (!response.ok || response.skippedCrossTenant > 0) {
                    throw CloudApiException.ServerError("O servidor não confirmou todos os itens. As alterações continuam salvas.")
                }
                // Se algo mudou durante a requisição, a edição mais recente continua pendente.
                synchronized(CloudAuthStore.localDataLock) {
                    requireCurrentSession()
                    if (batch.vocabulary.isNotEmpty()) {
                        val sent = batch.vocabulary.associateBy { it.id }
                        val current = vocabularyStore.syncableRecords(sent.keys)
                        authStore.clearDirtyVocabularyIds(current.filter { sent[it.id] == it }.map { it.id })
                        if (response.rekeyedVocabularyIds.isNotEmpty()) {
                            vocabularyStore.applyRemoteDelta(emptyList(), response.rekeyedVocabularyIds)
                            for ((old, canonical) in response.rekeyedVocabularyIds) {
                                if (old in authStore.dirtyVocabularyIds) {
                                    authStore.markVocabularyDirty(canonical)
                                    authStore.clearDirtyVocabularyIds(listOf(old))
                                }
                            }
                        }
                    }
                    if (batch.transcriptions.isNotEmpty()) {
                        val sent = batch.transcriptions.associateBy { it.id }
                        val current = historyStore.syncableItems(sent.keys)
                        authStore.clearDirtyHistoryIds(current.filter { sent[it.id] == it }.map { it.id })
                    }
                    if (batch.preferences != null && authStore.preferencesUpdatedAt == batch.preferences.updatedAt) {
                        authStore.clearPreferencesDirty()
                    }
                }
                pushedVocab += batch.vocabulary.size
                pushedTrans += batch.transcriptions.size
                pushedPrefs = pushedPrefs || batch.preferences != null
                if (latestServerTime.isNullOrBlank()) latestServerTime = response.serverTime
            }
            synchronized(CloudAuthStore.localDataLock) {
                requireCurrentSession()
                pendingFile(owner).delete()

                // Salva watermark retornado pelo pull (`nextCursor` com fallback `serverTime`),
                // evitando pular registros de outros aparelhos inseridos entre o pull e o push.
                authStore.lastSyncedUserId = user.id
                if (!currentCursor.isNullOrBlank()) {
                    authStore.lastSyncCursor = currentCursor
                }
                authStore.lastSyncAt = latestServerTime ?: CloudIsoTime.nowIso()
            }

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
            // Uma resposta atrasada não pode invalidar uma sessão mais recente.
            synchronized(CloudAuthStore.localDataLock) {
                if (authStore.localOwner == owner && authStore.token == token) authStore.markSessionExpired()
            }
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
