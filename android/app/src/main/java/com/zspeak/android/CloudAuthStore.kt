package com.zspeak.android

import android.content.Context
import org.json.JSONObject

/**
 * Armazenamento seguro da sessão Cloud Sync no Android.
 * O token Bearer é persistido cifrado via Android Keystore (AES-256-GCM) com migração
 * transparente de eventual chave legada; metadados de sync e dirty-flags ficam em SharedPreferences.
 */
class CloudAuthStore internal constructor(
    private val kv: KeyValueStore,
    cipher: SecretCipher,
) {
    private val tokenSecret = EncryptedPreferenceSecret(
        store = kv,
        cipher = cipher,
        encryptedKey = KEY_TOKEN_ENCRYPTED,
        legacyPlaintextKey = KEY_TOKEN_LEGACY,
    )

    constructor(context: Context) : this(
        kv = SharedPreferencesKeyValueStore(
            context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE),
        ),
        cipher = AndroidKeystoreCipher(),
    )

    init {
        if (kv.contains(KEY_TOKEN_LEGACY)) {
            tokenSecret.read()
        }
    }

    var baseUrl: String
        get() {
            val raw = kv.getString(KEY_BASE_URL, null)?.trim().orEmpty()
            return if (raw.isNotEmpty()) PairingConfig.normalizeBaseUrl(raw) else DEFAULT_BASE_URL
        }
        set(value) {
            val cleaned = PairingConfig.normalizeBaseUrl(value)
            kv.putString(KEY_BASE_URL, if (cleaned.isEmpty()) DEFAULT_BASE_URL else cleaned)
        }

    val localOwner: String?
        get() = (currentUser?.id ?: lastSyncedUserId)?.let { "$baseUrl\n$it" }

    val token: String?
        get() = tokenSecret.read()

    var currentUser: CloudUserProfile?
        get() {
            val raw = kv.getString(KEY_USER_PROFILE, null) ?: return null
            return runCatching { CloudUserProfile.fromJson(JSONObject(raw)) }.getOrNull()
        }
        set(value) {
            if (value == null) {
                kv.remove(KEY_USER_PROFILE)
            } else {
                kv.putString(KEY_USER_PROFILE, value.toJson().toString())
            }
        }

    var lastSyncCursor: String?
        get() = kv.getString(KEY_LAST_SYNC_CURSOR, null)?.takeIf { it.isNotBlank() }
        set(value) = kv.putString(KEY_LAST_SYNC_CURSOR, value?.takeIf { it.isNotBlank() })

    var lastSyncAt: String?
        get() = kv.getString(KEY_LAST_SYNC_AT, null)?.takeIf { it.isNotBlank() }
        set(value) = kv.putString(KEY_LAST_SYNC_AT, value?.takeIf { it.isNotBlank() })

    var lastSyncedUserId: String?
        get() = kv.getString(KEY_LAST_SYNCED_USER_ID, null)?.takeIf { it.isNotBlank() }
        set(value) = kv.putString(KEY_LAST_SYNCED_USER_ID, value?.takeIf { it.isNotBlank() })

    /** Indica sessão expirada por HTTP 401 — pede re-login mantendo dados locais intactos. */
    var sessionExpired: Boolean
        get() = kv.getBoolean(KEY_SESSION_EXPIRED, false)
        set(value) = kv.putBoolean(KEY_SESSION_EXPIRED, value)

    val isAuthenticated: Boolean
        get() = currentUser != null && !token.isNullOrBlank() && !sessionExpired

    // MARK: - Dirty-flags locais (independentes de relógio do dispositivo)

    var dirtyHistoryIds: Set<String>
        get() = kv.getStringSet(KEY_DIRTY_HISTORY_IDS)
        private set(value) = kv.putStringSet(KEY_DIRTY_HISTORY_IDS, value)

    var dirtyVocabularyIds: Set<String>
        get() = kv.getStringSet(KEY_DIRTY_VOCAB_IDS)
        private set(value) = kv.putStringSet(KEY_DIRTY_VOCAB_IDS, value)

    var preferencesDirty: Boolean
        get() = kv.getBoolean(KEY_PREFS_DIRTY, false)
        private set(value) = kv.putBoolean(KEY_PREFS_DIRTY, value)

    var preferencesUpdatedAt: String?
        get() = kv.getString(KEY_PREFS_UPDATED_AT, null)?.takeIf { it.isNotBlank() }
        set(value) = kv.putString(KEY_PREFS_UPDATED_AT, value?.takeIf { it.isNotBlank() })

    var cachedCloudPreferencesJson: String?
        get() = kv.getString(KEY_CLOUD_PREFS_CACHE, null)
        set(value) = kv.putString(KEY_CLOUD_PREFS_CACHE, value)

    @Synchronized
    fun markHistoryDirty(id: String) {
        val clean = id.trim().lowercase()
        if (clean.isEmpty()) return
        dirtyHistoryIds = dirtyHistoryIds + clean
    }

    @Synchronized
    fun clearDirtyHistoryIds(sentIds: Collection<String>) {
        if (sentIds.isEmpty()) return
        val normalized = sentIds.map { it.trim().lowercase() }.toSet()
        dirtyHistoryIds = dirtyHistoryIds - normalized
    }

    @Synchronized
    fun markVocabularyDirty(id: String) {
        val clean = id.trim().lowercase()
        if (clean.isEmpty()) return
        dirtyVocabularyIds = dirtyVocabularyIds + clean
    }

    @Synchronized
    fun clearDirtyVocabularyIds(sentIds: Collection<String>) {
        if (sentIds.isEmpty()) return
        val normalized = sentIds.map { it.trim().lowercase() }.toSet()
        dirtyVocabularyIds = dirtyVocabularyIds - normalized
    }

    @Synchronized
    fun markPreferencesDirty(updatedAtIso: String = CloudIsoTime.nowIso()) {
        preferencesDirty = true
        preferencesUpdatedAt = updatedAtIso
    }

    @Synchronized
    fun clearPreferencesDirty() {
        preferencesDirty = false
    }

    fun saveAuthSession(token: String, user: CloudUserProfile) {
        tokenSecret.save(token)
        currentUser = user
        sessionExpired = false
    }

    /**
     * Chamado em HTTP 401: invalida apenas o token local e sinaliza re-login obrigatório,
     * preservando perfil, histórico, vocabulário e dirty-flags locais.
     */
    fun markSessionExpired() {
        tokenSecret.clear()
        sessionExpired = true
    }

    /**
     * Chamado no logout explícito: encerra sessão e cursores de sync sem apagar histórico
     * nem vocabulário local do dispositivo. Mantém `lastSyncedUserId` para detectar troca
     * de conta no próximo login e impedir vazamento multi-tenant entre usuários diferentes.
     */
    fun clearSessionPreservingLocalData() {
        lastSyncedUserId = currentUser?.id ?: lastSyncedUserId
        tokenSecret.clear()
        currentUser = null
        sessionExpired = false
        lastSyncCursor = null
        lastSyncAt = null
    }

    /**
     * Limpa cursores, dirty-flags e cache de preferências ao detectar troca para outra conta.
     */
    @Synchronized
    fun resetForAccountSwitch() {
        lastSyncCursor = null
        lastSyncAt = null
        dirtyHistoryIds = emptySet()
        dirtyVocabularyIds = emptySet()
        preferencesDirty = false
        preferencesUpdatedAt = null
        cachedCloudPreferencesJson = null
    }

    companion object {
        // O teclado e o aplicativo acessam os mesmos arquivos e preferências.
        internal val localDataLock = Any()
        const val DEFAULT_BASE_URL = "https://zspeak.barberon.zandonais.com:8444"
        private const val PREFS_NAME = "zspeak_cloud_auth_prefs"
        private const val KEY_BASE_URL = "cloud_base_url"
        internal const val KEY_TOKEN_LEGACY = "cloud_auth_token"
        internal const val KEY_TOKEN_ENCRYPTED = "cloud_auth_token_enc"
        private const val KEY_USER_PROFILE = "cloud_user_profile"
        private const val KEY_LAST_SYNC_CURSOR = "cloud_last_sync_cursor"
        private const val KEY_LAST_SYNC_AT = "cloud_last_sync_at"
        private const val KEY_LAST_SYNCED_USER_ID = "cloud_last_synced_user_id"
        private const val KEY_SESSION_EXPIRED = "cloud_session_expired"
        private const val KEY_DIRTY_HISTORY_IDS = "cloud_dirty_history_ids"
        private const val KEY_DIRTY_VOCAB_IDS = "cloud_dirty_vocab_ids"
        private const val KEY_PREFS_DIRTY = "cloud_prefs_dirty"
        private const val KEY_PREFS_UPDATED_AT = "cloud_prefs_updated_at"
        private const val KEY_CLOUD_PREFS_CACHE = "cloud_prefs_cache"
    }
}
