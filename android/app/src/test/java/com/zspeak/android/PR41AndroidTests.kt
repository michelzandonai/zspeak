package com.zspeak.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import kotlin.math.PI
import kotlin.math.sin

class PR41AndroidTests {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private fun sinePcm16(
        sampleCount: Int,
        amplitude: Double = 0.25,
        freqHz: Double = 440.0,
        sampleRate: Int = PcmAudioMath.SAMPLE_RATE,
    ): ByteArray {
        val bytes = ByteArray(sampleCount * 2)
        for (i in 0 until sampleCount) {
            val s = (sin(2.0 * PI * freqHz * i / sampleRate) * amplitude * 32767.0)
                .toInt()
                .coerceIn(-32767, 32767)
            bytes[i * 2] = (s and 0xFF).toByte()
            bytes[i * 2 + 1] = ((s shr 8) and 0xFF).toByte()
        }
        return bytes
    }

    @Test
    fun accidentalCaptureGuardRejectsShortSilenceClickAndAcceptsSpeech() {
        val tooShort = sinePcm16(sampleCount = 3_200) // 0.2s
        assertEquals(
            AccidentalCaptureDecision.Discarded(AccidentalCaptureReason.TOO_SHORT),
            AndroidAccidentalCaptureGuard.evaluatePcm16(tooShort),
        )

        val silence = ByteArray(16_000 * 2) // 1.0s de silêncio
        assertEquals(
            AccidentalCaptureDecision.Discarded(AccidentalCaptureReason.SILENCE_OR_AMBIENT_NOISE),
            AndroidAccidentalCaptureGuard.evaluatePcm16(silence),
        )

        val click = ByteArray(16_000 * 2)
        click[2_000] = 0x00
        click[2_001] = 0x60 // pico único impulsivo (~0.75)
        assertEquals(
            AccidentalCaptureDecision.Discarded(AccidentalCaptureReason.SILENCE_OR_AMBIENT_NOISE),
            AndroidAccidentalCaptureGuard.evaluatePcm16(click),
        )

        val speech = sinePcm16(sampleCount = 16_000, amplitude = 0.20)
        assertEquals(AccidentalCaptureDecision.Valid, AndroidAccidentalCaptureGuard.evaluatePcm16(speech))
    }

    @Test
    fun normalizeInPlaceMatchesCopyWithoutExtraAllocation() {
        val quiet = sinePcm16(sampleCount = 4_000, amplitude = 0.025)
        val expected = PcmAudioMath.normalizeForSpeechPcm16(quiet)
        val inPlace = quiet.copyOf()
        val returned = PcmAudioMath.normalizeForSpeechPcm16InPlace(inPlace)
        assertTrue(returned === inPlace)
        assertTrue(expected.contentEquals(inPlace))
    }

    @Test
    fun findSpeechTrimRangeRemovesOuterSilenceWithPadding() {
        val leadSilence = ByteArray(16_000 * 2) // 1.0s
        val speech = sinePcm16(sampleCount = 8_000, amplitude = 0.25) // 0.5s
        val tailSilence = ByteArray(16_000 * 2) // 1.0s
        val combined = leadSilence + speech + tailSilence

        val range = PcmAudioMath.findSpeechTrimRange(combined)
        assertFalse(range.isEmpty())
        val trimmedLen = range.last - range.first + 1
        assertTrue("Esperado trim significativo (< 48k), veio $trimmedLen", trimmedLen < 48_000)
        assertTrue("Esperado preservar fala (>= 16k), veio $trimmedLen", trimmedLen >= 16_000)
    }

    @Test
    fun chooseUploadPayloadUsesM4aWhenSmallerAndFallsBackToPcm16() {
        val pcm = sinePcm16(sampleCount = 16_000)
        val m4a = ByteArray(4_000) { 0x42 }

        val compressed = PcmAudioMath.chooseUploadPayload(pcm) { _, _, _ -> m4a }
        assertEquals("audio/mp4", compressed.contentType)
        assertNull(compressed.audioFormatHeader)
        assertEquals(4_000, compressed.length)

        val fallbackNull = PcmAudioMath.chooseUploadPayload(pcm) { _, _, _ -> null }
        assertEquals("application/octet-stream", fallbackNull.contentType)
        assertEquals("pcm16le-16000-mono", fallbackNull.audioFormatHeader)
        assertEquals(pcm.size, fallbackNull.length)

        val fallbackBigger = PcmAudioMath.chooseUploadPayload(pcm) { _, _, _ -> ByteArray(pcm.size + 10) }
        assertEquals("application/octet-stream", fallbackBigger.contentType)
        assertEquals("pcm16le-16000-mono", fallbackBigger.audioFormatHeader)

        val fallbackThrow = PcmAudioMath.chooseUploadPayload(pcm) { _, _, _ -> error("codec fail") }
        assertEquals("application/octet-stream", fallbackThrow.contentType)
        assertEquals("pcm16le-16000-mono", fallbackThrow.audioFormatHeader)
    }

    @Test
    fun executeWithTransientRetryRetriesOnlyTransientErrorsUpToLimit() {
        var attempts = 0
        val slept = mutableListOf<Long>()
        val result = executeWithTransientRetry(
            retryDelaysMs = listOf(10L, 20L),
            isRetryable = { it is ZSpeakApiException.NetworkError || (it is ZSpeakApiException.ServerError && it.isTransient) },
            sleep = { slept.add(it) },
        ) {
            attempts++
            if (attempts == 1) throw ZSpeakApiException.NetworkError("reset")
            if (attempts == 2) throw ZSpeakApiException.ServerError("busy", statusCode = 503)
            "ok"
        }
        assertEquals("ok", result)
        assertEquals(3, attempts)
        assertEquals(listOf(10L, 20L), slept)

        var authAttempts = 0
        val authErr = runCatching {
            executeWithTransientRetry(
                retryDelaysMs = listOf(10L, 20L),
                isRetryable = { it is ZSpeakApiException.NetworkError || (it is ZSpeakApiException.ServerError && it.isTransient) },
                sleep = {},
            ) {
                authAttempts++
                throw ZSpeakApiException.Unauthorized()
            }
        }.exceptionOrNull()
        assertTrue(authErr is ZSpeakApiException.Unauthorized)
        assertEquals(1, authAttempts)
    }

    @Test
    fun normalizerProtectsHardLiteralsInArtifactsAndTechnicalAliases() {
        val raw = "use `a PI`, https://exemplo.com/kubernetes/de de, /tmp/redis/pulo request e olamundo `olamundo` mas a PI em kubernetes via VMCP"
        val out = AndroidPTBRTextNormalizer.normalize(raw, capitalizeSentences = false)
        assertTrue(out.contains("`a PI`"))
        assertTrue(out.contains("https://exemplo.com/kubernetes/de"))
        assertTrue(out.contains("/tmp/redis/pulo"))
        assertTrue(out.contains("`olamundo`"))
        assertTrue(out.contains("Olá mundo"))
        assertTrue(out.contains("mas a API em Kubernetes via MCP"))
    }

    @Test
    fun historyStoreCachesHasItemsAndInvalidatesOnAppendAndClear() {
        val dir = tempFolder.newFolder("history-cache")
        val store = TranscriptionHistoryStore(dir)
        assertFalse(store.hasItems())
        assertFalse(store.hasItems())

        val id = store.append(text = "primeira fala")
        assertNotNull(id)
        assertTrue(store.hasItems())
        assertTrue(store.hasItems())

        store.clearAll()
        assertFalse(store.hasItems())
    }

    @Test
    fun aacEncoderDeadlineScalesWithDurationAndIsBounded() {
        assertEquals(5_000L, AndroidAacEncoder.computeMaxEncodeDurationMs(0, 16_000))
        assertEquals(5_250L, AndroidAacEncoder.computeMaxEncodeDurationMs(32_000, 16_000))
        assertEquals(20_000L, AndroidAacEncoder.computeMaxEncodeDurationMs(32_000 * 60, 16_000))
        assertEquals(45_000L, AndroidAacEncoder.computeMaxEncodeDurationMs(32_000 * 600, 16_000))
    }
}
