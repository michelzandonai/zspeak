package com.zspeak.android

import android.view.inputmethod.EditorInfo
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class TranscriptionHistoryStoreTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    @Test
    fun pendingEntrySurvivesHistoryLimitUntilAcknowledged() {
        val id = java.util.UUID.randomUUID().toString()
        var pending = setOf(id)
        val store = TranscriptionHistoryStore(tempFolder.newFolder("pending"), maxItems = 1) { pending }
        store.append(id = id, text = "Pendente", timestampEpochSeconds = 1.0)
        store.append(text = "Segundo", timestampEpochSeconds = 2.0)
        assertEquals(listOf("Segundo", "Pendente"), store.page(0, 10).items.map { it.text })
        pending = emptySet()
        store.append(text = "Terceiro", timestampEpochSeconds = 3.0)
        assertEquals(listOf("Terceiro"), store.page(0, 10).items.map { it.text })
    }

    @Test
    fun `500 entries merge by identity and preserve newer deletions in either order`() {
        val existing = (1..500).map {
            TranscriptionHistoryItem(id = "id-$it", text = "Ditado $it", timestampEpochSeconds = it.toDouble())
        }
        val latest = existing.last()
        val deleted = latest.copy(deletedAtEpochSeconds = 512.0, updatedAtEpochSeconds = 512.0)
        val stale = latest.copy(processingMs = 15, updatedAtEpochSeconds = 511.0)
        val repeated = latest.copy(id = "id-501", timestampEpochSeconds = 501.0)
        val merged = TranscriptionHistoryStore.mergeUniqueNewestFirst(existing, listOf(deleted, stale, repeated))
        assertEquals(501, merged.size)
        assertEquals(repeated, merged.first())
        assertEquals(deleted, merged[1])
        val reversed = TranscriptionHistoryStore.mergeUniqueNewestFirst(listOf(stale), listOf(deleted))
        assertEquals(listOf(deleted), reversed)
        val tie = stale.copy(updatedAtEpochSeconds = 512.0)
        assertEquals(listOf(deleted), TranscriptionHistoryStore.mergeUniqueNewestFirst(listOf(deleted), listOf(tie)))
    }

    @Test
    fun `persists newest first, deduplicates, and paginates`() {
        val dir = tempFolder.newFolder("history")
        val store = TranscriptionHistoryStore(directory = dir, maxItems = 100)

        for (i in 1..25) {
            store.append(
                id = "item-$i",
                text = "Transcrição número $i",
                timestampEpochSeconds = 1_700_000_000.0 + i,
                durationSeconds = 1.5,
                processingMs = 50 + i,
                sourceApp = "WhatsApp",
            )
        }

        // Atualiza mesmo ID sem duplicar
        store.append(
            id = "item-25",
            text = "Transcrição número 25",
            timestampEpochSeconds = 1_700_000_025.0,
            durationSeconds = 2.0,
            processingMs = 99,
            sourceApp = "WhatsApp",
        )

        val reloaded = TranscriptionHistoryStore(directory = dir, maxItems = 100)
        val page1 = reloaded.page(offset = 0, limit = 20)
        assertEquals(25, page1.total)
        assertTrue(page1.hasMore)
        assertEquals(20, page1.items.size)
        assertEquals("item-25", page1.items.first().id)
        assertEquals(99, page1.items.first().processingMs)

        val page2 = reloaded.page(offset = 20, limit = 20)
        assertFalse(page2.hasMore)
        assertEquals(5, page2.items.size)
        assertEquals("item-1", page2.items.last().id)
    }

    @Test
    fun `seeds from last text only when store is empty and formats single line preview`() {
        val dir = tempFolder.newFolder("seed")
        val store = TranscriptionHistoryStore(directory = dir)
        assertFalse(store.hasItems())

        store.seedFromLastTextIfEmpty("Primeira\n  linha\tcompleta", latencyMs = 88)
        assertTrue(store.hasItems())

        val page = store.page(offset = 0, limit = 10)
        assertEquals(1, page.total)
        assertEquals("Primeira linha completa", page.items.first().singleLinePreview())
        assertEquals(88, page.items.first().processingMs)

        // Novo append não é descartado nem duplicado pelo seed
        store.append(
            id = "req-new",
            text = "Segunda gravação",
            timestampEpochSeconds = System.currentTimeMillis() / 1000.0 + 30.0,
        )
        assertEquals(2, store.page(offset = 0, limit = 10).total)
    }

    @Test
    fun `submit action resolver selects actionable editor actions and skips none`() {
        assertEquals(
            EditorInfo.IME_ACTION_SEND,
            SubmitActionResolver.resolveActionId(EditorInfo.IME_ACTION_SEND),
        )
        assertEquals(
            EditorInfo.IME_ACTION_SEARCH,
            SubmitActionResolver.resolveActionId(EditorInfo.IME_ACTION_SEARCH),
        )
        assertEquals(
            EditorInfo.IME_ACTION_GO,
            SubmitActionResolver.resolveActionId(EditorInfo.IME_ACTION_GO),
        )
        assertEquals(
            EditorInfo.IME_ACTION_DONE,
            SubmitActionResolver.resolveActionId(EditorInfo.IME_ACTION_DONE),
        )
        assertNull(SubmitActionResolver.resolveActionId(EditorInfo.IME_ACTION_NONE))
        assertNull(SubmitActionResolver.resolveActionId(EditorInfo.IME_ACTION_UNSPECIFIED))
    }
}
