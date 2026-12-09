package com.zspeak.android

import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.text.Normalizer
import java.util.UUID

/**
 * Persistência local de vocabulário customizado no Android com suporte a merge de aliases,
 * tombstones de exclusão e sincronização bidirecional via Cloud Sync.
 */
class AndroidVocabularyStore(
    directory: File,
) {
    private val lock = Any()
    private val vocabFile = File(directory, "vocabulary.json")

    fun activeEntries(): List<CloudVocabularyItem> = synchronized(lock) {
        loadLocked().filter { it.deletedAt == null }
    }

    fun allRecords(): List<CloudVocabularyItem> = synchronized(lock) {
        loadLocked()
    }

    /** Adiciona termo ou faz merge de aliases quando já existe termo equivalente ativo. */
    fun addOrMerge(
        term: String,
        aliases: List<String> = emptyList(),
        context: String = "global",
        weight: Double = 10.0,
    ): CloudVocabularyItem? {
        val cleanTerm = term.trim()
        if (cleanTerm.isEmpty()) return null
        val now = CloudIsoTime.nowIso()

        synchronized(lock) {
            val records = loadLocked().toMutableList()
            val normalizedTarget = normalizeKey(cleanTerm)
            val existingIdx = records.indexOfFirst {
                it.deletedAt == null && normalizeKey(it.term) == normalizedTarget
            }
            val result = if (existingIdx >= 0) {
                val existing = records[existingIdx]
                val mergedAliases = mergeAliases(existing.aliases, aliases)
                val updated = existing.copy(
                    aliases = mergedAliases,
                    isEnabled = true,
                    updatedAt = now,
                )
                records[existingIdx] = updated
                updated
            } else {
                val created = CloudVocabularyItem(
                    id = UUID.randomUUID().toString().lowercase(),
                    term = cleanTerm,
                    aliases = mergeAliases(emptyList(), aliases),
                    weight = weight,
                    context = context,
                    isEnabled = true,
                    createdAt = now,
                    updatedAt = now,
                    deletedAt = null,
                )
                records.add(0, created)
                created
            }
            saveLocked(records)
            return result
        }
    }

    fun deleteById(id: String): CloudVocabularyItem? = synchronized(lock) {
        val targetId = id.trim().lowercase()
        val records = loadLocked().toMutableList()
        val idx = records.indexOfFirst { it.id.equals(targetId, ignoreCase = true) && it.deletedAt == null }
        if (idx < 0) return null
        val now = CloudIsoTime.nowIso()
        val tombstoned = records[idx].copy(updatedAt = now, deletedAt = now)
        records[idx] = tombstoned
        saveLocked(records)
        tombstoned
    }

    fun syncableRecords(dirtyIds: Set<String>? = null): List<CloudVocabularyItem> = synchronized(lock) {
        val all = loadLocked()
        if (dirtyIds == null) return all
        val normalized = dirtyIds.map { it.trim().lowercase() }.toSet()
        all.filter { it.id.lowercase() in normalized }
    }

    /**
     * Aplica delta remoto (e eventual rekeying de IDs) preservando aliases locais no merge
     * quando um termo já existir localmente no pull inicial.
     */
    fun applyRemoteDelta(
        remoteItems: List<CloudVocabularyItem>,
        rekeyedIds: Map<String, String> = emptyMap(),
    ): Set<String> = synchronized(lock) {
        val records = loadLocked().toMutableList()
        var changed = false
        val mergedDirtyIds = linkedSetOf<String>()

        if (rekeyedIds.isNotEmpty()) {
            for (i in records.indices) {
                val currentKey = records[i].id.lowercase()
                val canonical = rekeyedIds[currentKey]?.trim()?.lowercase()
                if (!canonical.isNullOrEmpty() && !records[i].id.equals(canonical, ignoreCase = true)) {
                    records[i] = records[i].copy(id = canonical)
                    changed = true
                }
            }
        }

        for (remote in remoteItems) {
            val remoteId = remote.id.trim().lowercase()
            val remoteUpdated = CloudIsoTime.parseEpochSeconds(remote.updatedAt) ?: 0.0
            val idxById = records.indexOfFirst { it.id.equals(remoteId, ignoreCase = true) }

            if (idxById >= 0) {
                val local = records[idxById]
                val localUpdated = CloudIsoTime.parseEpochSeconds(local.updatedAt) ?: 0.0
                if (remoteUpdated >= localUpdated) {
                    val normalizedRemote = remote.copy(id = remoteId)
                    if (local != normalizedRemote) {
                        records[idxById] = normalizedRemote
                        changed = true
                    }
                }
            } else if (remote.deletedAt == null) {
                val idxByTerm = records.indexOfFirst {
                    it.deletedAt == null && normalizeKey(it.term) == normalizeKey(remote.term)
                }
                if (idxByTerm >= 0) {
                    val local = records[idxByTerm]
                    // Faz merge de aliases locais com os remotos em vez de descartar customizações locais.
                    val mergedAliases = mergeAliases(remote.aliases, local.aliases)
                    val hadExtraLocalAliases = mergedAliases.size > mergeAliases(emptyList(), remote.aliases).size
                    records[idxByTerm] = remote.copy(
                        id = remoteId,
                        aliases = mergedAliases,
                        updatedAt = if (hadExtraLocalAliases) CloudIsoTime.nowIso() else remote.updatedAt,
                    )
                    if (hadExtraLocalAliases) {
                        mergedDirtyIds.add(remoteId)
                    }
                    changed = true
                } else {
                    records.add(0, remote.copy(id = remoteId))
                    changed = true
                }
            } else {
                records.add(remote.copy(id = remoteId))
                changed = true
            }
        }

        if (changed) {
            saveLocked(records)
        }
        mergedDirtyIds
    }

    /** Limpa todo o vocabulário local (usado exclusivamente no isolamento ao trocar de conta). */
    fun clearAll() {
        synchronized(lock) {
            saveLocked(emptyList())
        }
    }

    private fun loadLocked(): List<CloudVocabularyItem> {
        if (!vocabFile.exists()) return emptyList()
        val raw = runCatching { vocabFile.readText() }.getOrNull().orEmpty().trim()
        if (raw.isEmpty()) return emptyList()
        return runCatching {
            val array = JSONArray(raw)
            buildList(array.length()) {
                for (i in 0 until array.length()) {
                    CloudVocabularyItem.fromJson(array.optJSONObject(i))?.let { add(it) }
                }
            }
        }.getOrDefault(emptyList())
    }

    private fun saveLocked(items: List<CloudVocabularyItem>) {
        vocabFile.parentFile?.mkdirs()
        val array = JSONArray()
        for (item in items) {
            array.put(item.toJson())
        }
        val tmp = File(vocabFile.parentFile, "${vocabFile.name}.tmp")
        runCatching {
            tmp.writeText(array.toString())
            if (vocabFile.exists()) vocabFile.delete()
            if (!tmp.renameTo(vocabFile)) {
                tmp.copyTo(vocabFile, overwrite = true)
                tmp.delete()
            }
        }
    }

    companion object {
        fun normalizeKey(raw: String): String {
            val decomposed = Normalizer.normalize(raw.trim(), Normalizer.Form.NFD)
            return decomposed
                .replace(Regex("\\p{InCombiningDiacriticalMarks}+"), "")
                .lowercase()
                .replace(Regex("\\s+"), " ")
        }

        fun mergeAliases(base: List<String>, extra: List<String>): List<String> {
            val seen = linkedSetOf<String>()
            val out = mutableListOf<String>()
            for (candidate in base + extra) {
                val trimmed = candidate.trim()
                if (trimmed.isEmpty()) continue
                val key = normalizeKey(trimmed)
                if (seen.add(key)) {
                    out.add(trimmed)
                }
            }
            return out
        }
    }
}
