package com.zspeak.android

import java.io.File
import java.util.UUID
import kotlin.math.roundToInt

/** Metadados da última gravação preservada para reenvio em caso de falha na transcrição. */
data class PendingRetryMetadata(
    val requestId: String,
    val durationSeconds: Double,
    val errorMessage: String?,
)

/** Armazena em disco o último áudio PCM16LE não transcrito para evitar perda em falhas de rede/servidor. */
class PendingAudioRetryStore(private val directory: File) {

    private val audioFile = File(directory, AUDIO_FILE_NAME)
    private val metaFile = File(directory, META_FILE_NAME)
    private val lock = Any()

    fun hasPendingAudio(): Boolean = synchronized(lock) {
        audioFile.exists() && audioFile.length() > 0L
    }

    fun metadata(): PendingRetryMetadata? = synchronized(lock) {
        if (!audioFile.exists() || audioFile.length() <= 0L) {
            return null
        }
        val lines = runCatching { metaFile.readLines(Charsets.UTF_8) }.getOrNull().orEmpty()
        val requestId = lines.getOrNull(0)?.takeIf { it.isNotBlank() } ?: UUID.randomUUID().toString()
        val fallbackDuration = audioFile.length().toDouble() / 2.0 / PcmAudioMath.SAMPLE_RATE.toDouble()
        val duration = lines.getOrNull(1)?.toDoubleOrNull()?.takeIf { it > 0.0 } ?: fallbackDuration
        val error = lines.getOrNull(2)?.takeIf { it.isNotBlank() }
        PendingRetryMetadata(
            requestId = requestId,
            durationSeconds = duration,
            errorMessage = error,
        )
    }

    fun save(
        pcmBytes: ByteArray,
        requestId: String = UUID.randomUUID().toString(),
        durationSeconds: Double = PcmAudioMath.durationSeconds(pcmBytes.size),
        errorMessage: String? = null,
    ) {
        if (pcmBytes.isEmpty()) return
        synchronized(lock) {
            directory.mkdirs()
            val tmpFile = File(directory, "$AUDIO_FILE_NAME.tmp")
            tmpFile.writeBytes(pcmBytes)
            if (audioFile.exists()) {
                audioFile.delete()
            }
            if (!tmpFile.renameTo(audioFile)) {
                audioFile.writeBytes(pcmBytes)
                tmpFile.delete()
            }
            writeMetaLocked(requestId, durationSeconds, errorMessage)
        }
    }

    fun updateError(errorMessage: String?) {
        synchronized(lock) {
            val current = metadata() ?: return
            writeMetaLocked(current.requestId, current.durationSeconds, errorMessage)
        }
    }

    fun load(): ByteArray? = synchronized(lock) {
        if (!audioFile.exists() || audioFile.length() <= 0L) return null
        runCatching { audioFile.readBytes() }.getOrNull()?.takeIf { it.isNotEmpty() }
    }

    fun clear() {
        synchronized(lock) {
            runCatching { audioFile.delete() }
            runCatching { metaFile.delete() }
        }
    }

    fun formattedDurationLabel(): String {
        val secs = ((metadata()?.durationSeconds ?: 0.0)).roundToInt()
        return if (secs >= 1) "Reenviar ${secs}s" else "Reenviar"
    }

    private fun writeMetaLocked(requestId: String, durationSeconds: Double, errorMessage: String?) {
        val cleanError = errorMessage?.replace('\n', ' ')?.trim().orEmpty()
        metaFile.writeText("$requestId\n$durationSeconds\n$cleanError", Charsets.UTF_8)
    }

    companion object {
        private const val AUDIO_FILE_NAME = "pending_retry.pcm"
        private const val META_FILE_NAME = "pending_retry.meta"
    }
}
