package com.zspeak.android

import kotlin.math.abs
import kotlin.math.log10
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sqrt

/** Resultado da triagem anti-captura acidental aplicada antes do upload no Android. */
enum class AccidentalCaptureReason {
    TOO_SHORT,
    SILENCE_OR_AMBIENT_NOISE,
}

sealed class AccidentalCaptureDecision {
    data object Valid : AccidentalCaptureDecision()
    data class Discarded(val reason: AccidentalCaptureReason) : AccidentalCaptureDecision()

    val isValid: Boolean get() = this is Valid
}

/**
 * Payload pronto para envio ao endpoint `/v1/transcribe`.
 * Quando `contentType == "audio/mp4"`, `audioFormatHeader` deve ser `null` para o Mac
 * decodificar via container em vez de interpretar como PCM16 bruto.
 */
data class UploadAudioPayload(
    val bytes: ByteArray,
    val offset: Int,
    val length: Int,
    val contentType: String,
    val audioFormatHeader: String?,
)

/**
 * Porta `AccidentalCaptureGuard` do iOS para PCM16LE direto em `ByteArray`
 * (zero cópia para `FloatArray`, evitando pico de RAM em gravações longas).
 */
object AndroidAccidentalCaptureGuard {
    const val MINIMUM_DURATION_SECONDS = 0.35
    const val MINIMUM_PEAK_AMPLITUDE = 0.015f
    const val MINIMUM_ACTIVE_FRAME_RMS = 0.006f
    const val MINIMUM_ACTIVE_FRAMES_COUNT = 3

    fun evaluatePcm16(
        pcmBytes: ByteArray,
        offset: Int = 0,
        length: Int = pcmBytes.size - offset,
        sampleRate: Int = PcmAudioMath.SAMPLE_RATE,
    ): AccidentalCaptureDecision {
        if (sampleRate <= 0) return AccidentalCaptureDecision.Discarded(AccidentalCaptureReason.TOO_SHORT)
        val safeOffset = offset.coerceIn(0, pcmBytes.size)
        val rawLength = length.coerceIn(0, pcmBytes.size - safeOffset)
        val usableBytes = rawLength - (rawLength % PcmAudioMath.BYTES_PER_SAMPLE)
        val sampleCount = usableBytes / PcmAudioMath.BYTES_PER_SAMPLE
        val durationSeconds = sampleCount.toDouble() / sampleRate.toDouble()
        if (durationSeconds < MINIMUM_DURATION_SECONDS) {
            return AccidentalCaptureDecision.Discarded(AccidentalCaptureReason.TOO_SHORT)
        }

        val windowSamples = max(1, (sampleRate * 0.020).toInt())
        val hopSamples = max(1, (sampleRate * 0.010).toInt())
        if (sampleCount < windowSamples) {
            return AccidentalCaptureDecision.Discarded(AccidentalCaptureReason.TOO_SHORT)
        }

        val frameCount = ((sampleCount - windowSamples) / hopSamples) + 1
        val frameRmsValues = FloatArray(frameCount)
        var globalPeak = 0f
        var frameIdx = 0
        var startSample = 0
        while (startSample + windowSamples <= sampleCount) {
            var sumSquares = 0.0
            var bytePos = safeOffset + startSample * PcmAudioMath.BYTES_PER_SAMPLE
            val endBytePos = bytePos + windowSamples * PcmAudioMath.BYTES_PER_SAMPLE
            while (bytePos < endBytePos) {
                val lo = pcmBytes[bytePos].toInt() and 0xFF
                val hi = pcmBytes[bytePos + 1].toInt()
                val sample = ((hi shl 8) or lo).toShort().toFloat() / 32768.0f
                val absVal = abs(sample)
                if (absVal > globalPeak) globalPeak = absVal
                sumSquares += (sample * sample).toDouble()
                bytePos += PcmAudioMath.BYTES_PER_SAMPLE
            }
            frameRmsValues[frameIdx++] = sqrt(sumSquares / windowSamples).toFloat()
            startSample += hopSamples
        }

        if (globalPeak < MINIMUM_PEAK_AMPLITUDE || frameIdx == 0) {
            return AccidentalCaptureDecision.Discarded(AccidentalCaptureReason.SILENCE_OR_AMBIENT_NOISE)
        }

        val sorted = frameRmsValues.copyOf(frameIdx).also { it.sort() }
        val noiseIndex = min(sorted.size - 1, max(0, (sorted.size * 0.20).toInt()))
        val noiseFloor = sorted[noiseIndex]
        val dynamicThreshold = max(MINIMUM_ACTIVE_FRAME_RMS, noiseFloor * 1.65f)
        val strongThreshold = max(MINIMUM_ACTIVE_FRAME_RMS * 2.5f, 0.018f)

        var activeFrames = 0
        var strongFrames = 0
        for (i in 0 until frameIdx) {
            val rms = frameRmsValues[i]
            if (rms >= dynamicThreshold) activeFrames++
            if (rms >= strongThreshold) strongFrames++
        }

        if (activeFrames >= MINIMUM_ACTIVE_FRAMES_COUNT || strongFrames >= MINIMUM_ACTIVE_FRAMES_COUNT) {
            return AccidentalCaptureDecision.Valid
        }
        return AccidentalCaptureDecision.Discarded(AccidentalCaptureReason.SILENCE_OR_AMBIENT_NOISE)
    }
}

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

    /** Aplica ganho adaptativo limitado em PCM16LE retornando nova cópia quando há ganho. */
    fun normalizeForSpeechPcm16(pcmBytes: ByteArray): ByteArray {
        val usableBytes = pcmBytes.size - (pcmBytes.size % BYTES_PER_SAMPLE)
        if (usableBytes <= 0) return pcmBytes
        val gain = computeSpeechGain(pcmBytes, 0, usableBytes) ?: return pcmBytes
        val output = ByteArray(usableBytes)
        applyGain(pcmBytes, output, 0, usableBytes, gain)
        return output
    }

    /**
     * Aplica ganho adaptativo in-place em PCM16LE, eliminando alocação extra de até 19,2 MB
     * em gravações de 10 minutos.
     */
    fun normalizeForSpeechPcm16InPlace(
        pcmBytes: ByteArray,
        offset: Int = 0,
        length: Int = pcmBytes.size - offset,
    ): ByteArray {
        val safeOffset = offset.coerceIn(0, pcmBytes.size)
        val rawLength = length.coerceIn(0, pcmBytes.size - safeOffset)
        val usableBytes = rawLength - (rawLength % BYTES_PER_SAMPLE)
        if (usableBytes <= 0) return pcmBytes
        val gain = computeSpeechGain(pcmBytes, safeOffset, usableBytes) ?: return pcmBytes
        applyGain(pcmBytes, pcmBytes, safeOffset, usableBytes, gain)
        return pcmBytes
    }

    /**
     * Localiza a faixa útil de fala em PCM16LE (sem copiar o buffer) removendo silêncio nas pontas
     * com padding preservado para não cortar ataque/decadência das sílabas.
     */
    fun findSpeechTrimRange(
        pcmBytes: ByteArray,
        sampleRate: Int = SAMPLE_RATE,
        leadingPaddingMs: Int = 120,
        trailingPaddingMs: Int = 180,
    ): IntRange {
        val usableBytes = pcmBytes.size - (pcmBytes.size % BYTES_PER_SAMPLE)
        val sampleCount = usableBytes / BYTES_PER_SAMPLE
        if (sampleRate <= 0 || sampleCount <= 0) return 0 until 0

        val windowSamples = max(1, (sampleRate * 0.020).toInt())
        val hopSamples = max(1, (sampleRate * 0.010).toInt())
        if (sampleCount < windowSamples) return 0 until usableBytes

        val frameCount = ((sampleCount - windowSamples) / hopSamples) + 1
        val frameRms = FloatArray(frameCount)
        var maxRms = 0f
        var frameIdx = 0
        var startSample = 0
        while (startSample + windowSamples <= sampleCount) {
            var sumSquares = 0.0
            var bytePos = startSample * BYTES_PER_SAMPLE
            val endBytePos = bytePos + windowSamples * BYTES_PER_SAMPLE
            while (bytePos < endBytePos) {
                val lo = pcmBytes[bytePos].toInt() and 0xFF
                val hi = pcmBytes[bytePos + 1].toInt()
                val sample = ((hi shl 8) or lo).toShort().toFloat() / 32768.0f
                sumSquares += (sample * sample).toDouble()
                bytePos += BYTES_PER_SAMPLE
            }
            val rms = sqrt(sumSquares / windowSamples).toFloat()
            frameRms[frameIdx++] = rms
            if (rms > maxRms) maxRms = rms
            startSample += hopSamples
        }

        if (maxRms < 0.002f || frameIdx == 0) return 0 until 0

        val sorted = frameRms.copyOf(frameIdx).also { it.sort() }
        val noiseIndex = min(sorted.size - 1, max(0, (sorted.size * 0.20).toInt()))
        val threshold = min(max(0.002f, sorted[noiseIndex] * 3.5f), maxRms * 0.35f)

        var firstActive = -1
        for (i in 0 until frameIdx) {
            val end = min(i + 3, frameIdx)
            var active = 0
            for (j in i until end) if (frameRms[j] >= threshold) active++
            if (active >= 2) {
                firstActive = i
                break
            }
        }
        if (firstActive < 0) return 0 until 0

        var lastActive = firstActive
        for (i in frameIdx - 1 downTo 0) {
            val lower = max(0, i - 2)
            var active = 0
            for (j in lower..i) if (frameRms[j] >= threshold) active++
            if (active >= 2) {
                lastActive = i
                break
            }
        }

        val leadingSamples = (sampleRate.toLong() * leadingPaddingMs / 1000L).toInt()
        val trailingSamples = (sampleRate.toLong() * trailingPaddingMs / 1000L).toInt()
        val trimStartSample = max(0, firstActive * hopSamples - leadingSamples)
        val trimEndSample = min(sampleCount, lastActive * hopSamples + windowSamples + trailingSamples)
        if (trimStartSample >= trimEndSample) return 0 until 0
        return (trimStartSample * BYTES_PER_SAMPLE) until (trimEndSample * BYTES_PER_SAMPLE)
    }

    /**
     * Escolhe AAC `.m4a` quando o encoder retornar arquivo válido e menor que a fatia PCM16;
     * caso contrário cai automaticamente para PCM16 bruto.
     */
    fun chooseUploadPayload(
        pcmBytes: ByteArray,
        offset: Int = 0,
        length: Int = pcmBytes.size - offset,
        m4aEncoder: (ByteArray, Int, Int) -> ByteArray?,
    ): UploadAudioPayload {
        val safeOffset = offset.coerceIn(0, pcmBytes.size)
        val rawLength = length.coerceIn(0, pcmBytes.size - safeOffset)
        val safeLength = rawLength - (rawLength % BYTES_PER_SAMPLE)
        val encoded = if (safeLength > 0) {
            runCatching { m4aEncoder(pcmBytes, safeOffset, safeLength) }.getOrNull()
        } else {
            null
        }
        if (encoded != null && encoded.isNotEmpty() && encoded.size < safeLength) {
            return UploadAudioPayload(
                bytes = encoded,
                offset = 0,
                length = encoded.size,
                contentType = "audio/mp4",
                audioFormatHeader = null,
            )
        }
        return UploadAudioPayload(
            bytes = pcmBytes,
            offset = safeOffset,
            length = safeLength,
            contentType = "application/octet-stream",
            audioFormatHeader = "pcm16le-16000-mono",
        )
    }

    private fun computeSpeechGain(pcmBytes: ByteArray, startOffset: Int, usableBytes: Int): Float? {
        val sampleCount = usableBytes / BYTES_PER_SAMPLE
        var peak = 0f
        var sumSquares = 0.0
        var offset = startOffset
        val endOffset = startOffset + usableBytes
        while (offset < endOffset) {
            val lo = pcmBytes[offset].toInt() and 0xFF
            val hi = pcmBytes[offset + 1].toInt()
            val sample = ((hi shl 8) or lo).toShort().toFloat() / 32768.0f
            val absVal = abs(sample)
            if (absVal > peak) peak = absVal
            sumSquares += (sample * sample).toDouble()
            offset += BYTES_PER_SAMPLE
        }

        val rms = sqrt(sumSquares / sampleCount).toFloat()
        if (peak < 0.006f || rms < 0.002f) return null
        if (rms >= 0.14f || peak >= 0.80f) return null
        val gain = min(4.0f, min(0.80f / peak, 0.14f / rms))
        return gain.takeIf { it > 1.05f }
    }

    private fun applyGain(
        source: ByteArray,
        destination: ByteArray,
        startOffset: Int,
        usableBytes: Int,
        gain: Float,
    ) {
        var readPos = startOffset
        var writePos = if (source === destination) startOffset else 0
        val endOffset = startOffset + usableBytes
        while (readPos < endOffset) {
            val lo = source[readPos].toInt() and 0xFF
            val hi = source[readPos + 1].toInt()
            val raw = ((hi shl 8) or lo).toShort().toFloat()
            val boosted = (raw * gain).toInt().coerceIn(-32767, 32767)
            destination[writePos] = (boosted and 0xFF).toByte()
            destination[writePos + 1] = ((boosted shr 8) and 0xFF).toByte()
            readPos += BYTES_PER_SAMPLE
            writePos += BYTES_PER_SAMPLE
        }
    }
}

/** Executa chamada com retry automático limitado para erros transitórios. */
internal fun <T> executeWithTransientRetry(
    retryDelaysMs: List<Long> = listOf(600L, 1_500L),
    shouldContinue: () -> Boolean = { true },
    isRetryable: (Exception) -> Boolean,
    sleep: (Long) -> Unit = Thread::sleep,
    block: () -> T,
): T {
    var attempt = 0
    while (true) {
        try {
            return block()
        } catch (e: Exception) {
            val hasNext = attempt < retryDelaysMs.size && isRetryable(e) && shouldContinue()
            if (!hasNext) throw e
            sleep(retryDelaysMs[attempt])
            if (!shouldContinue()) throw e
            attempt++
        }
    }
}
