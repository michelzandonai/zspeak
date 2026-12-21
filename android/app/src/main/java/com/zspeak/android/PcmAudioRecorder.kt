package com.zspeak.android

import android.annotation.SuppressLint
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import android.os.Process
import java.io.ByteArrayOutputStream
import java.util.concurrent.atomic.AtomicBoolean

/** Guarda a gravação uma vez e copia só o intervalo solicitado pela prévia. */
internal class PcmCaptureBuffer(
    private val maxBytes: Int = 16_000 * 2 * 60 * 10,
) : ByteArrayOutputStream(minOf(32_000 * 15, maxBytes)) {
    init { require(maxBytes > 0 && maxBytes % PcmAudioMath.BYTES_PER_SAMPLE == 0) }

    /** Sinaliza a passagem pelo limite uma única vez, mesmo no meio de um bloco do microfone. */
    fun appendChunk(bytes: ByteArray, length: Int): Boolean {
        if (count == maxBytes) return false
        write(bytes, 0, minOf(length, maxBytes - count))
        return count == maxBytes
    }

    fun preview(maxBytes: Int): PcmAudioRecorder.PreviewSnapshot {
        val total = count - count % PcmAudioMath.BYTES_PER_SAMPLE
        val length = minOf(total, maxBytes.coerceAtLeast(0))
        return PcmAudioRecorder.PreviewSnapshot(
            bytes = buf.copyOfRange(total - length, total),
            totalBytes = total,
            truncated = length < total,
        )
    }

    /** Devolve o buffer interno sem duplicar quando o tamanho já coincide. */
    fun consumeBytes(): ByteArray {
        val result = if (count == buf.size) buf else buf.copyOf(count)
        reset()
        return result
    }
}

/** Captura áudio direto do microfone em PCM16LE 16 kHz mono na RAM (zero I/O em disco). */
class PcmAudioRecorder {
    data class PreviewSnapshot(
        val bytes: ByteArray,
        val totalBytes: Int,
        val truncated: Boolean,
    )

    private val isRecording = AtomicBoolean(false)
    private var audioRecord: AudioRecord? = null
    private var readerThread: Thread? = null
    private val outputLock = Any()
    private var outputStream = PcmCaptureBuffer()

    @SuppressLint("MissingPermission")
    fun start(onLimitReached: () -> Unit, onRms: (Float) -> Unit) {
        if (isRecording.get()) return

        val minBuf = AudioRecord.getMinBufferSize(
            PcmAudioMath.SAMPLE_RATE,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT,
        ).coerceAtLeast(3_200)
        val bufferSize = maxOf(minBuf * 2, 4_096)

        val recorder = createRecorder(bufferSize)
            ?: throw IllegalStateException("Não foi possível inicializar o microfone em 16 kHz.")

        synchronized(outputLock) {
            outputStream = PcmCaptureBuffer()
        }

        audioRecord = recorder
        isRecording.set(true)
        recorder.startRecording()

        val thread = Thread({
            Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO)
            val chunk = ByteArray(2_048)
            while (isRecording.get()) {
                val read = recorder.read(chunk, 0, chunk.size)
                if (read > 0) {
                    val full = synchronized(outputLock) { outputStream.appendChunk(chunk, read) }
                    if (full) {
                        onLimitReached()
                        break
                    }
                    onRms(PcmAudioMath.normalizedRms(chunk, read))
                } else if (read < 0) {
                    break
                }
            }
        }, "zspeak-pcm-recorder")
        readerThread = thread
        thread.start()
    }

    fun stop(): ByteArray {
        isRecording.set(false)
        val thread = readerThread
        readerThread = null
        val recorder = audioRecord
        audioRecord = null

        try {
            runCatching { recorder?.stop() }
            runCatching { thread?.join(600) }
        } finally {
            runCatching { recorder?.release() }
        }

        return synchronized(outputLock) {
            val bytes = outputStream.consumeBytes()
            outputStream = PcmCaptureBuffer()
            bytes
        }
    }

    fun cancel() {
        isRecording.set(false)
        val thread = readerThread
        readerThread = null
        val recorder = audioRecord
        audioRecord = null

        try {
            runCatching { recorder?.stop() }
            runCatching { thread?.join(400) }
        } finally {
            runCatching { recorder?.release() }
        }

        synchronized(outputLock) {
            outputStream = PcmCaptureBuffer()
        }
    }

    /** Copia de forma thread-safe a janela mais recente do áudio para prévia ao vivo. */
    fun snapshotForPreview(maxDurationSeconds: Int = 12): PreviewSnapshot {
        val maxBytes = maxDurationSeconds * PcmAudioMath.SAMPLE_RATE * PcmAudioMath.BYTES_PER_SAMPLE
        return synchronized(outputLock) { outputStream.preview(maxBytes) }
    }

    @SuppressLint("MissingPermission")
    private fun createRecorder(bufferSize: Int): AudioRecord? {
        val sources = intArrayOf(
            MediaRecorder.AudioSource.VOICE_RECOGNITION,
            MediaRecorder.AudioSource.MIC,
        )
        for (source in sources) {
            val candidate = runCatching {
                AudioRecord(
                    source,
                    PcmAudioMath.SAMPLE_RATE,
                    AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT,
                    bufferSize,
                )
            }.getOrNull() ?: continue

            if (candidate.state == AudioRecord.STATE_INITIALIZED) {
                return candidate
            }
            candidate.release()
        }
        return null
    }
}
