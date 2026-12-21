package com.zspeak.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class Onda2AndroidTests {

    @get:Rule
    val tempFolder = TemporaryFolder()

    @Test
    fun vocabularyReplacementsAndPtBrNormalizationWorkTogether() {
        val vocabDir = tempFolder.newFolder("vocab")
        val store = AndroidVocabularyStore(vocabDir)
        store.addOrMerge(term = "PostgreSQL", aliases = listOf("postgre", "postgres"), context = "dev")
        store.addOrMerge(term = "zspeak", aliases = listOf("z speak", "zi speak"), context = "global")
        store.addOrMerge(term = "API", aliases = listOf("apei"), context = "global")
        val disabled = store.addOrMerge(term = "Desabilitado", aliases = listOf("desab"), context = "global")
        store.deleteById(disabled!!.id)

        val raw = "z speak usa a PI e postgre via VMCP em modelo de A para abrir pulo request de de teste.? veja https://exemplo.com/z speak e `postgre`"
        val out = store.normalizeTranscription(raw)

        assertTrue(out.startsWith("zspeak "))
        assertTrue(out.contains("a API"))
        assertTrue(out.contains("PostgreSQL"))
        assertTrue(out.contains("via MCP"))
        assertTrue(out.contains("modelo de IA"))
        assertTrue(out.contains("pull request"))
        assertTrue(out.contains("de teste?"))
        assertFalse(out.contains("de de teste"))
        assertTrue(out.contains("https://exemplo.com/z speak"))
        assertTrue(out.contains("`postgre`"))
    }

    @Test
    fun vocabularyReplacementsRespectOptionalPluralLongestMatchAndMixedCase() {
        val entries = listOf(
            CloudVocabularyItem(
                id = "1",
                term = "endpoint",
                aliases = listOf("end point"),
                context = "global",
                updatedAt = "2026-12-20T00:00:00Z",
            ),
            CloudVocabularyItem(
                id = "2",
                term = "PostgreSQL",
                aliases = listOf("banco"),
                context = "dev",
                updatedAt = "2026-12-20T00:00:00Z",
            ),
            CloudVocabularyItem(
                id = "3",
                term = "PostgreSQL Cluster",
                aliases = listOf("banco cluster"),
                context = "dev",
                updatedAt = "2026-12-20T00:00:00Z",
            ),
        )

        val result = AndroidVocabularyStore.applyReplacements("dois end points no banco cluster e no banco", entries)
        assertEquals("dois endpoints no PostgreSQL Cluster e no PostgreSQL", result)

        val devOnlyFiltered = AndroidVocabularyStore.applyReplacements(
            text = "end point no banco",
            entries = entries,
            activeContexts = setOf("global"),
        )
        assertEquals("endpoint no banco", devOnlyFiltered)

        assertEquals(
            "macOS e iPhone rodam em Kubernetes e Redis.",
            AndroidPTBRTextNormalizer.normalize("macOS e iPhone rodam em kubernetes e redis."),
        )
    }

    @Test
    fun cloudSyncClientRejectsRemoteHttpAndAllowsLoopback() {
        val client = CloudSyncClient()
        val remoteError = runCatching {
            client.pullSync(baseUrl = "http://example.com:8444", token = "tok", cursor = null)
        }.exceptionOrNull()
        assertTrue(remoteError is CloudApiException.NetworkError)
        assertTrue(remoteError?.message?.contains("HTTPS", ignoreCase = true) == true)

        val lanError = runCatching {
            client.pullSync(baseUrl = "http://192.168.1.50:8444", token = "tok", cursor = null)
        }.exceptionOrNull()
        assertTrue(lanError is CloudApiException.NetworkError)
        assertTrue(lanError?.message?.contains("HTTPS", ignoreCase = true) == true)
    }

    @Test
    fun syncBatchesRespectServerCountCaps() {
        val vocab = (1..5).map { idx ->
            CloudVocabularyItem(
                id = "v-$idx",
                term = "Termo$idx",
                updatedAt = "2026-12-20T00:00:00Z",
            )
        }
        val texts = (1..4).map { idx ->
            CloudTranscriptionItem(
                id = "t-$idx",
                text = "Texto $idx",
                recordedAt = "2026-12-20T00:00:00Z",
                updatedAt = "2026-12-20T00:00:00Z",
            )
        }
        val req = CloudSyncPushRequest(vocabulary = vocab, transcriptions = texts)
        val batchesByVocab = req.batches(
            maxBytes = 1024 * 1024,
            maxTotalItems = 100,
            maxVocabularyItems = 2,
            maxTranscriptionItems = 2,
        )
        assertTrue(batchesByVocab.all { it.vocabulary.size <= 2 && it.transcriptions.size <= 2 })
        assertEquals(5, batchesByVocab.sumOf { it.vocabulary.size })
        assertEquals(4, batchesByVocab.sumOf { it.transcriptions.size })

        val batchesByTotal = req.batches(
            maxBytes = 1024 * 1024,
            maxTotalItems = 3,
            maxVocabularyItems = 100,
            maxTranscriptionItems = 100,
        )
        assertEquals(3, batchesByTotal.size)
        assertTrue(batchesByTotal.all { it.vocabulary.size + it.transcriptions.size <= 3 })

        assertEquals(5_000, CloudSyncPushRequest.DEFAULT_MAX_TOTAL_ITEMS)
        assertEquals(3_000, CloudSyncPushRequest.DEFAULT_MAX_VOCABULARY_ITEMS)
        assertEquals(3_000, CloudSyncPushRequest.DEFAULT_MAX_TRANSCRIPTION_ITEMS)
        assertEquals(500, CloudSyncPushRequest.DEFAULT_MAX_PROMPT_ITEMS)
    }

    @Test
    fun pendingAudioRetryStoreEnforcesItemByteAndTtlQuotas() {
        val dir = tempFolder.newFolder("retry-quota")
        var clockMs = 1_700_000_000_000L
        val store = PendingAudioRetryStore(
            directory = dir,
            maxItems = 2,
            maxTotalBytes = 10L,
            maxAgeMillis = 10_000L,
            nowMillis = { clockMs },
        )

        // Item acima do teto total e recusado
        store.save(ByteArray(11) { 1 }, requestId = "too-big")
        assertFalse(store.hasPendingAudio())

        store.save(ByteArray(4) { 1 }, requestId = "r1")
        clockMs += 2_000L
        store.save(ByteArray(4) { 2 }, requestId = "r2")
        assertEquals(2, store.pendingCount())

        // Excede maxItems=2 -> remove r1
        clockMs += 2_000L
        store.save(ByteArray(4) { 3 }, requestId = "r3")
        assertEquals(2, store.pendingCount())
        assertNull(store.load("r1"))
        assertNotNull(store.load("r2"))
        assertNotNull(store.load("r3"))

        // Excede maxTotalBytes=10 (r2=4 + r3=4 + r4=7 = 15, e r3+r4=11 > 10) -> remove r2 e r3
        clockMs += 2_000L
        store.save(ByteArray(7) { 4 }, requestId = "r4")
        assertEquals(1, store.pendingCount())
        assertNull(store.load("r2"))
        assertNull(store.load("r3"))
        assertNotNull(store.load("r4"))

        // TTL expirado -> remove r4
        clockMs += 11_000L
        assertFalse(store.hasPendingAudio())
        assertEquals(0, store.pendingCount())
    }
}
