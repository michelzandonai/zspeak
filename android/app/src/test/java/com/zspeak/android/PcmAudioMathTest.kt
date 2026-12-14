package com.zspeak.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class PcmAudioMathTest {
    @Test
    fun previewCopiesOnlyTailAndStopsExactlyAtLimitOnce() {
        val buffer = PcmCaptureBuffer(maxBytes = 20)
        val block = ByteArray(12) { it.toByte() }
        org.junit.Assert.assertFalse(buffer.appendChunk(block, block.size))
        org.junit.Assert.assertTrue(buffer.appendChunk(block, block.size))
        org.junit.Assert.assertFalse(buffer.appendChunk(block, block.size))
        val preview = buffer.preview(6)
        org.junit.Assert.assertEquals(20, preview.totalBytes)
        org.junit.Assert.assertTrue(preview.truncated)
        org.junit.Assert.assertArrayEquals(byteArrayOf(2, 3, 4, 5, 6, 7), preview.bytes)
        org.junit.Assert.assertEquals(20, buffer.toByteArray().size)
    }

    @Test
    fun tenMinutesOfPcmHaveOneLimitEventAndAConstantPreviewWindow() {
        val buffer = PcmCaptureBuffer()
        val block = ByteArray(32_000)
        repeat(599) { org.junit.Assert.assertFalse(buffer.appendChunk(block, block.size)) }
        org.junit.Assert.assertTrue(buffer.appendChunk(block, block.size))
        org.junit.Assert.assertFalse(buffer.appendChunk(block, block.size))
        val preview = buffer.preview(384_000)
        org.junit.Assert.assertEquals(19_200_000, preview.totalBytes)
        org.junit.Assert.assertEquals(384_000, preview.bytes.size)
    }


    @Test
    fun normalizedRmsHandlesSilencePeakAndOddBytes() {
        assertEquals(0f, PcmAudioMath.normalizedRms(byteArrayOf()), 0.0001f)
        assertEquals(0f, PcmAudioMath.normalizedRms(byteArrayOf(0x00, 0x00, 0x00, 0x00)), 0.0001f)
        assertEquals(0f, PcmAudioMath.normalizedRms(byteArrayOf(0x7F)), 0.0001f)

        // Ruído ambiente leve (~0.005 ≈ -46 dBFS, int16 = 164 = 0xA4, 0x00) fica zerado abaixo de -42 dBFS
        val roomNoise = byteArrayOf(0xA4.toByte(), 0x00, 0xA4.toByte(), 0x00)
        assertEquals(0f, PcmAudioMath.normalizedRms(roomNoise), 0.0001f)

        // Fala normal (~0.08 ≈ -22 dBFS, int16 = 2621 = 0x3D, 0x0A) fica expressiva sem bater no teto
        val speechLo = (2621 and 0xFF).toByte()
        val speechHi = ((2621 shr 8) and 0xFF).toByte()
        val normalSpeech = byteArrayOf(speechLo, speechHi, speechLo, speechHi)
        val normalRms = PcmAudioMath.normalizedRms(normalSpeech)
        assertTrue("Esperado RMS moderado (0.45..0.70), obtido $normalRms", normalRms in 0.45f..0.70f)

        // Pico alto 16384 (~0.5 ≈ -6 dBFS) chega próximo do teto
        val halfScale = byteArrayOf(0x00, 0x40, 0x00, 0x40)
        val rms = PcmAudioMath.normalizedRms(halfScale)
        assertTrue("Esperado RMS alto (>=0.95), obtido $rms", rms >= 0.95f && rms <= 1.0f)
    }

    @Test
    fun durationSecondsCalculatesCorrectlyAt16kMono() {
        assertEquals(0.0, PcmAudioMath.durationSeconds(0), 0.0001)
        assertEquals(1.0, PcmAudioMath.durationSeconds(32_000), 0.0001)
        assertEquals(0.5, PcmAudioMath.durationSeconds(16_000), 0.0001)
    }

    @Test
    fun normalizeForSpeechPcm16BoostsQuietVoiceAndPreservesSilence() {
        // Silêncio puro permanece inalterado
        val silence = byteArrayOf(0x02, 0x00, -0x02, -0x01, 0x01, 0x00, 0x00, 0x00)
        val silenceOut = PcmAudioMath.normalizeForSpeechPcm16(silence)
        assertEquals(0x02.toByte(), silenceOut[0])

        // Voz baixa (~0.025 -> int16 = 819) recebe ganho limitado (máx. 4x) sem clipping
        val quietSample: Short = 819
        val lo = (quietSample.toInt() and 0xFF).toByte()
        val hi = ((quietSample.toInt() shr 8) and 0xFF).toByte()
        val quiet = byteArrayOf(lo, hi, lo, hi, lo, hi, lo, hi)
        val boosted = PcmAudioMath.normalizeForSpeechPcm16(quiet)
        val outSample = ((boosted[1].toInt() shl 8) or (boosted[0].toInt() and 0xFF)).toShort()
        assertTrue("Esperado boost >= 3x ($outSample)", outSample >= 2457)
        assertTrue("Sem clipping ($outSample)", outSample < 26214)
    }
}
