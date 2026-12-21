package com.zspeak.android

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaMuxer
import java.io.File
import java.util.UUID

/**
 * Codifica fatia PCM16LE 16 kHz mono em `.m4a` (AAC-LC 32 kbps) para reduzir ~8x a banda
 * no upload final. Retorna `null` em qualquer erro para o chamador cair em PCM16 sem perda.
 */
object AndroidAacEncoder {
    private const val MIME_AAC = MediaFormat.MIMETYPE_AUDIO_AAC
    private const val DEFAULT_BITRATE = 32_000
    private const val TIMEOUT_US = 10_000L
    private const val MIN_ENCODE_DEADLINE_MS = 5_000L
    private const val MAX_ENCODE_DEADLINE_MS = 45_000L

    /** Deadline proporcional à duração do áudio (5s..45s) para evitar travar o worker se codec OEM não emitir EOS. */
    internal fun computeMaxEncodeDurationMs(usableLengthBytes: Int, sampleRate: Int): Long {
        if (usableLengthBytes <= 0 || sampleRate <= 0) return MIN_ENCODE_DEADLINE_MS
        val audioDurationMs = ((usableLengthBytes / PcmAudioMath.BYTES_PER_SAMPLE).toLong() * 1_000L) / sampleRate.toLong()
        return (audioDurationMs / 4L + MIN_ENCODE_DEADLINE_MS).coerceIn(MIN_ENCODE_DEADLINE_MS, MAX_ENCODE_DEADLINE_MS)
    }

    fun encodePcm16ToM4a(
        cacheDir: File,
        pcmBytes: ByteArray,
        offset: Int = 0,
        length: Int = pcmBytes.size - offset,
        sampleRate: Int = PcmAudioMath.SAMPLE_RATE,
        bitRate: Int = DEFAULT_BITRATE,
    ): ByteArray? {
        val safeOffset = offset.coerceIn(0, pcmBytes.size)
        val rawLength = length.coerceIn(0, pcmBytes.size - safeOffset)
        val usableLength = rawLength - (rawLength % PcmAudioMath.BYTES_PER_SAMPLE)
        if (usableLength < 3_200 || sampleRate <= 0) return null

        val tempFile = File(cacheDir, "zspeak-upload-${UUID.randomUUID()}.m4a")
        var codec: MediaCodec? = null
        var muxer: MediaMuxer? = null
        var muxerStarted = false

        return try {
            val format = MediaFormat.createAudioFormat(MIME_AAC, sampleRate, 1).apply {
                setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
                setInteger(MediaFormat.KEY_BIT_RATE, bitRate)
                setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 16_384)
            }
            codec = MediaCodec.createEncoderByType(MIME_AAC)
            codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            codec.start()

            muxer = MediaMuxer(tempFile.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            val bufferInfo = MediaCodec.BufferInfo()
            val endPos = safeOffset + usableLength
            var readPos = safeOffset
            var inputDone = false
            var outputDone = false
            var trackIndex = -1
            var totalSamplesQueued = 0L
            val startedNanos = System.nanoTime()
            val maxDurationNanos = computeMaxEncodeDurationMs(usableLength, sampleRate) * 1_000_000L

            while (!outputDone) {
                if (System.nanoTime() - startedNanos >= maxDurationNanos) return null
                if (!inputDone) {
                    val inputIndex = codec.dequeueInputBuffer(TIMEOUT_US)
                    if (inputIndex >= 0) {
                        val inputBuffer = codec.getInputBuffer(inputIndex)
                        if (inputBuffer == null) return null
                        inputBuffer.clear()
                        val remaining = endPos - readPos
                        if (remaining <= 0) {
                            codec.queueInputBuffer(
                                inputIndex,
                                0,
                                0,
                                (totalSamplesQueued * 1_000_000L) / sampleRate,
                                MediaCodec.BUFFER_FLAG_END_OF_STREAM,
                            )
                            inputDone = true
                        } else {
                            val chunkSize = minOf(remaining, inputBuffer.capacity())
                            val alignedChunk = chunkSize - (chunkSize % PcmAudioMath.BYTES_PER_SAMPLE)
                            if (alignedChunk <= 0) return null
                            val ptsUs = (totalSamplesQueued * 1_000_000L) / sampleRate
                            inputBuffer.put(pcmBytes, readPos, alignedChunk)
                            codec.queueInputBuffer(inputIndex, 0, alignedChunk, ptsUs, 0)
                            readPos += alignedChunk
                            totalSamplesQueued += (alignedChunk / PcmAudioMath.BYTES_PER_SAMPLE).toLong()
                        }
                    }
                }

                val outputIndex = codec.dequeueOutputBuffer(bufferInfo, TIMEOUT_US)
                when {
                    outputIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        if (muxerStarted) return null
                        trackIndex = muxer.addTrack(codec.outputFormat)
                        muxer.start()
                        muxerStarted = true
                    }
                    outputIndex >= 0 -> {
                        val outputBuffer = codec.getOutputBuffer(outputIndex)
                        if (outputBuffer != null &&
                            bufferInfo.size > 0 &&
                            (bufferInfo.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0 &&
                            muxerStarted
                        ) {
                            outputBuffer.position(bufferInfo.offset)
                            outputBuffer.limit(bufferInfo.offset + bufferInfo.size)
                            muxer.writeSampleData(trackIndex, outputBuffer, bufferInfo)
                        }
                        if ((bufferInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                            outputDone = true
                        }
                        codec.releaseOutputBuffer(outputIndex, false)
                    }
                }
            }

            if (!muxerStarted) return null
            muxer.stop()
            muxerStarted = false
            tempFile.takeIf { it.exists() && it.length() > 0L }?.readBytes()
        } catch (_: Throwable) {
            null
        } finally {
            if (muxerStarted) runCatching { muxer?.stop() }
            runCatching { muxer?.release() }
            runCatching { codec?.stop() }
            runCatching { codec?.release() }
            runCatching { tempFile.delete() }
        }
    }
}
