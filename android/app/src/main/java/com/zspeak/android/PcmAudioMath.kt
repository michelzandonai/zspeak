package com.zspeak.android

import kotlin.math.log10
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sqrt

/** Funções puras para áudio PCM16 little-endian 16 kHz mono. */
object PcmAudioMath {
    const val SAMPLE_RATE = 16_000
    const val BYTES_PER_SAMPLE = 2

    /** Calcula RMS normalizado em curva logarítmica dBFS `[0f, 1f]` para voz à distância. */
    fun normalizedRms(pcmBytes: ByteArray, length: Int = pcmBytes.size): Float {
        val usableBytes = min(length, pcmBytes.size) - (min(length, pcmBytes.size) % BYTES_PER_SAMPLE)
        if (usableBytes <= 0) return 0f

        val sampleCount = usableBytes / BYTES_PER_SAMPLE
        var sumSquares = 0.0
        var offset = 0
        while (offset < usableBytes) {
            val lo = pcmBytes[offset].toInt() and 0xFF
            val hi = pcmBytes[offset + 1].toInt()
            val sample = ((hi shl 8) or lo).toShort().toFloat() / 32768.0f
            sumSquares += (sample * sample).toDouble()
            offset += BYTES_PER_SAMPLE
        }

        val rms = sqrt(sumSquares / sampleCount)
        if (rms <= 0.002) return 0f
        val db = 20.0 * log10(rms)
        return max(0.0, min(1.0, (db + 42.0) / 36.0)).toFloat()
    }

    fun durationSeconds(byteCount: Int): Double {
        if (byteCount <= 0) return 0.0
        val samples = byteCount / BYTES_PER_SAMPLE
        return samples.toDouble() / SAMPLE_RATE.toDouble()
    }

    /** Aplica ganho adaptativo limitado em PCM16LE para voz mais distante sem amplificar silêncio. */
    fun normalizeForSpeechPcm16(pcmBytes: ByteArray): ByteArray {
        val usableBytes = pcmBytes.size - (pcmBytes.size % BYTES_PER_SAMPLE)
        if (usableBytes <= 0) return pcmBytes

        val sampleCount = usableBytes / BYTES_PER_SAMPLE
        var peak = 0f
        var sumSquares = 0.0
        var offset = 0
        while (offset < usableBytes) {
            val lo = pcmBytes[offset].toInt() and 0xFF
            val hi = pcmBytes[offset + 1].toInt()
            val sample = ((hi shl 8) or lo).toShort().toFloat() / 32768.0f
            val absVal = kotlin.math.abs(sample)
            if (absVal > peak) peak = absVal
            sumSquares += (sample * sample).toDouble()
            offset += BYTES_PER_SAMPLE
        }

        val rms = sqrt(sumSquares / sampleCount).toFloat()
        if (peak < 0.006f || rms < 0.002f) return pcmBytes
        if (rms >= 0.14f || peak >= 0.80f) return pcmBytes

        val gain = min(4.0f, min(0.80f / peak, 0.14f / rms))
        if (gain <= 1.05f) return pcmBytes

        val output = ByteArray(usableBytes)
        offset = 0
        while (offset < usableBytes) {
            val lo = pcmBytes[offset].toInt() and 0xFF
            val hi = pcmBytes[offset + 1].toInt()
            val raw = ((hi shl 8) or lo).toShort().toFloat()
            val boosted = (raw * gain).toInt().coerceIn(-32767, 32767)
            output[offset] = (boosted and 0xFF).toByte()
            output[offset + 1] = ((boosted shr 8) and 0xFF).toByte()
            offset += BYTES_PER_SAMPLE
        }
        return output
    }
}
