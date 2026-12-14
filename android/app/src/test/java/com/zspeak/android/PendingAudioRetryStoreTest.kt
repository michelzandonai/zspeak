package com.zspeak.android

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.file.Files

class PendingAudioRetryStoreTest {

    @get:org.junit.Rule
    val temporaryFolder = org.junit.rules.TemporaryFolder()

    @Test
    fun newRecordingsAndLateResultsNeverEraseAnotherRequestOrAccount() {
        val dir = temporaryFolder.newFolder("queue")
        var owner = "A"
        val store = PendingAudioRetryStore(dir) { owner }
        java.io.File(dir, "pending_retry.pcm").writeBytes(byteArrayOf(1, 2))
        java.io.File(dir, "pending_retry.meta").writeText("first\n1\nOffline")
        store.migrateLegacyAudio()
        store.save(byteArrayOf(3, 4), "second")
        assertEquals(2, store.pendingCount())
        owner = "B"
        assertFalse(store.hasPendingAudio())
        store.save(byteArrayOf(5, 6), "third")
        store.clear("second")
        owner = "A"
        assertArrayEquals(byteArrayOf(3, 4), store.load("second"))
        store.clear("second")
        assertEquals("first", store.metadata()?.requestId)
        assertArrayEquals(byteArrayOf(1, 2), store.load("first"))
        owner = "B"
        assertArrayEquals(byteArrayOf(5, 6), store.load())
    }

    @Test
    fun savesUpdatesErrorLoadsAndClearsAtomically() {
        val tempDir = Files.createTempDirectory("zspeak-retry-test").toFile()
        try {
            val store = PendingAudioRetryStore(tempDir)
            assertFalse(store.hasPendingAudio())
            assertNull(store.load())
            assertNull(store.metadata())

            val pcm = byteArrayOf(0x01, 0x02, 0x03, 0x04, 0x05, 0x06)
            store.save(
                pcmBytes = pcm,
                requestId = "req-android-1",
                durationSeconds = 42.3,
                errorMessage = "Sem internet",
            )

            assertTrue(store.hasPendingAudio())
            assertArrayEquals(pcm, store.load())
            val meta = store.metadata()
            assertNotNull(meta)
            assertEquals("req-android-1", meta?.requestId)
            assertEquals(42.3, meta?.durationSeconds ?: 0.0, 0.01)
            assertEquals("Sem internet", meta?.errorMessage)
            assertEquals("Reenviar 42s", store.formattedDurationLabel())

            store.updateError("Timeout no Mac")
            assertEquals("Timeout no Mac", store.metadata()?.errorMessage)

            // Reinstância do store lê os mesmos arquivos em disco
            val reloaded = PendingAudioRetryStore(tempDir)
            assertTrue(reloaded.hasPendingAudio())
            assertArrayEquals(pcm, reloaded.load())
            assertEquals("Timeout no Mac", reloaded.metadata()?.errorMessage)

            reloaded.clear()
            assertFalse(reloaded.hasPendingAudio())
            assertNull(reloaded.load())
            assertNull(reloaded.metadata())
        } finally {
            tempDir.deleteRecursively()
        }
    }
}
