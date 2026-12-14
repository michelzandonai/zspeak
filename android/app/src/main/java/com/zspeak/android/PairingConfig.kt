package com.zspeak.android

import android.content.Context
import android.os.Build
import java.net.URI
import java.net.URLDecoder
import java.net.URLEncoder
import java.nio.charset.StandardCharsets
import java.util.UUID

/** Configuração de conexão do Android com o servidor zspeak do Mac. */
data class PairingConfig(
    val baseUrl: String,
    val token: String,
) {
    val normalizedBaseUrl: String = normalizeBaseUrl(baseUrl)
    val cleanToken: String = token.trim()

    /** Não mostra credenciais, caminho, parâmetros ou fragmento no aviso de transmissão. */
    val audioDestination: String
        get() {
            val uri = runCatching { URI(normalizedBaseUrl) }.getOrNull() ?: return "o servidor pareado"
            val host = uri.host ?: return "o servidor pareado"
            return if (uri.port >= 0) "$host:${uri.port}" else host
        }

    val displayOrigin: String
        get() = normalizedBaseUrl.substringBefore("://") + "://" + audioDestination

    val isValid: Boolean
        get() {
            if (cleanToken.isEmpty()) return false
            val uri = runCatching { URI(normalizedBaseUrl) }.getOrNull() ?: return false
            val scheme = uri.scheme?.lowercase() ?: return false
            if (scheme != "http" && scheme != "https") return false
            return !uri.host.isNullOrBlank()
        }

    fun toPairingUri(): String {
        val encodedUrl = URLEncoder.encode(normalizedBaseUrl, StandardCharsets.UTF_8.name())
        val encodedToken = URLEncoder.encode(cleanToken, StandardCharsets.UTF_8.name())
        return "zspeak://pair?url=$encodedUrl&token=$encodedToken"
    }

    companion object {
        fun normalizeBaseUrl(raw: String): String {
            var cleaned = raw.trim()
            while (cleaned.endsWith("/")) {
                cleaned = cleaned.dropLast(1)
            }
            return cleaned
        }

        /** Faz parsing de `zspeak://pair?url=...&token=...`. */
        fun parse(raw: String): PairingConfig? {
            val trimmed = raw.trim()
            if (trimmed.isEmpty()) return null
            val uri = runCatching { URI(trimmed) }.getOrNull() ?: return null
            if (!uri.scheme.equals("zspeak", ignoreCase = true)) return null
            if (!uri.host.equals("pair", ignoreCase = true)) return null

            val query = uri.rawQuery ?: return null
            val params = mutableMapOf<String, String>()
            for (pair in query.split("&")) {
                val idx = pair.indexOf('=')
                if (idx <= 0) continue
                val key = URLDecoder.decode(pair.substring(0, idx), StandardCharsets.UTF_8.name())
                val value = URLDecoder.decode(pair.substring(idx + 1), StandardCharsets.UTF_8.name())
                params[key] = value
            }

            val url = params["url"] ?: return null
            val token = params["token"] ?: return null
            val config = PairingConfig(baseUrl = normalizeBaseUrl(url), token = token.trim())
            return if (config.isValid) config else null
        }
    }
}

/** Persistência local de pareamento (token cifrado via Android Keystore) e preferências compartilhadas entre App e Teclado. */
class PairingStore internal constructor(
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
        if (!kv.getBoolean(KEY_MIGRATED_MANUAL_RECORD, false)) {
            kv.putBoolean(KEY_AUTO_RECORD_ON_OPEN, DEFAULT_AUTO_RECORD_ON_OPEN)
            kv.putBoolean(KEY_MIGRATED_MANUAL_RECORD, true)
        }
        // Migra imediatamente eventual token legado em texto puro para AES-256-GCM.
        if (kv.contains(KEY_TOKEN_LEGACY)) {
            tokenSecret.read()
        }
    }

    fun load(): PairingConfig? {
        val url = kv.getString(KEY_BASE_URL, null) ?: return null
        val token = tokenSecret.read() ?: return null
        val config = PairingConfig(url, token)
        return if (config.isValid) config else null
    }

    fun save(config: PairingConfig) {
        kv.putString(KEY_BASE_URL, config.normalizedBaseUrl)
        tokenSecret.save(config.cleanToken)
    }

    fun clear() {
        kv.remove(KEY_BASE_URL)
        tokenSecret.clear()
    }

    var autoRecordOnOpen: Boolean
        get() = kv.getBoolean(KEY_AUTO_RECORD_ON_OPEN, DEFAULT_AUTO_RECORD_ON_OPEN)
        set(value) = kv.putBoolean(KEY_AUTO_RECORD_ON_OPEN, value)

    var autoSwitchBack: Boolean
        get() = kv.getBoolean(KEY_AUTO_SWITCH_BACK, false)
        set(value) = kv.putBoolean(KEY_AUTO_SWITCH_BACK, value)

    var hapticEnabled: Boolean
        get() = kv.getBoolean(KEY_HAPTIC_ENABLED, true)
        set(value) = kv.putBoolean(KEY_HAPTIC_ENABLED, value)

    var overlaySnapRight: Boolean
        get() = kv.getBoolean(KEY_OVERLAY_SNAP_RIGHT, true)
        set(value) = kv.putBoolean(KEY_OVERLAY_SNAP_RIGHT, value)

    var overlayYRatio: Float
        get() = kv.getFloat(KEY_OVERLAY_Y_RATIO, 0.38f).coerceIn(0.08f, 0.85f)
        set(value) = kv.putFloat(KEY_OVERLAY_Y_RATIO, value.coerceIn(0.08f, 0.85f))

    val deviceId: String
        get() {
            val existing = kv.getString(KEY_DEVICE_ID, null)
            if (!existing.isNullOrBlank()) return existing
            val created = UUID.randomUUID().toString()
            kv.putString(KEY_DEVICE_ID, created)
            return created
        }

    val deviceName: String
        get() {
            val manufacturer = (Build.MANUFACTURER ?: "").trim()
            val model = (Build.MODEL ?: "").trim()
            return when {
                model.isEmpty() -> "Android"
                manufacturer.isEmpty() -> model
                model.startsWith(manufacturer, ignoreCase = true) -> model
                manufacturer.equals("Google", ignoreCase = true) -> model
                else -> "$manufacturer $model"
            }
        }

    var lastText: String
        get() = kv.getString(KEY_LAST_TEXT, "") ?: ""
        set(value) = kv.putString(KEY_LAST_TEXT, value)

    var lastLatencyMs: Int?
        get() = if (kv.contains(KEY_LAST_LATENCY_MS)) kv.getInt(KEY_LAST_LATENCY_MS, 0) else null
        set(value) {
            if (value == null) {
                kv.remove(KEY_LAST_LATENCY_MS)
            } else {
                kv.putInt(KEY_LAST_LATENCY_MS, value)
            }
        }

    var pendingOtaVersion: String?
        get() = kv.getString(KEY_PENDING_OTA_VERSION, null)
        private set(value) = kv.putString(KEY_PENDING_OTA_VERSION, value)

    var pendingOtaVersionCode: Int
        get() = kv.getInt(KEY_PENDING_OTA_VERSION_CODE, 0)
        private set(value) {
            if (value <= 0) {
                kv.remove(KEY_PENDING_OTA_VERSION_CODE)
            } else {
                kv.putInt(KEY_PENDING_OTA_VERSION_CODE, value)
            }
        }

    fun markPendingOtaInstall(version: String, versionCode: Int) {
        kv.putString(KEY_PENDING_OTA_VERSION, version)
        kv.putInt(KEY_PENDING_OTA_VERSION_CODE, versionCode)
    }

    fun clearPendingOtaInstall() {
        kv.remove(KEY_PENDING_OTA_VERSION)
        kv.remove(KEY_PENDING_OTA_VERSION_CODE)
    }

    fun consumeCompletedOtaInstall(currentVersion: String, currentCode: Int): String? {
        val targetCode = pendingOtaVersionCode
        val targetVer = pendingOtaVersion
        if (targetCode <= 0 && targetVer.isNullOrBlank()) return null

        val effectiveTargetVer = targetVer?.takeIf { it.isNotBlank() } ?: currentVersion
        val stillNeedsUpdate = OtaVersionComparator.isNewer(
            remoteVersion = effectiveTargetVer,
            remoteBuild = targetCode,
            currentVersion = currentVersion,
            currentBuild = currentCode,
        )
        if (stillNeedsUpdate) return null

        clearPendingOtaInstall()
        return currentVersion
    }

    companion object {
        const val DEFAULT_AUTO_RECORD_ON_OPEN = false
        private const val PREFS_NAME = "zspeak_remote_prefs"
        private const val KEY_BASE_URL = "base_url"
        internal const val KEY_TOKEN_LEGACY = "token"
        internal const val KEY_TOKEN_ENCRYPTED = "token_enc"
        private const val KEY_AUTO_RECORD_ON_OPEN = "auto_record_on_open"
        private const val KEY_MIGRATED_MANUAL_RECORD = "migrated_qwerty_manual_record_v99"
        private const val KEY_AUTO_SWITCH_BACK = "auto_switch_back"
        private const val KEY_HAPTIC_ENABLED = "haptic_enabled"
        private const val KEY_OVERLAY_SNAP_RIGHT = "overlay_snap_right"
        private const val KEY_OVERLAY_Y_RATIO = "overlay_y_ratio"
        private const val KEY_DEVICE_ID = "device_id"
        private const val KEY_LAST_TEXT = "last_text"
        private const val KEY_LAST_LATENCY_MS = "last_latency_ms"
        private const val KEY_PENDING_OTA_VERSION = "pending_ota_version"
        private const val KEY_PENDING_OTA_VERSION_CODE = "pending_ota_version_code"
    }
}
