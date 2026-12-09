package com.zspeak.android

import android.annotation.SuppressLint
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import android.os.Process
import java.io.ByteArrayOutputStream
import java.util.concurrent.atomic.AtomicBoolean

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
    private var outputStream = ByteArrayOutputStream(32_000 * 10)

    @SuppressLint("MissingPermission")
    fun start(onRms: (Float) -> Unit) {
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
            outputStream = ByteArrayOutputStream(32_000 * 15)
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
                    synchronized(outputLock) {
                        if (outputStream.size() < MAX_AUDIO_BYTES) {
                            outputStream.write(chunk, 0, read)
                        }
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
            val bytes = outputStream.toByteArray()
            outputStream.reset()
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
            outputStream.reset()
        }
    }

    /** Copia de forma thread-safe a janela mais recente do áudio para prévia ao vivo. */
    fun snapshotForPreview(maxDurationSeconds: Int = 12): PreviewSnapshot {
        val maxBytes = maxDurationSeconds * PcmAudioMath.SAMPLE_RATE * PcmAudioMath.BYTES_PER_SAMPLE
        val full = synchronized(outputLock) {
            outputStream.toByteArray()
        }
        val alignedTotal = full.size - (full.size % PcmAudioMath.BYTES_PER_SAMPLE)
        if (alignedTotal <= 0) {
            return PreviewSnapshot(byteArrayOf(), totalBytes = 0, truncated = false)
        }
        if (alignedTotal <= maxBytes) {
            return PreviewSnapshot(
                bytes = if (alignedTotal == full.size) full else full.copyOf(alignedTotal),
                totalBytes = alignedTotal,
                truncated = false,
            )
        }
        val start = alignedTotal - maxBytes
        return PreviewSnapshot(
            bytes = full.copyOfRange(start, alignedTotal),
            totalBytes = alignedTotal,
            truncated = true,
        )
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

    companion object {
        // Limite de 10 minutos a 16 kHz PCM16 mono (~19.2 MB).
        private const val MAX_AUDIO_BYTES = 16_000 * 2 * 60 * 10
    }
}
