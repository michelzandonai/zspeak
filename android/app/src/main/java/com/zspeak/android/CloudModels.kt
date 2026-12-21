package com.zspeak.android

import org.json.JSONArray
import org.json.JSONObject
import java.time.Instant
import java.time.OffsetDateTime
import java.time.format.DateTimeFormatter

/** Helpers de datas ISO-8601 compatíveis com Android API 26+ e JVM 17. */
object CloudIsoTime {
    fun nowIso(): String = DateTimeFormatter.ISO_INSTANT.format(Instant.now())

    fun fromEpochSeconds(epochSeconds: Double): String {
        val millis = (epochSeconds * 1000.0).toLong()
        return DateTimeFormatter.ISO_INSTANT.format(Instant.ofEpochMilli(millis))
    }

    fun parseEpochSeconds(raw: String?): Double? {
        val trimmed = raw?.trim().orEmpty()
        if (trimmed.isEmpty()) return null
        return runCatching {
            Instant.parse(trimmed).toEpochMilli() / 1000.0
        }.recoverCatching {
            OffsetDateTime.parse(trimmed).toInstant().toEpochMilli() / 1000.0
        }.getOrNull()
    }
}

data class CloudUserProfile(
    val id: String,
    val email: String,
    val name: String,
    val entitlements: List<String> = emptyList(),
    val createdAt: String = "",
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("id", id)
        put("email", email)
        put("name", name)
        put("entitlements", JSONArray(entitlements))
        put("createdAt", createdAt)
    }

    companion object {
        fun fromJson(obj: JSONObject?): CloudUserProfile? {
            if (obj == null) return null
            val id = obj.optString("id", "").trim()
            val email = obj.optString("email", "").trim()
            val name = obj.optString("name", "").trim()
            if (id.isEmpty() || email.isEmpty()) return null
            val entArray = obj.optJSONArray("entitlements")
            val entitlements = buildList {
                if (entArray != null) {
                    for (i in 0 until entArray.length()) {
                        val item = entArray.optString(i, "").trim()
                        if (item.isNotEmpty()) add(item)
                    }
                }
            }
            return CloudUserProfile(
                id = id,
                email = email,
                name = name.ifEmpty { email },
                entitlements = entitlements,
                createdAt = obj.optString("createdAt", ""),
            )
        }
    }
}

data class CloudSessionInfo(
    val id: String,
    val deviceName: String?,
    val devicePlatform: String,
    val appVersion: String?,
    val lastSeenAt: String,
    val expiresAt: String,
    val createdAt: String,
    val isCurrent: Boolean = false,
) {
    companion object {
        fun fromJson(obj: JSONObject?): CloudSessionInfo? {
            if (obj == null) return null
            val id = obj.optString("id", "").trim()
            if (id.isEmpty()) return null
            return CloudSessionInfo(
                id = id,
                deviceName = obj.optNullableString("deviceName"),
                devicePlatform = obj.optString("devicePlatform", "android"),
                appVersion = obj.optNullableString("appVersion"),
                lastSeenAt = obj.optString("lastSeenAt", ""),
                expiresAt = obj.optString("expiresAt", ""),
                createdAt = obj.optString("createdAt", ""),
                isCurrent = obj.optBoolean("isCurrent", false),
            )
        }
    }
}

data class CloudAuthResponse(
    val ok: Boolean,
    val token: String,
    val expiresAt: String,
    val user: CloudUserProfile,
    val session: CloudSessionInfo? = null,
)

data class CloudVocabularyItem(
    val id: String,
    val term: String,
    val aliases: List<String> = emptyList(),
    val weight: Double = 10.0,
    val context: String = "global",
    val isEnabled: Boolean = true,
    val createdAt: String? = null,
    val updatedAt: String,
    val deletedAt: String? = null,
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("id", id)
        put("term", term)
        put("aliases", JSONArray(aliases))
        put("weight", weight)
        put("context", context)
        put("isEnabled", isEnabled)
        if (!createdAt.isNullOrBlank()) put("createdAt", createdAt)
        put("updatedAt", updatedAt)
        if (!deletedAt.isNullOrBlank()) {
            put("deletedAt", deletedAt)
        } else {
            put("deletedAt", JSONObject.NULL)
        }
    }

    companion object {
        fun fromJson(obj: JSONObject?): CloudVocabularyItem? {
            if (obj == null) return null
            val id = obj.optString("id", "").trim()
            val term = obj.optString("term", "").trim()
            if (id.isEmpty() || term.isEmpty()) return null
            val aliasesArr = obj.optJSONArray("aliases")
            val aliases = buildList {
                if (aliasesArr != null) {
                    for (i in 0 until aliasesArr.length()) {
                        val a = aliasesArr.optString(i, "").trim()
                        if (a.isNotEmpty()) add(a)
                    }
                }
            }
            return CloudVocabularyItem(
                id = id,
                term = term,
                aliases = aliases,
                weight = if (obj.isNull("weight")) 10.0 else obj.optDouble("weight", 10.0),
                context = obj.optNullableString("context") ?: "global",
                isEnabled = obj.optBoolean("isEnabled", true),
                createdAt = obj.optNullableString("createdAt"),
                updatedAt = obj.optString("updatedAt", CloudIsoTime.nowIso()),
                deletedAt = obj.optNullableString("deletedAt"),
            )
        }
    }
}

data class CloudTranscriptionItem(
    val id: String,
    val sourceRecordId: String? = null,
    val text: String,
    val recordedAt: String,
    val modelName: String = "Parakeet Ultra",
    val durationSeconds: Double? = null,
    val processingMs: Int? = null,
    val targetAppName: String? = null,
    val origin: String = "mobile",
    val deviceName: String? = null,
    val devicePlatform: String? = "android",
    val updatedAt: String,
    val deletedAt: String? = null,
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("id", id)
        if (!sourceRecordId.isNullOrBlank()) put("sourceRecordId", sourceRecordId)
        put("text", text)
        put("recordedAt", recordedAt)
        put("modelName", modelName)
        if (durationSeconds != null) put("durationSeconds", durationSeconds)
        if (processingMs != null) put("processingMs", processingMs)
        if (!targetAppName.isNullOrBlank()) put("targetAppName", targetAppName)
        put("origin", origin)
        if (!deviceName.isNullOrBlank()) put("deviceName", deviceName)
        if (!devicePlatform.isNullOrBlank()) put("devicePlatform", devicePlatform)
        put("updatedAt", updatedAt)
        if (!deletedAt.isNullOrBlank()) {
            put("deletedAt", deletedAt)
        } else {
            put("deletedAt", JSONObject.NULL)
        }
    }

    companion object {
        fun fromJson(obj: JSONObject?): CloudTranscriptionItem? {
            if (obj == null) return null
            val id = obj.optString("id", "").trim()
            val text = obj.optString("text", "")
            val recordedAt = obj.optString("recordedAt", "").trim()
            if (id.isEmpty() || recordedAt.isEmpty()) return null
            return CloudTranscriptionItem(
                id = id,
                sourceRecordId = obj.optNullableString("sourceRecordId"),
                text = text,
                recordedAt = recordedAt,
                modelName = obj.optNullableString("modelName") ?: "Parakeet Ultra",
                durationSeconds = if (obj.isNull("durationSeconds")) null else obj.optDouble("durationSeconds"),
                processingMs = if (obj.isNull("processingMs")) null else obj.optInt("processingMs"),
                targetAppName = obj.optNullableString("targetAppName"),
                origin = obj.optNullableString("origin") ?: "mobile",
                deviceName = obj.optNullableString("deviceName"),
                devicePlatform = obj.optNullableString("devicePlatform"),
                updatedAt = obj.optNullableString("updatedAt") ?: recordedAt,
                deletedAt = obj.optNullableString("deletedAt"),
            )
        }
    }
}

data class CloudPreferencesPayload(
    val values: Map<String, Any>,
    val updatedAt: String,
) {
    fun toJson(): JSONObject = JSONObject().apply {
        val valuesObj = JSONObject()
        for ((k, v) in values) {
            valuesObj.put(k, v)
        }
        put("values", valuesObj)
        put("updatedAt", updatedAt)
    }

    companion object {
        fun fromJson(obj: JSONObject?): CloudPreferencesPayload? {
            if (obj == null) return null
            val valuesObj = obj.optJSONObject("values") ?: return null
            val map = linkedMapOf<String, Any>()
            val keys = valuesObj.keys()
            while (keys.hasNext()) {
                val key = keys.next()
                val raw = valuesObj.opt(key)
                if (raw != null && raw != JSONObject.NULL) {
                    map[key] = raw
                }
            }
            val updatedAt = obj.optString("updatedAt", CloudIsoTime.nowIso())
            return CloudPreferencesPayload(values = map, updatedAt = updatedAt)
        }
    }
}

data class CloudSyncPullResponse(
    val ok: Boolean,
    val serverTime: String,
    val nextCursor: String? = null,
    val hasMore: Boolean = false,
    val vocabulary: List<CloudVocabularyItem> = emptyList(),
    val transcriptions: List<CloudTranscriptionItem> = emptyList(),
    val preferences: CloudPreferencesPayload? = null,
)

data class CloudSyncPushRequest(
    val vocabulary: List<CloudVocabularyItem> = emptyList(),
    val transcriptions: List<CloudTranscriptionItem> = emptyList(),
    val preferences: CloudPreferencesPayload? = null,
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("vocabulary", JSONArray().apply { vocabulary.forEach { put(it.toJson()) } })
        put("transcriptions", JSONArray().apply { transcriptions.forEach { put(it.toJson()) } })
        put("correctionPrompts", JSONArray())
        if (preferences != null) {
            put("preferences", preferences.toJson())
        }
    }

    /** O limite inclui o envelope em UTF-8 e os caps de contagem do servidor. */
    fun batches(
        maxBytes: Int = DEFAULT_MAX_BATCH_BYTES,
        maxTotalItems: Int = DEFAULT_MAX_TOTAL_ITEMS,
        maxVocabularyItems: Int = DEFAULT_MAX_VOCABULARY_ITEMS,
        maxTranscriptionItems: Int = DEFAULT_MAX_TRANSCRIPTION_ITEMS,
        maxPromptItems: Int = DEFAULT_MAX_PROMPT_ITEMS,
    ): List<CloudSyncPushRequest> {
        val batches = mutableListOf<CloudSyncPushRequest>()
        val terms = mutableListOf<CloudVocabularyItem>()
        val texts = mutableListOf<CloudTranscriptionItem>()
        var prefs = preferences
        fun envelope() = CloudSyncPushRequest(preferences = prefs).toJson().toString().toByteArray().size
        var bytes = envelope()
        fun flush() {
            if (terms.isEmpty() && texts.isEmpty() && prefs == null) return
            batches.add(CloudSyncPushRequest(terms.toList(), texts.toList(), prefs))
            terms.clear()
            texts.clear()
            prefs = null
            bytes = envelope()
        }
        fun checkSize(size: Int) {
            if (size > maxBytes) throw CloudApiException.ServerError(
                "Um item excede o limite de sincronização e continua salvo neste aparelho.",
            )
        }
        fun ensureCountCapacity(bucketCount: Int, bucketLimit: Int) {
            val totalCount = terms.size + texts.size
            if (totalCount >= maxTotalItems || bucketCount >= bucketLimit) {
                if (totalCount > 0 || prefs != null) {
                    flush()
                }
            }
        }
        checkSize(bytes)
        fun reserve(json: JSONObject, items: List<*>) {
            val size = json.toString().toByteArray().size
            if (bytes + size + (if (items.isEmpty()) 0 else 1) > maxBytes) flush()
            bytes += size + (if (items.isEmpty()) 0 else 1)
            checkSize(bytes)
        }
        for (term in vocabulary) {
            ensureCountCapacity(terms.size, maxVocabularyItems)
            reserve(term.toJson(), terms)
            terms.add(term)
        }
        for (text in transcriptions) {
            ensureCountCapacity(texts.size, maxTranscriptionItems)
            reserve(text.toJson(), texts)
            texts.add(text)
        }
        flush()
        return batches
    }

    companion object {
        const val DEFAULT_MAX_BATCH_BYTES = 3 * 1024 * 1024
        const val DEFAULT_MAX_TOTAL_ITEMS = 5_000
        const val DEFAULT_MAX_VOCABULARY_ITEMS = 3_000
        const val DEFAULT_MAX_TRANSCRIPTION_ITEMS = 3_000
        const val DEFAULT_MAX_PROMPT_ITEMS = 500
        fun fromArchive(json: JSONObject): CloudSyncPushRequest {
            val terms = json.getJSONArray("vocabulary")
            val texts = json.getJSONArray("transcriptions")
            return CloudSyncPushRequest(
                vocabulary = List(terms.length()) { requireNotNull(CloudVocabularyItem.fromJson(terms.getJSONObject(it))) },
                transcriptions = List(texts.length()) { requireNotNull(CloudTranscriptionItem.fromJson(texts.getJSONObject(it))) },
                preferences = if (json.has("preferences")) {
                    requireNotNull(CloudPreferencesPayload.fromJson(json.getJSONObject("preferences")))
                } else null,
            )
        }
    }

}

data class CloudSyncPushResponse(
    val ok: Boolean,
    val serverTime: String,
    val appliedVocabulary: Int = 0,
    val appliedTranscriptions: Int = 0,
    val appliedPreferences: Boolean = false,
    val rekeyedVocabularyIds: Map<String, String> = emptyMap(),
    val skippedCrossTenant: Int = 0,
)

sealed class CloudApiException(message: String) : Exception(message) {
    class Unauthenticated(
        message: String = "Sessão expirada. Entre novamente na sua conta (seus dados locais continuam salvos).",
    ) : CloudApiException(message)

    class InvalidCurrentPassword(
        message: String = "Senha atual incorreta.",
    ) : CloudApiException(message)

    class RegistrationClosed(
        val code: String?,
        message: String,
    ) : CloudApiException(message)

    class RateLimited(val retryAfterSeconds: Int?) : CloudApiException(
        if (retryAfterSeconds != null) {
            "Muitas tentativas. Aguarde ${retryAfterSeconds}s."
        } else {
            "Muitas tentativas. Aguarde antes de tentar novamente."
        },
    )

    class ServerError(
        message: String,
        val statusCode: Int = 0,
        val errorCode: String? = null,
    ) : CloudApiException(message)

    class NetworkError(message: String) : CloudApiException("Sem conexão com a nuvem: $message")
}

internal fun JSONObject.optNullableString(key: String): String? {
    if (!has(key) || isNull(key)) return null
    return optString(key, "").trim().takeIf { it.isNotEmpty() }
}
