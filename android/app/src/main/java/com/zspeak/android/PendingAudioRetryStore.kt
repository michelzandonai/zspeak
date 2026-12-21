package com.zspeak.android

import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.util.UUID
import kotlin.math.roundToInt

data class PendingRetryMetadata(
    val requestId: String,
    val durationSeconds: Double,
    val errorMessage: String?,
)

/** Fila local de gravações não transcritas. Uma resposta atrasada só remove o próprio áudio. */
class PendingAudioRetryStore(
    private val directory: File,
    private val maxItems: Int = DEFAULT_MAX_ITEMS,
    private val maxTotalBytes: Long = DEFAULT_MAX_TOTAL_BYTES,
    private val maxAgeMillis: Long = DEFAULT_MAX_AGE_MILLIS,
    private val nowMillis: () -> Long = System::currentTimeMillis,
    private val owner: () -> String? = { null },
) {
    constructor(directory: File, owner: () -> String?) : this(
        directory = directory,
        maxItems = DEFAULT_MAX_ITEMS,
        maxTotalBytes = DEFAULT_MAX_TOTAL_BYTES,
        maxAgeMillis = DEFAULT_MAX_AGE_MILLIS,
        nowMillis = System::currentTimeMillis,
        owner = owner,
    )
    private val prefix: String
        get() = "pending_retry_${UUID.nameUUIDFromBytes(owner().orEmpty().toByteArray())}_"

    private fun fileFor(requestId: String): File =
        File(directory, "$prefix${UUID.nameUUIDFromBytes(requestId.toByteArray())}.pcm")

    private fun metadataFile(audio: File) = File(directory, "${audio.nameWithoutExtension}.meta")

    private fun rawEntries(): List<File> {
        val scope = prefix
        return directory.listFiles { f ->
            f.name.startsWith(scope) && f.extension == "pcm"
        }?.toList().orEmpty()
    }

    private fun deleteEntry(audio: File) {
        audio.delete()
        metadataFile(audio).delete()
    }

    /** Aplica TTL, limite de itens e teto total de bytes preservando o item recém-gravado. */
    private fun pruneLocked(protectedFile: File? = null) {
        val cutoff = nowMillis() - maxAgeMillis
        val protectedPath = protectedFile?.canonicalPath
        val valid = mutableListOf<File>()
        for (audio in rawEntries()) {
            val isProtected = protectedPath != null && runCatching { audio.canonicalPath == protectedPath }.getOrDefault(false)
            if (audio.length() <= 0L || (!isProtected && audio.lastModified() < cutoff)) {
                deleteEntry(audio)
                continue
            }
            valid.add(audio)
        }
        valid.sortByDescending { it.lastModified() }
        var totalBytes = valid.sumOf { it.length() }
        var idx = valid.lastIndex
        val safeMaxItems = maxOf(1, maxItems)
        val safeMaxBytes = maxOf(1L, maxTotalBytes)
        while (idx >= 0 && (valid.size > safeMaxItems || totalBytes > safeMaxBytes)) {
            val candidate = valid[idx]
            val isProtected = protectedPath != null && runCatching { candidate.canonicalPath == protectedPath }.getOrDefault(false)
            if (isProtected) {
                idx--
                continue
            }
            totalBytes -= candidate.length()
            deleteEntry(candidate)
            valid.removeAt(idx)
            idx--
        }
    }

    private fun entries(): List<File> {
        pruneLocked()
        return rawEntries().filter { it.length() > 0L }
    }

    /** Instalações anteriores mantinham apenas um áudio, sem identificação de conta. */
    fun migrateLegacyAudio() = synchronized(lock) {
        val old = File(directory, "pending_retry.pcm")
        if (!old.exists() || old.length() == 0L) return@synchronized
        val meta = readMetadata(old)
        val target = fileFor(meta.requestId)
        if (target.exists()) return@synchronized
        writeMetadata(target, meta)
        Files.move(old.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE)
        metadataFile(old).delete()
    }

    /** Vincula gravações feitas antes do primeiro login à mesma conta que recebe o histórico local. */
    fun assignFirstAccount(account: String) = synchronized(lock) {
        if (owner() != null) return@synchronized
        val destination = PendingAudioRetryStore(directory) { account }
        for (audio in entries()) {
            val meta = readMetadata(audio)
            val target = destination.fileFor(meta.requestId)
            if (target.exists()) continue
            writeMetadata(target, meta)
            Files.move(audio.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE)
            metadataFile(audio).delete()
        }
    }

    fun hasPendingAudio(): Boolean = synchronized(lock) { entries().isNotEmpty() }
    fun pendingCount(): Int = synchronized(lock) { entries().size }

    private fun latest(): File? = entries().maxByOrNull { it.lastModified() }

    private fun readMetadata(audio: File): PendingRetryMetadata {
        val lines = runCatching { metadataFile(audio).readLines() }.getOrNull().orEmpty()
        val id = lines.getOrNull(0)?.takeIf { it.isNotBlank() }
            ?: UUID.nameUUIDFromBytes(audio.name.toByteArray()).toString()
        val duration = lines.getOrNull(1)?.toDoubleOrNull()?.takeIf { it > 0.0 }
            ?: PcmAudioMath.durationSeconds(audio.length().toInt())
        return PendingRetryMetadata(id, duration, lines.getOrNull(2)?.takeIf { it.isNotBlank() })
    }

    fun metadata(): PendingRetryMetadata? = synchronized(lock) { latest()?.let(::readMetadata) }

    fun save(
        pcmBytes: ByteArray,
        requestId: String = UUID.randomUUID().toString(),
        durationSeconds: Double = PcmAudioMath.durationSeconds(pcmBytes.size),
        errorMessage: String? = null,
    ) {
        if (pcmBytes.isEmpty() || pcmBytes.size.toLong() > maxOf(1L, maxTotalBytes)) return
        synchronized(lock) {
            directory.mkdirs()
            val audio = fileFor(requestId)
            writeMetadata(audio, PendingRetryMetadata(requestId, durationSeconds, errorMessage))
            atomicWrite(audio, pcmBytes)
            audio.setLastModified(nowMillis())
            pruneLocked(protectedFile = audio)
        }
    }

    private fun find(requestId: String?): File? {
        if (requestId == null) return latest()
        val target = fileFor(requestId)
        if (target.exists()) return target
        return entries().firstOrNull { readMetadata(it).requestId == requestId }
    }

    fun updateError(errorMessage: String?, requestId: String? = null) {
        synchronized(lock) {
            val audio = find(requestId) ?: return
            writeMetadata(audio, readMetadata(audio).copy(errorMessage = errorMessage))
        }
    }

    fun load(requestId: String? = null): ByteArray? = synchronized(lock) {
        val audio = find(requestId) ?: return null
        runCatching { audio.readBytes() }.getOrNull()?.takeIf { it.isNotEmpty() }
    }

    fun clear(requestId: String? = null) {
        synchronized(lock) {
            val audio = find(requestId) ?: return
            if (audio.delete()) metadataFile(audio).delete()
        }
    }

    fun formattedDurationLabel(): String {
        val secs = ((metadata()?.durationSeconds ?: 0.0)).roundToInt()
        return if (secs >= 1) "Reenviar ${secs}s" else "Reenviar"
    }

    private fun writeMetadata(audio: File, data: PendingRetryMetadata) {
        val error = data.errorMessage?.replace('\n', ' ')?.trim().orEmpty()
        atomicWrite(metadataFile(audio), "${data.requestId}\n${data.durationSeconds}\n$error".toByteArray())
    }

    companion object {
        const val DEFAULT_MAX_ITEMS = 5
        const val DEFAULT_MAX_TOTAL_BYTES = 32L * 1024L * 1024L
        const val DEFAULT_MAX_AGE_MILLIS = 7L * 24L * 60L * 60L * 1000L
        private val lock = Any()
    }
}

/** Publica no mesmo diretório sem apagar antes a última versão válida. */
internal fun atomicWrite(target: File, bytes: ByteArray) {
    val tmp = File(target.parentFile, "${target.name}.tmp")
    try {
        tmp.writeBytes(bytes)
        Files.move(tmp.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
    } finally {
        tmp.delete()
    }
}
