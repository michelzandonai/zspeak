package com.zspeak.android

import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import java.util.UUID

data class PingResult(
    val ok: Boolean,
    val version: String,
    val modelName: String,
    val modelReady: Boolean,
)

data class TranscribeResult(
    val ok: Boolean,
    val text: String,
    val durationSeconds: Double,
    val processingMs: Int,
)

data class OtaAndroidInfo(
    val version: String,
    val versionCode: Int,
    val apkUrl: String,
    val sha256: String,
)

data class OtaReleaseInfo(
    val version: String,
    val build: Int,
    val notes: String?,
    val android: OtaAndroidInfo?,
)

data class RemoteHistoryPage(
    val items: List<TranscriptionHistoryItem>,
    val offset: Int,
    val limit: Int,
    val total: Int,
    val hasMore: Boolean,
)

object OtaVersionComparator {
    fun isNewer(
        remoteVersion: String,
        remoteBuild: Int,
        currentVersion: String,
        currentBuild: Int,
    ): Boolean {
        val remoteParts = parseSegments(remoteVersion)
        val currentParts = parseSegments(currentVersion)
        val count = maxOf(remoteParts.size, currentParts.size)
        for (i in 0 until count) {
            val r = remoteParts.getOrElse(i) { 0 }
            val c = currentParts.getOrElse(i) { 0 }
            if (r != c) return r > c
        }
        return remoteBuild > currentBuild
    }

    private fun parseSegments(raw: String): List<Int> {
        val cleaned = raw.trim().removePrefix("v").removePrefix("V")
        if (cleaned.isEmpty()) return listOf(0)
        return cleaned.split(".").map { part ->
            part.takeWhile { it.isDigit() }.toIntOrNull() ?: 0
        }
    }
}

object OtaSha256 {
    private val HEX_64 = Regex("^[0-9a-f]{64}$")

    /** Normaliza para lowercase e valida SHA-256 hexadecimal completo (64 caracteres). */
    fun normalizeOrNull(raw: String?): String? {
        val normalized = raw?.trim()?.lowercase().orEmpty()
        return normalized.takeIf { HEX_64.matches(it) }
    }

    fun requireValid(raw: String?): String {
        return normalizeOrNull(raw)
            ?: throw ZSpeakApiException.ServerError(
                "Atualização OTA bloqueada: SHA-256 ausente ou inválido.",
            )
    }
}

sealed class ZSpeakApiException(message: String) : Exception(message) {
    class Unauthorized : ZSpeakApiException("Token inválido. Refaça o pareamento com o Mac.")
    class RateLimited(val retryAfterSeconds: Int?) : ZSpeakApiException(
        if (retryAfterSeconds != null) {
            "Muitas tentativas inválidas. Aguarde ${retryAfterSeconds}s."
        } else {
            "Muitas tentativas inválidas. Aguarde antes de tentar novamente."
        },
    )
    class ServerError(message: String, val statusCode: Int? = null) : ZSpeakApiException(message) {
        val isTransient: Boolean get() = statusCode != null && statusCode in 500..599
    }
    class NetworkError(message: String) : ZSpeakApiException("Sem conexão com o Mac: $message")
}

/** Cliente HTTP nativo para conversar com o servidor local/Tailscale do zspeak no Mac. */
class ZSpeakApiClient {

    fun ping(
        config: PairingConfig,
        deviceId: String = "",
        deviceName: String = "",
        devicePlatform: String = "Android",
    ): PingResult {
        val conn = openConnection(
            urlString = "${config.normalizedBaseUrl}/v1/ping",
            method = "GET",
            token = config.cleanToken,
            timeoutMs = 10_000,
            deviceId = deviceId,
            deviceName = deviceName,
            devicePlatform = devicePlatform,
        )
        return try {
            val body = readResponseOrThrow(conn)
            val json = JSONObject(body)
            PingResult(
                ok = json.optBoolean("ok", false),
                version = json.optString("version", ""),
                modelName = json.optString("modelName", "Parakeet Ultra"),
                modelReady = json.optBoolean("modelReady", false),
            )
        } finally {
            conn.disconnect()
        }
    }

    fun transcribePcm16(
        config: PairingConfig,
        pcmBytes: ByteArray,
        sourceApp: String = "Android",
        requestId: String = UUID.randomUUID().toString(),
        mode: String = "final",
        deviceId: String = "",
        deviceName: String = "",
        devicePlatform: String = "Android",
    ): TranscribeResult = transcribeAudio(
        config = config,
        audioBytes = pcmBytes,
        offset = 0,
        length = pcmBytes.size,
        contentType = "application/octet-stream",
        audioFormatHeader = "pcm16le-16000-mono",
        sourceApp = sourceApp,
        requestId = requestId,
        mode = mode,
        deviceId = deviceId,
        deviceName = deviceName,
        devicePlatform = devicePlatform,
    )

    fun transcribeAudio(
        config: PairingConfig,
        audioBytes: ByteArray,
        offset: Int = 0,
        length: Int = audioBytes.size - offset,
        contentType: String,
        audioFormatHeader: String? = null,
        sourceApp: String = "Android",
        requestId: String = UUID.randomUUID().toString(),
        mode: String = "final",
        deviceId: String = "",
        deviceName: String = "",
        devicePlatform: String = "Android",
    ): TranscribeResult {
        val safeOffset = offset.coerceIn(0, audioBytes.size)
        val safeLength = length.coerceIn(0, audioBytes.size - safeOffset)
        val isPreview = mode.equals("preview", ignoreCase = true)
        val conn = openConnection(
            urlString = "${config.normalizedBaseUrl}/v1/transcribe",
            method = "POST",
            token = config.cleanToken,
            timeoutMs = if (isPreview) 8_000 else 45_000,
            deviceId = deviceId,
            deviceName = deviceName,
            devicePlatform = devicePlatform,
        )
        return try {
            conn.doOutput = true
            conn.setRequestProperty("Content-Type", contentType)
            if (!audioFormatHeader.isNullOrBlank()) {
                conn.setRequestProperty("X-Audio-Format", audioFormatHeader)
            }
            conn.setRequestProperty("X-Source-App", sourceApp)
            conn.setRequestProperty("X-Request-Id", requestId)
            conn.setRequestProperty("X-Mode", if (isPreview) "preview" else "final")
            conn.setFixedLengthStreamingMode(safeLength)
            conn.outputStream.use { out ->
                out.write(audioBytes, safeOffset, safeLength)
                out.flush()
            }

            val body = readResponseOrThrow(conn)
            val json = JSONObject(body)
            TranscribeResult(
                ok = json.optBoolean("ok", false),
                text = json.optString("text", ""),
                durationSeconds = json.optDouble("durationSeconds", 0.0),
                processingMs = json.optInt("processingMs", 0),
            )
        } catch (e: ZSpeakApiException) {
            throw e
        } catch (e: IOException) {
            throw ZSpeakApiException.NetworkError(e.message ?: "falha de rede")
        } finally {
            conn.disconnect()
        }
    }

    fun fetchLatestOta(
        config: PairingConfig,
        deviceId: String = "",
        deviceName: String = "",
        devicePlatform: String = "Android",
    ): OtaReleaseInfo? {
        return fetchOtaFromPath(
            baseUrl = config.normalizedBaseUrl,
            path = "/v1/ota/latest",
            token = config.cleanToken,
            deviceId = deviceId,
            deviceName = deviceName,
            devicePlatform = devicePlatform,
        )
    }

    /**
     * Consulta atualização OTA priorizando `/api/ota/latest` (Cloud) com fallback automático para `/v1/ota/latest`.
     */
    fun fetchLatestOtaWithFallback(
        cloudBaseUrl: String?,
        cloudToken: String?,
        pairingConfig: PairingConfig?,
        deviceId: String = "",
        deviceName: String = "",
        devicePlatform: String = "Android",
    ): OtaReleaseInfo? {
        val cleanCloudUrl = cloudBaseUrl?.let { PairingConfig.normalizeBaseUrl(it) }.orEmpty()
        val cleanCloudToken = cloudToken?.trim().orEmpty()
        if (cleanCloudUrl.isNotEmpty() && cleanCloudToken.isNotEmpty()) {
            val fromCloud = runCatching {
                fetchOtaFromPath(
                    baseUrl = cleanCloudUrl,
                    path = "/api/ota/latest",
                    token = cleanCloudToken,
                    deviceId = deviceId,
                    deviceName = deviceName,
                    devicePlatform = devicePlatform,
                )
            }.getOrNull()
            if (fromCloud != null) {
                return fromCloud
            }
        }
        val config = pairingConfig ?: return null
        return fetchLatestOta(
            config = config,
            deviceId = deviceId,
            deviceName = deviceName,
            devicePlatform = devicePlatform,
        )
    }

    private fun fetchOtaFromPath(
        baseUrl: String,
        path: String,
        token: String,
        deviceId: String,
        deviceName: String,
        devicePlatform: String,
    ): OtaReleaseInfo? {
        val conn = openConnection(
            urlString = "$baseUrl$path",
            method = "GET",
            token = token,
            timeoutMs = 8_000,
            deviceId = deviceId,
            deviceName = deviceName,
            devicePlatform = devicePlatform,
        )
        return try {
            val code = try {
                conn.responseCode
            } catch (e: IOException) {
                throw ZSpeakApiException.NetworkError(e.message ?: "tempo esgotado")
            }
            if (code == 404 || code == 405) {
                return null
            }
            val body = readResponseOrThrow(conn)
            CloudSyncClient.parseOtaReleaseJson(body)
        } finally {
            conn.disconnect()
        }
    }

    fun fetchHistory(
        config: PairingConfig,
        offset: Int,
        limit: Int,
        deviceId: String = "",
        deviceName: String = "",
        devicePlatform: String = "Android",
    ): RemoteHistoryPage? {
        val safeOffset = maxOf(0, offset)
        val safeLimit = maxOf(1, limit)
        val conn = openConnection(
            urlString = "${config.normalizedBaseUrl}/v1/remote/history?offset=$safeOffset&limit=$safeLimit",
            method = "GET",
            token = config.cleanToken,
            timeoutMs = 8_000,
            deviceId = deviceId,
            deviceName = deviceName,
            devicePlatform = devicePlatform,
        )
        return try {
            val code = try {
                conn.responseCode
            } catch (e: IOException) {
                throw ZSpeakApiException.NetworkError(e.message ?: "tempo esgotado")
            }
            if (code == 404 || code == 405) {
                return null
            }
            val body = readResponseOrThrow(conn)
            val json = JSONObject(body)
            val itemsArray = json.optJSONArray("items")
            val parsed = ArrayList<TranscriptionHistoryItem>(itemsArray?.length() ?: 0)
            if (itemsArray != null) {
                for (i in 0 until itemsArray.length()) {
                    val obj = itemsArray.optJSONObject(i) ?: continue
                    val id = obj.optString("id", "").trim()
                    val text = obj.optString("text", "").trim()
                    if (id.isEmpty() || text.isEmpty()) continue
                    val ts = obj.optDouble("timestampEpochSeconds", 0.0)
                    val duration = if (obj.isNull("durationSeconds")) null else obj.optDouble("durationSeconds")
                    val processingMs = if (obj.isNull("processingMs")) null else obj.optInt("processingMs")
                    val sourceApp = if (obj.isNull("sourceApp")) null else obj.optString("sourceApp", "").trim().ifEmpty { null }
                    parsed.add(
                        TranscriptionHistoryItem(
                            id = id,
                            text = text,
                            timestampEpochSeconds = ts,
                            durationSeconds = duration,
                            processingMs = processingMs,
                            sourceApp = sourceApp,
                        ),
                    )
                }
            }
            RemoteHistoryPage(
                items = parsed,
                offset = json.optInt("offset", safeOffset),
                limit = json.optInt("limit", safeLimit),
                total = json.optInt("total", parsed.size),
                hasMore = json.optBoolean("hasMore", false),
            )
        } finally {
            conn.disconnect()
        }
    }

    fun downloadApkAndVerifySha256(
        apkUrl: String,
        destinationFile: File,
        expectedSha256: String,
        requireHttps: Boolean = true,
        onProgress: ((downloadedBytes: Long, totalBytes: Long, percent: Int) -> Unit)? = null,
    ): File {
        val normalizedUrl = apkUrl.trim()
        val allowedScheme = if (requireHttps) {
            normalizedUrl.startsWith("https://", ignoreCase = true)
        } else {
            normalizedUrl.startsWith("https://", ignoreCase = true) ||
                normalizedUrl.startsWith("http://127.0.0.1:", ignoreCase = true)
        }
        if (!allowedScheme) {
            throw ZSpeakApiException.ServerError("URL de download OTA inválida.")
        }
        val normalizedExpected = OtaSha256.requireValid(expectedSha256)

        val parentDir = destinationFile.parentFile
        if (parentDir != null && !parentDir.exists()) {
            parentDir.mkdirs()
        }
        val tmpFile = File(parentDir, "${destinationFile.name}.tmp")
        if (tmpFile.exists()) {
            tmpFile.delete()
        }

        val conn = try {
            (URL(normalizedUrl).openConnection() as HttpURLConnection)
        } catch (e: Exception) {
            throw ZSpeakApiException.NetworkError(e.message ?: "erro ao baixar atualização")
        }
        conn.requestMethod = "GET"
        conn.connectTimeout = 10_000
        conn.readTimeout = 45_000
        conn.useCaches = false

        try {
            val code = conn.responseCode
            if (code !in 200..299) {
                throw ZSpeakApiException.ServerError("Erro HTTP $code ao baixar atualização.")
            }
            val totalBytes = conn.contentLengthLong
            var downloadedBytes = 0L
            var lastReportedPercent = -1
            val digest = MessageDigest.getInstance("SHA-256")
            val buffer = ByteArray(16 * 1024)
            conn.inputStream.use { input ->
                FileOutputStream(tmpFile).use { output ->
                    while (true) {
                        val read = input.read(buffer)
                        if (read <= 0) break
                        digest.update(buffer, 0, read)
                        output.write(buffer, 0, read)
                        downloadedBytes += read
                        if (onProgress != null && totalBytes > 0L) {
                            val percent = ((downloadedBytes * 100L) / totalBytes).toInt().coerceIn(0, 100)
                            if (percent > lastReportedPercent) {
                                lastReportedPercent = percent
                                onProgress(downloadedBytes, totalBytes, percent)
                            }
                        }
                    }
                    output.flush()
                }
            }
            if (onProgress != null && downloadedBytes > 0L && lastReportedPercent < 100) {
                val effectiveTotal = if (totalBytes > 0L) totalBytes else downloadedBytes
                onProgress(downloadedBytes, effectiveTotal, 100)
            }

            val actualHex = digest.digest().joinToString("") { "%02x".format(it) }
            if (actualHex != normalizedExpected) {
                tmpFile.delete()
                throw ZSpeakApiException.ServerError("Falha de integridade (SHA-256) ao baixar atualização.")
            }

            if (destinationFile.exists()) {
                destinationFile.delete()
            }
            if (!tmpFile.renameTo(destinationFile)) {
                tmpFile.copyTo(destinationFile, overwrite = true)
                tmpFile.delete()
            }
            return destinationFile
        } catch (e: ZSpeakApiException) {
            tmpFile.delete()
            throw e
        } catch (e: IOException) {
            tmpFile.delete()
            throw ZSpeakApiException.NetworkError(e.message ?: "falha ao baixar atualização")
        } finally {
            conn.disconnect()
        }
    }

    private fun openConnection(
        urlString: String,
        method: String,
        token: String,
        timeoutMs: Int,
        deviceId: String,
        deviceName: String,
        devicePlatform: String,
    ): HttpURLConnection {
        val url = try {
            URL(urlString)
        } catch (e: Exception) {
            throw ZSpeakApiException.NetworkError("URL inválida")
        }
        val conn = try {
            (url.openConnection() as HttpURLConnection)
        } catch (e: IOException) {
            throw ZSpeakApiException.NetworkError(e.message ?: "erro ao abrir conexão")
        }
        conn.requestMethod = method
        conn.connectTimeout = minOf(timeoutMs, 10_000)
        conn.readTimeout = timeoutMs
        conn.useCaches = false
        conn.setRequestProperty("Authorization", "Bearer $token")
        if (deviceId.isNotBlank()) {
            conn.setRequestProperty("X-Device-Id", deviceId)
        }
        if (deviceName.isNotBlank()) {
            conn.setRequestProperty("X-Device-Name", deviceName)
        }
        if (devicePlatform.isNotBlank()) {
            conn.setRequestProperty("X-Device-Platform", devicePlatform)
        }
        return conn
    }

    private fun readResponseOrThrow(conn: HttpURLConnection): String {
        val code = try {
            conn.responseCode
        } catch (e: IOException) {
            throw ZSpeakApiException.NetworkError(e.message ?: "tempo esgotado")
        }

        val stream = if (code in 200..299) conn.inputStream else conn.errorStream
        val text = stream?.bufferedReader()?.use { it.readText() } ?: ""

        if (code == 401) {
            throw ZSpeakApiException.Unauthorized()
        }
        if (code == 429) {
            val retryAfter = conn.getHeaderField("Retry-After")?.trim()?.toIntOrNull()
            throw ZSpeakApiException.RateLimited(retryAfter)
        }
        if (code !in 200..299) {
            val serverMessage = runCatching { JSONObject(text).optString("error") }
                .getOrNull()
                ?.takeIf { it.isNotBlank() }
                ?: "Erro HTTP $code"
            throw ZSpeakApiException.ServerError(serverMessage, statusCode = code)
        }
        return text
    }
}
