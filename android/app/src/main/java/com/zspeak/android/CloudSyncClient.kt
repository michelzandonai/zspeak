package com.zspeak.android

import org.json.JSONArray
import org.json.JSONObject
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import java.nio.charset.StandardCharsets

/** Contrato HTTP do cliente Cloud Sync no Android (permite stub/mock nos testes unitários). */
interface CloudSyncClientApi {
    fun register(
        baseUrl: String,
        name: String,
        email: String,
        password: String,
        inviteCode: String? = null,
        deviceName: String = "Android",
        appVersion: String = "1.0.111",
    ): CloudAuthResponse

    fun login(
        baseUrl: String,
        email: String,
        password: String,
        deviceName: String = "Android",
        appVersion: String = "1.0.111",
    ): CloudAuthResponse

    fun logout(baseUrl: String, token: String)

    fun changePassword(
        baseUrl: String,
        token: String,
        currentPassword: String,
        newPassword: String,
        revokeOtherSessions: Boolean = false,
    )

    fun listSessions(baseUrl: String, token: String): List<CloudSessionInfo>

    fun revokeSession(baseUrl: String, token: String, sessionId: String)

    fun pullSync(
        baseUrl: String,
        token: String,
        cursor: String? = null,
        since: String? = null,
        limit: Int = 200,
    ): CloudSyncPullResponse

    fun pushSync(
        baseUrl: String,
        token: String,
        payload: CloudSyncPushRequest,
    ): CloudSyncPushResponse

    fun fetchLatestOta(baseUrl: String, token: String): OtaReleaseInfo?
}

/** Cliente HTTP nativo para o backend zspeak Cloud (rotas `/api/auth`, `/api/sync` e `/api/ota/latest`). */
class CloudSyncClient : CloudSyncClientApi {

    override fun register(
        baseUrl: String,
        name: String,
        email: String,
        password: String,
        inviteCode: String?,
        deviceName: String,
        appVersion: String,
    ): CloudAuthResponse {
        val body = JSONObject().apply {
            put("name", name.trim())
            put("email", email.trim())
            put("password", password)
            put("deviceName", deviceName)
            put("devicePlatform", "android")
            put("appVersion", appVersion)
            val cleanInvite = inviteCode?.trim().orEmpty()
            if (cleanInvite.isNotEmpty()) {
                put("inviteCode", cleanInvite)
            }
        }
        val conn = openJsonConnection(baseUrl, "/api/auth/register", "POST", token = null)
        return try {
            writeBody(conn, body.toString())
            val raw = readResponseOrThrow(conn, endpoint = Endpoint.REGISTER)
            parseAuthResponse(raw)
        } finally {
            conn.disconnect()
        }
    }

    override fun login(
        baseUrl: String,
        email: String,
        password: String,
        deviceName: String,
        appVersion: String,
    ): CloudAuthResponse {
        val body = JSONObject().apply {
            put("email", email.trim())
            put("password", password)
            put("deviceName", deviceName)
            put("devicePlatform", "android")
            put("appVersion", appVersion)
        }
        val conn = openJsonConnection(baseUrl, "/api/auth/login", "POST", token = null)
        return try {
            writeBody(conn, body.toString())
            val raw = readResponseOrThrow(conn, endpoint = Endpoint.LOGIN)
            parseAuthResponse(raw)
        } finally {
            conn.disconnect()
        }
    }

    override fun logout(baseUrl: String, token: String) {
        val conn = openJsonConnection(baseUrl, "/api/auth/logout", "POST", token = token)
        try {
            readResponseOrThrow(conn, endpoint = Endpoint.STANDARD)
        } finally {
            conn.disconnect()
        }
    }

    override fun changePassword(
        baseUrl: String,
        token: String,
        currentPassword: String,
        newPassword: String,
        revokeOtherSessions: Boolean,
    ) {
        val body = JSONObject().apply {
            put("currentPassword", currentPassword)
            put("newPassword", newPassword)
            put("revokeOtherSessions", revokeOtherSessions)
        }
        val conn = openJsonConnection(baseUrl, "/api/auth/change-password", "POST", token = token)
        try {
            writeBody(conn, body.toString())
            readResponseOrThrow(conn, endpoint = Endpoint.CHANGE_PASSWORD)
        } finally {
            conn.disconnect()
        }
    }

    override fun listSessions(baseUrl: String, token: String): List<CloudSessionInfo> {
        val conn = openJsonConnection(baseUrl, "/api/auth/sessions", "GET", token = token)
        return try {
            val raw = readResponseOrThrow(conn, endpoint = Endpoint.STANDARD)
            val json = JSONObject(raw)
            val arr = json.optJSONArray("sessions") ?: JSONArray()
            buildList(arr.length()) {
                for (i in 0 until arr.length()) {
                    CloudSessionInfo.fromJson(arr.optJSONObject(i))?.let { add(it) }
                }
            }
        } finally {
            conn.disconnect()
        }
    }

    override fun revokeSession(baseUrl: String, token: String, sessionId: String) {
        val encoded = URLEncoder.encode(sessionId.trim(), StandardCharsets.UTF_8.name())
        val conn = openJsonConnection(baseUrl, "/api/auth/sessions/$encoded", "DELETE", token = token)
        try {
            readResponseOrThrow(conn, endpoint = Endpoint.STANDARD)
        } finally {
            conn.disconnect()
        }
    }

    override fun pullSync(
        baseUrl: String,
        token: String,
        cursor: String?,
        since: String?,
        limit: Int,
    ): CloudSyncPullResponse {
        val queryParts = mutableListOf<String>()
        val cleanCursor = cursor?.trim().orEmpty()
        val cleanSince = since?.trim().orEmpty()
        if (cleanCursor.isNotEmpty()) {
            queryParts.add("cursor=${URLEncoder.encode(cleanCursor, StandardCharsets.UTF_8.name())}")
        } else if (cleanSince.isNotEmpty()) {
            queryParts.add("since=${URLEncoder.encode(cleanSince, StandardCharsets.UTF_8.name())}")
        }
        val clampedLimit = limit.coerceIn(1, 500)
        queryParts.add("limit=$clampedLimit")

        val path = "/api/sync?${queryParts.joinToString("&")}"
        val conn = openJsonConnection(baseUrl, path, "GET", token = token)
        return try {
            val raw = readResponseOrThrow(conn, endpoint = Endpoint.STANDARD)
            val json = JSONObject(raw)
            val vocabArr = json.optJSONArray("vocabulary") ?: JSONArray()
            val vocab = buildList(vocabArr.length()) {
                for (i in 0 until vocabArr.length()) {
                    CloudVocabularyItem.fromJson(vocabArr.optJSONObject(i))?.let { add(it) }
                }
            }
            val transArr = json.optJSONArray("transcriptions") ?: JSONArray()
            val trans = buildList(transArr.length()) {
                for (i in 0 until transArr.length()) {
                    CloudTranscriptionItem.fromJson(transArr.optJSONObject(i))?.let { add(it) }
                }
            }
            CloudSyncPullResponse(
                ok = json.optBoolean("ok", true),
                serverTime = json.optString("serverTime", CloudIsoTime.nowIso()),
                nextCursor = json.optNullableString("nextCursor"),
                hasMore = json.optBoolean("hasMore", false),
                vocabulary = vocab,
                transcriptions = trans,
                preferences = CloudPreferencesPayload.fromJson(json.optJSONObject("preferences")),
            )
        } finally {
            conn.disconnect()
        }
    }

    override fun pushSync(
        baseUrl: String,
        token: String,
        payload: CloudSyncPushRequest,
    ): CloudSyncPushResponse {
        val conn = openJsonConnection(baseUrl, "/api/sync/push", "POST", token = token, timeoutMs = 45_000)
        return try {
            writeBody(conn, payload.toJson().toString())
            val raw = readResponseOrThrow(conn, endpoint = Endpoint.STANDARD)
            val json = JSONObject(raw)
            val applied = json.optJSONObject("applied")
            val rekeyedObj = json.optJSONObject("rekeyedVocabularyIds")
            val rekeyed = linkedMapOf<String, String>()
            if (rekeyedObj != null) {
                val keys = rekeyedObj.keys()
                while (keys.hasNext()) {
                    val key = keys.next()
                    val value = rekeyedObj.optString(key, "").trim()
                    if (value.isNotEmpty()) {
                        rekeyed[key.lowercase()] = value.lowercase()
                    }
                }
            }
            CloudSyncPushResponse(
                ok = json.optBoolean("ok", true),
                serverTime = json.optString("serverTime", CloudIsoTime.nowIso()),
                appliedVocabulary = applied?.optInt("vocabulary", 0) ?: 0,
                appliedTranscriptions = applied?.optInt("transcriptions", 0) ?: 0,
                appliedPreferences = applied?.optBoolean("preferences", false) ?: false,
                rekeyedVocabularyIds = rekeyed,
                skippedCrossTenant = applied?.optInt("skippedCrossTenant", 0) ?: 0,
            )
        } finally {
            conn.disconnect()
        }
    }

    override fun fetchLatestOta(baseUrl: String, token: String): OtaReleaseInfo? {
        val conn = openJsonConnection(baseUrl, "/api/ota/latest", "GET", token = token, timeoutMs = 8_000)
        return try {
            val code = try {
                conn.responseCode
            } catch (e: IOException) {
                throw CloudApiException.NetworkError(e.message ?: "tempo esgotado")
            }
            if (code == 404 || code == 405) return null
            val raw = readResponseOrThrow(conn, endpoint = Endpoint.STANDARD)
            parseOtaReleaseJson(raw)
        } finally {
            conn.disconnect()
        }
    }

    private enum class Endpoint {
        STANDARD,
        LOGIN,
        REGISTER,
        CHANGE_PASSWORD,
    }

    private fun openJsonConnection(
        baseUrl: String,
        path: String,
        method: String,
        token: String?,
        timeoutMs: Int = 20_000,
    ): HttpURLConnection {
        val normalized = PairingConfig.normalizeBaseUrl(baseUrl)
        val url = try {
            val parsed = URL("$normalized$path")
            val scheme = parsed.protocol.lowercase()
            val host = parsed.host.lowercase().removePrefix("[").removeSuffix("]")
            val isLoopback = host == "localhost" || host == "127.0.0.1" || host == "::1"
            if (scheme != "https" && !(scheme == "http" && isLoopback)) {
                throw CloudApiException.NetworkError("A nuvem exige HTTPS fora de loopback.")
            }
            parsed
        } catch (e: CloudApiException) {
            throw e
        } catch (_: Exception) {
            throw CloudApiException.NetworkError("URL da nuvem inválida")
        }
        val conn = try {
            url.openConnection() as HttpURLConnection
        } catch (e: IOException) {
            throw CloudApiException.NetworkError(e.message ?: "erro ao abrir conexão")
        }
        conn.requestMethod = method
        conn.connectTimeout = minOf(timeoutMs, 10_000)
        conn.readTimeout = timeoutMs
        conn.useCaches = false
        conn.setRequestProperty("Accept", "application/json")
        if (!token.isNullOrBlank()) {
            conn.setRequestProperty("Authorization", "Bearer ${token.trim()}")
        }
        if (method == "POST" || method == "PUT" || method == "PATCH") {
            conn.setRequestProperty("Content-Type", "application/json; charset=utf-8")
        }
        return conn
    }

    private fun writeBody(conn: HttpURLConnection, jsonText: String) {
        val bytes = jsonText.toByteArray(StandardCharsets.UTF_8)
        conn.doOutput = true
        conn.setFixedLengthStreamingMode(bytes.size)
        try {
            conn.outputStream.use { out ->
                out.write(bytes)
                out.flush()
            }
        } catch (e: IOException) {
            throw CloudApiException.NetworkError(e.message ?: "falha ao enviar dados")
        }
    }

    private fun readResponseOrThrow(conn: HttpURLConnection, endpoint: Endpoint): String {
        val code = try {
            conn.responseCode
        } catch (e: IOException) {
            throw CloudApiException.NetworkError(e.message ?: "tempo esgotado")
        }
        val stream = if (code in 200..299) conn.inputStream else conn.errorStream
        val text = stream?.bufferedReader()?.use { it.readText() }.orEmpty()

        if (code in 200..299) {
            return text
        }

        val errorJson = runCatching { JSONObject(text) }.getOrNull()
        val errorCode = errorJson?.optNullableString("code")
        val fieldMsg = extractFirstFieldError(errorJson?.optJSONObject("fields"))
        val serverMsg = fieldMsg
            ?: errorJson?.optNullableString("message")
            ?: errorJson?.optNullableString("error")
            ?: "Erro HTTP $code"

        if (code == 429) {
            val retryAfter = conn.getHeaderField("Retry-After")?.trim()?.toIntOrNull()
            throw CloudApiException.RateLimited(retryAfter)
        }

        if (endpoint == Endpoint.CHANGE_PASSWORD && (code == 400 || code == 422 || errorCode == "INVALID_CURRENT_PASSWORD")) {
            throw CloudApiException.InvalidCurrentPassword(serverMsg)
        }

        if (endpoint == Endpoint.REGISTER && code == 403) {
            val friendly = when (errorCode) {
                "INVALID_INVITE_CODE" -> "Código de convite inválido ou ausente."
                "REGISTRATION_CLOSED" -> "Cadastro fechado no servidor. Solicite um código de convite."
                else -> serverMsg
            }
            throw CloudApiException.RegistrationClosed(errorCode, friendly)
        }

        if (endpoint == Endpoint.LOGIN && code == 401) {
            throw CloudApiException.ServerError(serverMsg, statusCode = 401, errorCode = errorCode)
        }

        if (code == 401) {
            throw CloudApiException.Unauthenticated()
        }

        throw CloudApiException.ServerError(serverMsg, statusCode = code, errorCode = errorCode)
    }

    private fun extractFirstFieldError(fields: JSONObject?): String? {
        if (fields == null) return null
        val keys = fields.keys()
        while (keys.hasNext()) {
            val key = keys.next()
            val msg = fields.optString(key, "").trim()
            if (msg.isNotEmpty()) return msg
        }
        return null
    }

    private fun parseAuthResponse(raw: String): CloudAuthResponse {
        val json = runCatching { JSONObject(raw) }.getOrNull()
            ?: throw CloudApiException.ServerError("Resposta inválida do servidor na nuvem.")
        val token = json.optString("token", "").trim()
        val user = CloudUserProfile.fromJson(json.optJSONObject("user"))
            ?: throw CloudApiException.ServerError("Perfil de usuário ausente na resposta.")
        if (token.isEmpty()) {
            throw CloudApiException.ServerError("Token de autenticação ausente na resposta.")
        }
        return CloudAuthResponse(
            ok = json.optBoolean("ok", true),
            token = token,
            expiresAt = json.optString("expiresAt", ""),
            user = user,
            session = CloudSessionInfo.fromJson(json.optJSONObject("session")),
        )
    }

    companion object {
        fun parseOtaReleaseJson(raw: String): OtaReleaseInfo {
            val json = JSONObject(raw)
            val androidObj = json.optJSONObject("android")
            val androidInfo = androidObj?.let { obj ->
                val rawSha256 = if (obj.isNull("sha256")) {
                    ""
                } else {
                    obj.optString("sha256", "").trim().lowercase()
                }
                OtaAndroidInfo(
                    version = obj.optString("version", json.optString("version", "")),
                    versionCode = obj.optInt("versionCode", json.optInt("build", 0)),
                    apkUrl = obj.optString("apkUrl", ""),
                    sha256 = rawSha256,
                )
            }
            val notes = if (json.isNull("notes")) {
                null
            } else {
                json.optString("notes", "").trim().takeIf { it.isNotEmpty() }
            }
            return OtaReleaseInfo(
                version = json.optString("version", ""),
                build = json.optInt("build", 0),
                notes = notes,
                android = androidInfo,
            )
        }
    }
}
