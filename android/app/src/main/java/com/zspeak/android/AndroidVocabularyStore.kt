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
    private val lock = CloudAuthStore.localDataLock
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
                if (remoteUpdated > localUpdated ||
                    (remoteUpdated == localUpdated && (local.deletedAt == null || remote.deletedAt != null))) {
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

    /**
     * Aplica substituições de vocabulário em passagem única (sem cascata),
     * preservando literais técnicos e respeitando fronteiras de palavra e plural opcional "-s".
     */
    fun applyReplacements(
        text: String,
        activeContexts: Set<String> = DEFAULT_ACTIVE_CONTEXTS,
    ): String {
        if (text.isEmpty()) return text
        val entries = synchronized(lock) { loadLocked() }
        return applyReplacements(text, entries, activeContexts)
    }

    /** Termos ativos que começam em minúscula e não devem ser capitalizados no início da frase. */
    fun protectedLowercaseTerms(
        activeContexts: Set<String> = DEFAULT_ACTIVE_CONTEXTS,
    ): Set<String> {
        val normalizedContexts = activeContexts.map { it.lowercase() }.toSet()
        return synchronized(lock) {
            loadLocked()
                .asSequence()
                .filter { it.isEnabled && it.deletedAt == null && it.context.lowercase() in normalizedContexts }
                .map { it.term.trim() }
                .filter { it.isNotEmpty() && it[0].isLowerCase() }
                .toSet()
        }
    }

    /** Aplica substituições de vocabulário uma única vez e depois executa normalização PT-BR leve. */
    fun normalizeTranscription(
        text: String,
        activeContexts: Set<String> = DEFAULT_ACTIVE_CONTEXTS,
        capitalizeSentences: Boolean = true,
    ): String {
        if (text.isBlank()) return ""
        val entries = synchronized(lock) { loadLocked() }
        val replaced = applyReplacements(text, entries, activeContexts)
        val normalizedContexts = activeContexts.map { it.lowercase() }.toSet()
        val lowercaseTerms = entries
            .asSequence()
            .filter { it.isEnabled && it.deletedAt == null && it.context.lowercase() in normalizedContexts }
            .map { it.term.trim() }
            .filter { it.isNotEmpty() && it[0].isLowerCase() }
            .toSet()
        return AndroidPTBRTextNormalizer.normalize(
            text = replaced,
            capitalizeSentences = capitalizeSentences,
            protectedLowercaseTerms = lowercaseTerms,
        )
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
        atomicWrite(vocabFile, array.toString().toByteArray())
    }

    companion object {
        val DEFAULT_ACTIVE_CONTEXTS: Set<String> = setOf("global", "dev")

        private data class ReplacementRule(
            val foldedPattern: String,
            val replacementTerm: String,
            val isExplicitAlias: Boolean,
            val allowPunctuatedAlias: Boolean,
            val supportsOptionalPlural: Boolean,
            val order: Int,
        )

        private data class FoldedText(
            val folded: String,
            val origStart: IntArray,
            val origEnd: IntArray,
        )

        fun normalizeKey(raw: String): String {
            val decomposed = Normalizer.normalize(raw.trim(), Normalizer.Form.NFD)
            return decomposed
                .replace(Regex("\\p{InCombiningDiacriticalMarks}+"), "")
                .lowercase()
                .replace(Regex("\\s+"), " ")
        }

        fun applyReplacements(
            text: String,
            entries: List<CloudVocabularyItem>,
            activeContexts: Set<String> = DEFAULT_ACTIVE_CONTEXTS,
        ): String {
            if (text.isEmpty() || entries.isEmpty()) return text
            val rulesByFirst = buildRules(entries, activeContexts)
            if (rulesByFirst.isEmpty()) return text

            val (folded, origStart, origEnd) = foldWithIndexMap(text)
            if (folded.isEmpty()) return text

            val protectedSpans = AndroidTextLiteralProtection.getProtectedSpans(text)
            var output: StringBuilder? = null
            var origCursor = 0
            var i = 0

            while (i < folded.length) {
                if (i > 0 && isWordChar(folded[i - 1])) {
                    i++
                    continue
                }
                val bucket = rulesByFirst[folded[i]]
                if (bucket == null) {
                    i++
                    continue
                }

                var matchedRule: ReplacementRule? = null
                var matchedLen = 0
                var matchedPlural = false

                for (rule in bucket) {
                    val patLen = rule.foldedPattern.length
                    if (i + patLen > folded.length) continue
                    if (!folded.regionMatches(i, rule.foldedPattern, 0, patLen)) continue

                    var endPos = i + patLen
                    var isPlural = false
                    if (endPos < folded.length && isWordChar(folded[endPos])) {
                        if (rule.supportsOptionalPlural &&
                            folded[endPos] == 's' &&
                            (endPos + 1 == folded.length || !isWordChar(folded[endPos + 1]))
                        ) {
                            endPos += 1
                            isPlural = true
                        } else {
                            continue
                        }
                    }

                    val rawStart = origStart[i]
                    val rawEnd = origEnd[endPos - 1]
                    if (AndroidTextLiteralProtection.isBlocked(
                            spans = protectedSpans,
                            start = rawStart,
                            length = rawEnd - rawStart,
                            allowExplicitPunctuatedAlias = rule.allowPunctuatedAlias,
                        )
                    ) {
                        continue
                    }

                    matchedRule = rule
                    matchedLen = endPos - i
                    matchedPlural = isPlural
                    break
                }

                if (matchedRule != null) {
                    val rawStart = origStart[i]
                    val rawEnd = origEnd[i + matchedLen - 1]
                    val sb = output ?: StringBuilder(text.length + 16).also { output = it }
                    sb.append(text, origCursor, rawStart)
                    sb.append(matchedRule.replacementTerm)
                    if (matchedPlural && !matchedRule.replacementTerm.endsWith('s', ignoreCase = true)) {
                        sb.append('s')
                    }
                    origCursor = rawEnd
                    i += matchedLen
                } else {
                    i++
                }
            }

            val finalOutput = output ?: return text
            finalOutput.append(text, origCursor, text.length)
            return finalOutput.toString()
        }

        private fun buildRules(
            entries: List<CloudVocabularyItem>,
            activeContexts: Set<String>,
        ): Map<Char, List<ReplacementRule>> {
            val normalizedContexts = activeContexts.map { it.lowercase() }.toSet()
            val candidates = mutableListOf<ReplacementRule>()
            var order = 0

            for (entry in entries) {
                if (!entry.isEnabled || entry.deletedAt != null || entry.context.lowercase() !in normalizedContexts) {
                    continue
                }
                val term = entry.term.trim()
                if (term.isEmpty()) continue

                for (rawAlias in entry.aliases) {
                    val alias = rawAlias.trim()
                    if (alias.isEmpty()) continue
                    val foldedAlias = foldSimple(alias)
                    if (foldedAlias.isEmpty()) continue
                    candidates.add(
                        ReplacementRule(
                            foldedPattern = foldedAlias,
                            replacementTerm = term,
                            isExplicitAlias = true,
                            allowPunctuatedAlias = hasExplicitPunctuation(alias),
                            supportsOptionalPlural = canAcceptOptionalPlural(foldedAlias),
                            order = order++,
                        ),
                    )
                }

                val foldedTerm = foldSimple(term)
                if (foldedTerm.isNotEmpty()) {
                    candidates.add(
                        ReplacementRule(
                            foldedPattern = foldedTerm,
                            replacementTerm = term,
                            isExplicitAlias = false,
                            allowPunctuatedAlias = hasExplicitPunctuation(term),
                            supportsOptionalPlural = canAcceptOptionalPlural(foldedTerm),
                            order = order++,
                        ),
                    )
                }
            }

            candidates.sortWith(
                compareByDescending<ReplacementRule> { it.foldedPattern.length }
                    .thenByDescending { it.isExplicitAlias }
                    .thenBy { it.order },
            )

            val seen = HashSet<String>()
            val byFirst = HashMap<Char, MutableList<ReplacementRule>>()
            for (rule in candidates) {
                if (!seen.add(rule.foldedPattern)) continue
                byFirst.getOrPut(rule.foldedPattern[0]) { mutableListOf() }.add(rule)
            }
            return byFirst
        }

        private fun foldSimple(raw: String): String {
            val decomposed = Normalizer.normalize(raw.trim(), Normalizer.Form.NFD)
            val sb = StringBuilder(decomposed.length)
            var pendingSpace = false
            for (ch in decomposed) {
                if (Character.getType(ch) == Character.NON_SPACING_MARK.toInt()) continue
                if (ch.isWhitespace()) {
                    if (sb.isNotEmpty()) pendingSpace = true
                    continue
                }
                if (pendingSpace) {
                    sb.append(' ')
                    pendingSpace = false
                }
                sb.append(ch.lowercaseChar())
            }
            return sb.toString()
        }

        private fun foldWithIndexMap(text: String): FoldedText {
            val folded = StringBuilder(text.length)
            val starts = IntArray(text.length * 2 + 1)
            val ends = IntArray(text.length * 2 + 1)
            var count = 0
            var i = 0
            while (i < text.length) {
                val ch = text[i]
                val decomposed = Normalizer.normalize(ch.toString(), Normalizer.Form.NFD)
                var wrote = false
                for (dc in decomposed) {
                    if (Character.getType(dc) == Character.NON_SPACING_MARK.toInt()) continue
                    if (count >= starts.size) break
                    folded.append(dc.lowercaseChar())
                    starts[count] = i
                    ends[count] = i + 1
                    count++
                    wrote = true
                }
                if (!wrote && count > 0) {
                    // Marca combinante anexa ao último caractere dobrado.
                    ends[count - 1] = i + 1
                }
                i++
            }
            return FoldedText(
                folded = folded.toString(),
                origStart = starts.copyOf(count),
                origEnd = ends.copyOf(count),
            )
        }

        private fun isWordChar(ch: Char): Boolean = ch.isLetterOrDigit() || ch == '_'

        private fun hasExplicitPunctuation(value: String): Boolean =
            value.any { it == '-' || it == '/' || it == '.' || it == '\\' || it == '@' || it == ':' }

        private fun canAcceptOptionalPlural(folded: String): Boolean =
            folded.length >= 3 && folded.last().isLetter() && folded.last() != 's'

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
