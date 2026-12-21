package com.zspeak.android

import android.view.inputmethod.EditorInfo
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.UUID
import kotlin.math.abs

data class TranscriptionHistoryItem(
    val id: String,
    val text: String,
    val timestampEpochSeconds: Double,
    val durationSeconds: Double? = null,
    val processingMs: Int? = null,
    val sourceApp: String? = null,
    val modelName: String? = null,
    val origin: String? = null,
    val deviceName: String? = null,
    val devicePlatform: String? = null,
    val updatedAtEpochSeconds: Double? = null,
    val deletedAtEpochSeconds: Double? = null,
) {
    fun singleLinePreview(): String =
        text.trim().replace(Regex("\\s+"), " ")
}

data class HistoryPage(
    val items: List<TranscriptionHistoryItem>,
    val hasMore: Boolean,
    val total: Int,
)

object SubmitActionResolver {
    fun resolveActionId(imeOptions: Int): Int? {
        val actionId = imeOptions and EditorInfo.IME_MASK_ACTION
        return when (actionId) {
            EditorInfo.IME_ACTION_SEND,
            EditorInfo.IME_ACTION_SEARCH,
            EditorInfo.IME_ACTION_GO,
            EditorInfo.IME_ACTION_DONE,
            EditorInfo.IME_ACTION_NEXT,
            -> actionId
            else -> null
        }
    }
}

/**
 * Persistência local do histórico de transcrições do teclado Android ordenada do mais novo ao mais antigo.
 */
class TranscriptionHistoryStore(
    internal val directory: File,
    private val maxItems: Int = 500,
    private val pendingIds: () -> Set<String> = { emptySet() },
) {
    // O teclado e a tela principal podem atualizar o mesmo arquivo simultaneamente.
    private val lock = CloudAuthStore.localDataLock
    private val historyFile = File(directory, "transcription_history.json")
    private val safeMaxItems = maxOf(1, maxItems)

    @Volatile
    private var cachedHasItems: Boolean? = null
    @Volatile
    private var cachedFileStamp: Pair<Long, Long>? = null

    fun hasItems(): Boolean = synchronized(lock) {
        val stamp = currentFileStamp()
        val cached = cachedHasItems
        if (cached != null && cachedFileStamp == stamp) return@synchronized cached
        val result = if (stamp.second <= 4L) false else loadLocked().any { it.deletedAtEpochSeconds == null }
        cachedHasItems = result
        cachedFileStamp = stamp
        result
    }

    private fun currentFileStamp(): Pair<Long, Long> {
        if (!historyFile.exists()) return 0L to 0L
        return historyFile.lastModified() to historyFile.length()
    }

    fun activeCount(): Int = synchronized(lock) {
        loadLocked().count { it.deletedAtEpochSeconds == null }
    }

    fun append(
        id: String = UUID.randomUUID().toString(),
        text: String,
        timestampEpochSeconds: Double = System.currentTimeMillis() / 1000.0,
        durationSeconds: Double? = null,
        processingMs: Int? = null,
        sourceApp: String? = null,
        modelName: String? = "Parakeet Ultra",
        origin: String? = "mobile",
        deviceName: String? = null,
        devicePlatform: String? = "android",
    ): String {
        val trimmed = text.trim()
        if (trimmed.isEmpty()) return ""

        val effectiveId = id.trim().ifEmpty { UUID.randomUUID().toString() }
        val nowSeconds = System.currentTimeMillis() / 1000.0
        val incoming = TranscriptionHistoryItem(
            id = effectiveId,
            text = trimmed,
            timestampEpochSeconds = timestampEpochSeconds,
            durationSeconds = durationSeconds,
            processingMs = processingMs,
            sourceApp = sourceApp,
            modelName = modelName,
            origin = origin,
            deviceName = deviceName,
            devicePlatform = devicePlatform,
            updatedAtEpochSeconds = nowSeconds,
            deletedAtEpochSeconds = null,
        )

        synchronized(lock) {
            val existing = loadLocked()
            val merged = mergeUniqueNewestFirst(existing, listOf(incoming))
            saveLocked(retainPending(merged))
        }
        return effectiveId
    }

    fun seedFromLastTextIfEmpty(lastText: String?, latencyMs: Int? = null) {
        val trimmed = lastText?.trim().orEmpty()
        if (trimmed.isEmpty()) return
        synchronized(lock) {
            if (loadLocked().isNotEmpty()) return
            saveLocked(
                listOf(
                    TranscriptionHistoryItem(
                        id = "seed-last",
                        text = trimmed,
                        timestampEpochSeconds = System.currentTimeMillis() / 1000.0,
                        durationSeconds = null,
                        processingMs = latencyMs,
                        sourceApp = null,
                    ),
                ),
            )
        }
    }

    fun page(offset: Int, limit: Int): HistoryPage {
        val safeOffset = maxOf(0, offset)
        val safeLimit = maxOf(1, limit)
        val all = synchronized(lock) {
            loadLocked()
                .filter { it.deletedAtEpochSeconds == null }
                .sortedByDescending { it.timestampEpochSeconds }
        }
        val total = all.size
        val start = minOf(safeOffset, total)
        val end = minOf(start + safeLimit, total)
        return HistoryPage(
            items = all.subList(start, end),
            hasMore = end < total,
            total = total,
        )
    }

    /** Exporta registros com UUID válido (todos ou filtrados por `dirtyIds`) para push no Cloud Sync. */
    fun syncableItems(dirtyIds: Set<String>? = null): List<CloudTranscriptionItem> {
        val all = synchronized(lock) { loadLocked() }
        val filterSet = dirtyIds?.map { it.trim().lowercase() }?.toSet()
        return all.mapNotNull { item ->
            val cleanId = item.id.trim().lowercase()
            if (runCatching { UUID.fromString(cleanId) }.isFailure) return@mapNotNull null
            if (filterSet != null && cleanId !in filterSet) return@mapNotNull null
            val updatedAtSec = item.updatedAtEpochSeconds ?: item.timestampEpochSeconds
            CloudTranscriptionItem(
                id = cleanId,
                sourceRecordId = null,
                text = item.text,
                recordedAt = CloudIsoTime.fromEpochSeconds(item.timestampEpochSeconds),
                modelName = item.modelName ?: "Parakeet Ultra",
                durationSeconds = item.durationSeconds,
                processingMs = item.processingMs,
                targetAppName = item.sourceApp,
                origin = item.origin ?: "mobile",
                deviceName = item.deviceName,
                devicePlatform = item.devicePlatform ?: "android",
                updatedAt = CloudIsoTime.fromEpochSeconds(updatedAtSec),
                deletedAt = item.deletedAtEpochSeconds?.let { CloudIsoTime.fromEpochSeconds(it) },
            )
        }
    }

    /** Mescla transcrições recebidas do Cloud Sync respeitando tombstones e ordenação por data. */
    fun applyRemoteItems(remoteItems: List<CloudTranscriptionItem>) {
        if (remoteItems.isEmpty()) return
        val mapped = remoteItems.mapNotNull { remote ->
            val recordedSec = CloudIsoTime.parseEpochSeconds(remote.recordedAt) ?: return@mapNotNull null
            val updatedSec = CloudIsoTime.parseEpochSeconds(remote.updatedAt) ?: recordedSec
            val deletedSec = CloudIsoTime.parseEpochSeconds(remote.deletedAt)
            TranscriptionHistoryItem(
                id = remote.id.trim().lowercase(),
                text = remote.text,
                timestampEpochSeconds = recordedSec,
                durationSeconds = remote.durationSeconds,
                processingMs = remote.processingMs,
                sourceApp = remote.targetAppName,
                modelName = remote.modelName,
                origin = remote.origin,
                deviceName = remote.deviceName,
                devicePlatform = remote.devicePlatform,
                updatedAtEpochSeconds = updatedSec,
                deletedAtEpochSeconds = deletedSec,
            )
        }
        if (mapped.isEmpty()) return
        synchronized(lock) {
            val existing = loadLocked()
            val merged = mergeUniqueNewestFirst(existing, mapped)
            saveLocked(retainPending(merged))
        }
    }

    /** Limpa todos os registros locais (usado exclusivamente no isolamento ao trocar de conta). */
    fun clearAll() {
        synchronized(lock) {
            saveLocked(emptyList())
        }
    }

    private fun loadLocked(): List<TranscriptionHistoryItem> {
        if (!historyFile.exists()) return emptyList()
        val raw = runCatching { historyFile.readText() }.getOrNull().orEmpty().trim()
        if (raw.isEmpty()) return emptyList()

        return runCatching {
            val array = JSONArray(raw)
            val result = ArrayList<TranscriptionHistoryItem>(array.length())
            for (i in 0 until array.length()) {
                val obj = array.optJSONObject(i) ?: continue
                val id = obj.optString("id", "").trim()
                val text = obj.optString("text", "").trim()
                val deletedAt = if (obj.isNull("deletedAtEpochSeconds")) null else obj.optDouble("deletedAtEpochSeconds")
                if (id.isEmpty() || (text.isEmpty() && deletedAt == null)) continue
                val ts = obj.optDouble("timestampEpochSeconds", 0.0)
                val duration = if (obj.isNull("durationSeconds")) null else obj.optDouble("durationSeconds")
                val processingMs = if (obj.isNull("processingMs")) null else obj.optInt("processingMs")
                val sourceApp = obj.optNullableString("sourceApp")
                val modelName = obj.optNullableString("modelName")
                val origin = obj.optNullableString("origin")
                val deviceName = obj.optNullableString("deviceName")
                val devicePlatform = obj.optNullableString("devicePlatform")
                val updatedAt = if (obj.isNull("updatedAtEpochSeconds")) null else obj.optDouble("updatedAtEpochSeconds")
                result.add(
                    TranscriptionHistoryItem(
                        id = id,
                        text = text,
                        timestampEpochSeconds = ts,
                        durationSeconds = duration,
                        processingMs = processingMs,
                        sourceApp = sourceApp,
                        modelName = modelName,
                        origin = origin,
                        deviceName = deviceName,
                        devicePlatform = devicePlatform,
                        updatedAtEpochSeconds = updatedAt,
                        deletedAtEpochSeconds = deletedAt,
                    ),
                )
            }
            result
        }.getOrDefault(emptyList())
    }

    private fun saveLocked(items: List<TranscriptionHistoryItem>) {
        historyFile.parentFile?.mkdirs()
        val array = JSONArray()
        for (item in items) {
            val obj = JSONObject().apply {
                put("id", item.id)
                put("text", item.text)
                put("timestampEpochSeconds", item.timestampEpochSeconds)
                put("durationSeconds", item.durationSeconds ?: JSONObject.NULL)
                put("processingMs", item.processingMs ?: JSONObject.NULL)
                put("sourceApp", item.sourceApp?.takeIf { it.isNotBlank() } ?: JSONObject.NULL)
                put("modelName", item.modelName?.takeIf { it.isNotBlank() } ?: JSONObject.NULL)
                put("origin", item.origin?.takeIf { it.isNotBlank() } ?: JSONObject.NULL)
                put("deviceName", item.deviceName?.takeIf { it.isNotBlank() } ?: JSONObject.NULL)
                put("devicePlatform", item.devicePlatform?.takeIf { it.isNotBlank() } ?: JSONObject.NULL)
                put("updatedAtEpochSeconds", item.updatedAtEpochSeconds ?: JSONObject.NULL)
                put("deletedAtEpochSeconds", item.deletedAtEpochSeconds ?: JSONObject.NULL)
            }
            array.put(obj)
        }
        atomicWrite(historyFile, array.toString().toByteArray())
        cachedHasItems = items.any { it.deletedAtEpochSeconds == null }
        cachedFileStamp = currentFileStamp()
    }

    private fun retainPending(items: List<TranscriptionHistoryItem>): List<TranscriptionHistoryItem> {
        if (items.size <= safeMaxItems) return items
        val protected = pendingIds()
        return items.filterIndexed { index, item -> index < safeMaxItems || item.id.lowercase() in protected }
    }

    companion object {
        private val whitespace = Regex("\\s+")

        fun mergeUniqueNewestFirst(
            existing: List<TranscriptionHistoryItem>,
            incoming: List<TranscriptionHistoryItem>,
        ): List<TranscriptionHistoryItem> {
            val result = ArrayList<TranscriptionHistoryItem>(existing.size + incoming.size)
            val idIndex = hashMapOf<String, Int>()
            val textIndex = hashMapOf<String, MutableSet<Int>>()
            val normalized = mutableListOf<String>()
            for (candidate in existing.asSequence() + incoming.asSequence()) {
                val key = candidate.id.lowercase()
                val text = normalizeForDedup(candidate.text)
                if (text.isEmpty() && candidate.deletedAtEpochSeconds == null) continue
                // Uma exclusão só vale para o ID exato. Uma fala repetida é independente.
                val duplicate = idIndex[key] ?: if (candidate.deletedAtEpochSeconds == null) {
                    textIndex[text]?.firstOrNull {
                        abs(result[it].timestampEpochSeconds - candidate.timestampEpochSeconds) <= 15.0
                    }
                } else null
                val index = duplicate ?: result.size
                if (duplicate != null) {
                    val previous = result[index]
                    if (preferRicherItem(previous, candidate) === previous) continue
                    idIndex.remove(previous.id.lowercase())
                    textIndex[normalized[index]]?.remove(index)
                    result[index] = candidate
                    normalized[index] = text
                } else {
                    result.add(candidate)
                    normalized.add(text)
                }
                idIndex[key] = index
                if (candidate.deletedAtEpochSeconds == null) textIndex.getOrPut(text) { linkedSetOf() }.add(index)
            }
            return result.sortedWith(
                compareByDescending<TranscriptionHistoryItem> { it.timestampEpochSeconds }
                    .thenBy { it.id },
            )
        }

        private fun normalizeForDedup(text: String): String =
            text.trim().replace(whitespace, " ").lowercase()

        private fun preferRicherItem(
            a: TranscriptionHistoryItem,
            b: TranscriptionHistoryItem,
        ): TranscriptionHistoryItem {
            val updatedA = a.updatedAtEpochSeconds ?: a.timestampEpochSeconds
            val updatedB = b.updatedAtEpochSeconds ?: b.timestampEpochSeconds
            if (a.id.equals(b.id, ignoreCase = true)) {
                if (updatedA != updatedB) return if (updatedA > updatedB) a else b
                if (a.deletedAtEpochSeconds != null) return a
                if (b.deletedAtEpochSeconds != null) return b
            }
            val scoreA = (if (a.processingMs != null) 2 else 0) +
                (if (a.durationSeconds != null) 1 else 0) +
                (if (!a.sourceApp.isNullOrBlank()) 1 else 0)
            val scoreB = (if (b.processingMs != null) 2 else 0) +
                (if (b.durationSeconds != null) 1 else 0) +
                (if (!b.sourceApp.isNullOrBlank()) 1 else 0)
            return if (scoreB >= scoreA) b else a
        }
    }
}
