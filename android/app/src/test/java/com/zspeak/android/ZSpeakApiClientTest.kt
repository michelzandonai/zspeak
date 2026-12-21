package com.zspeak.android

import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import java.io.BufferedInputStream
import java.io.File
import java.net.InetAddress
import java.net.ServerSocket
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.security.MessageDigest
import java.util.concurrent.Executors

private data class CapturedHttpRequest(
    val method: String,
    val path: String,
    val headers: Map<String, String>,
    val body: ByteArray,
)

private data class StubHttpResponse(
    val statusCode: Int,
    val body: String,
    val headers: Map<String, String> = emptyMap(),
    val bodyBytes: ByteArray? = null,
)

/** Servidor HTTP mínimo sobre `ServerSocket` padrão (sem depender de `jdk.httpserver`). */
private class LocalStubServer(
    private val handler: (CapturedHttpRequest) -> StubHttpResponse,
) {
    private val serverSocket = ServerSocket(0, 5, InetAddress.getByName("127.0.0.1"))
    private val executor = Executors.newCachedThreadPool()

    val baseUrl: String
        get() = "http://127.0.0.1:${serverSocket.localPort}"

    fun start() {
        executor.execute {
            while (!serverSocket.isClosed) {
                val socket = runCatching { serverSocket.accept() }.getOrNull() ?: break
                executor.execute {
                    socket.use { client ->
                        val input = BufferedInputStream(client.getInputStream())
                        val request = readHttpRequest(input) ?: return@execute
                        val response = handler(request)
                        val bodyBytes = response.bodyBytes ?: response.body.toByteArray(StandardCharsets.UTF_8)
                        val header = buildString {
                            append("HTTP/1.1 ${response.statusCode} OK\r\n")
                            append("Content-Type: application/json\r\n")
                            append("Content-Length: ${bodyBytes.size}\r\n")
                            for ((name, value) in response.headers) {
                                append("$name: $value\r\n")
                            }
                            append("Connection: close\r\n\r\n")
                        }.toByteArray(StandardCharsets.US_ASCII)
                        val out = client.getOutputStream()
                        out.write(header)
                        out.write(bodyBytes)
                        out.flush()
                    }
                }
            }
        }
    }

    fun stop() {
        runCatching { serverSocket.close() }
        executor.shutdownNow()
    }

    private fun readHttpRequest(input: BufferedInputStream): CapturedHttpRequest? {
        val headerBuf = StringBuilder()
        var prev4 = 0
        while (true) {
            val b = input.read()
            if (b == -1) return null
            headerBuf.append(b.toChar())
            prev4 = (prev4 shl 8) or (b and 0xFF)
            if (prev4 == 0x0D0A0D0A) break
        }

        val lines = headerBuf.toString().split("\r\n").filter { it.isNotEmpty() }
        val reqLine = lines.firstOrNull()?.split(" ") ?: return null
        val method = reqLine.getOrElse(0) { "GET" }
        val path = reqLine.getOrElse(1) { "/" }
        val headers = mutableMapOf<String, String>()
        for (line in lines.drop(1)) {
            val idx = line.indexOf(':')
            if (idx > 0) {
                headers[line.substring(0, idx).trim().lowercase()] = line.substring(idx + 1).trim()
            }
        }
        val length = headers["content-length"]?.toIntOrNull() ?: 0
        val body = ByteArray(length)
        var readTotal = 0
        while (readTotal < length) {
            val n = input.read(body, readTotal, length - readTotal)
            if (n <= 0) break
            readTotal += n
        }
        return CapturedHttpRequest(method, path, headers, body.copyOf(readTotal))
    }
}

class ZSpeakApiClientTest {

    private val expectedToken = "secret-android-token"
    private var activeServer: LocalStubServer? = null

    @Before
    fun setUp() {
        activeServer = null
    }

    @After
    fun tearDown() {
        activeServer?.stop()
    }

    @Test
    fun pingReturnsModelStatusWhenAuthorized() {
        val server = LocalStubServer { req ->
            assertEquals("GET", req.method)
            assertEquals("/v1/ping", req.path)
            if (req.headers["authorization"] != "Bearer $expectedToken") {
                StubHttpResponse(401, """{"ok":false,"error":"Token inválido"}""")
            } else {
                StubHttpResponse(200, """{"ok":true,"version":"1.0.72","modelName":"Parakeet Ultra","modelReady":true}""")
            }
        }.also {
            activeServer = it
            it.start()
        }

        val client = ZSpeakApiClient()
        val ping = client.ping(PairingConfig(server.baseUrl, expectedToken))
        assertTrue(ping.ok)
        assertEquals("1.0.72", ping.version)
        assertEquals("Parakeet Ultra", ping.modelName)
        assertTrue(ping.modelReady)
    }

    @Test(expected = ZSpeakApiException.Unauthorized::class)
    fun pingThrowsUnauthorizedOnWrongToken() {
        val server = LocalStubServer {
            StubHttpResponse(401, """{"ok":false,"error":"nope"}""")
        }.also {
            activeServer = it
            it.start()
        }

        val client = ZSpeakApiClient()
        client.ping(PairingConfig(server.baseUrl, "wrong-token"))
    }

    @Test
    fun transcribePcm16SendsExpectedHeadersAndPayload() {
        val sampleBytes = byteArrayOf(0x01, 0x00, 0x02, 0x00, 0x03, 0x00, 0x04, 0x00)
        var capturedFormat: String? = null
        var capturedSource: String? = null
        var capturedBody: ByteArray? = null

        val server = LocalStubServer { req ->
            capturedFormat = req.headers["x-audio-format"]
            capturedSource = req.headers["x-source-app"]
            capturedBody = req.body
            StubHttpResponse(200, """{"ok":true,"text":"Olá do Android","durationSeconds":0.25,"processingMs":48,"sequence":1}""")
        }.also {
            activeServer = it
            it.start()
        }

        val client = ZSpeakApiClient()
        val result = client.transcribePcm16(
            config = PairingConfig(server.baseUrl, expectedToken),
            pcmBytes = sampleBytes,
            sourceApp = "whatsapp",
        )

        assertEquals("pcm16le-16000-mono", capturedFormat)
        assertEquals("whatsapp", capturedSource)
        assertArrayEquals(sampleBytes, capturedBody)
        assertTrue(result.ok)
        assertEquals("Olá do Android", result.text)
        assertEquals(48, result.processingMs)
    }

    @Test
    fun transcribePreviewSendsPreviewHeaderAndDeviceMetadata() {
        val sampleBytes = byteArrayOf(0x01, 0x00, 0x02, 0x00)
        var capturedMode: String? = null
        var capturedDeviceId: String? = null
        var capturedDeviceName: String? = null
        var capturedPlatform: String? = null

        val server = LocalStubServer { req ->
            capturedMode = req.headers["x-mode"]
            capturedDeviceId = req.headers["x-device-id"]
            capturedDeviceName = req.headers["x-device-name"]
            capturedPlatform = req.headers["x-device-platform"]
            StubHttpResponse(200, """{"ok":true,"text":"ao vivo","durationSeconds":0.1,"processingMs":15,"sequence":0}""")
        }.also {
            activeServer = it
            it.start()
        }

        val client = ZSpeakApiClient()
        val result = client.transcribePcm16(
            config = PairingConfig(server.baseUrl, expectedToken),
            pcmBytes = sampleBytes,
            sourceApp = "Messages",
            mode = "preview",
            deviceId = "android-uuid-1",
            deviceName = "Pixel 8",
            devicePlatform = "Android",
        )

        assertEquals("preview", capturedMode)
        assertEquals("android-uuid-1", capturedDeviceId)
        assertEquals("Pixel 8", capturedDeviceName)
        assertEquals("Android", capturedPlatform)
        assertEquals("ao vivo", result.text)
    }

    @Test
    fun rateLimitedMapsToRateLimitedExceptionWithRetryAfter() {
        val server = LocalStubServer {
            StubHttpResponse(
                statusCode = 429,
                body = """{"ok":false,"error":"Muitas tentativas"}""",
                headers = mapOf("Retry-After" to "45"),
            )
        }.also {
            activeServer = it
            it.start()
        }

        val client = ZSpeakApiClient()
        try {
            client.ping(PairingConfig(server.baseUrl, expectedToken))
            fail("Esperava ZSpeakApiException.RateLimited")
        } catch (e: ZSpeakApiException.RateLimited) {
            assertEquals(45, e.retryAfterSeconds)
        }
    }

    @Test
    fun fetchLatestOtaParsesReleaseInfoWhenAuthorized() {
        val server = LocalStubServer { req ->
            assertEquals("GET", req.method)
            assertEquals("/v1/ota/latest", req.path)
            assertEquals("Bearer $expectedToken", req.headers["authorization"])
            StubHttpResponse(
                200,
                """
                {
                  "ok": true,
                  "version": "1.0.83",
                  "build": 183,
                  "notes": "Correções OTA",
                  "android": {
                    "version": "1.0.83",
                    "versionCode": 183,
                    "apkUrl": "https://zspeak.example.com:8444/ota/tok/zspeak-android.apk",
                    "sha256": "abc123"
                  }
                }
                """.trimIndent(),
            )
        }.also {
            activeServer = it
            it.start()
        }

        val client = ZSpeakApiClient()
        val info = client.fetchLatestOta(PairingConfig(server.baseUrl, expectedToken))
        assertEquals("1.0.83", info?.version)
        assertEquals(183, info?.build)
        assertEquals("Correções OTA", info?.notes)
        assertEquals(183, info?.android?.versionCode)
        assertEquals("abc123", info?.android?.sha256)
    }

    @Test
    fun fetchLatestOtaReturnsNullOn404() {
        val server = LocalStubServer {
            StubHttpResponse(404, """{"ok":false,"error":"Rota não encontrada"}""")
        }.also {
            activeServer = it
            it.start()
        }

        val client = ZSpeakApiClient()
        val info = client.fetchLatestOta(PairingConfig(server.baseUrl, expectedToken))
        assertNull(info)
    }

    @Test
    fun fetchLatestOtaWithFallbackPrefersApiOtaAndFallsBackToV1() {
        var cloudAvailable = true
        val hits = mutableListOf<String>()
        val server = LocalStubServer { req ->
            hits.add(req.path)
            when (req.path) {
                "/api/ota/latest" -> if (cloudAvailable) {
                    StubHttpResponse(
                        200,
                        """{"ok":true,"version":"1.0.103","build":203,"android":{"version":"1.0.103","versionCode":203,"apkUrl":"https://zspeak.example.com/cloud.apk","sha256":"111"}}""",
                    )
                } else {
                    StubHttpResponse(404, """{"ok":false,"error":"Not found"}""")
                }
                "/v1/ota/latest" -> StubHttpResponse(
                    200,
                    """{"ok":true,"version":"1.0.104","build":204,"android":{"version":"1.0.104","versionCode":204,"apkUrl":"https://zspeak.example.com/v1.apk","sha256":"222"}}""",
                )
                else -> StubHttpResponse(404, """{"ok":false}""")
            }
        }.also {
            activeServer = it
            it.start()
        }

        val client = ZSpeakApiClient()
        val pairing = PairingConfig(server.baseUrl, expectedToken)

        val cloudFirst = client.fetchLatestOtaWithFallback(
            cloudBaseUrl = server.baseUrl,
            cloudToken = "cloud-bearer",
            pairingConfig = pairing,
        )
        assertEquals("1.0.103", cloudFirst?.version)
        assertEquals(listOf("/api/ota/latest"), hits)

        hits.clear()
        cloudAvailable = false
        val fallback = client.fetchLatestOtaWithFallback(
            cloudBaseUrl = server.baseUrl,
            cloudToken = "cloud-bearer",
            pairingConfig = pairing,
        )
        assertEquals("1.0.104", fallback?.version)
        assertEquals(listOf("/api/ota/latest", "/v1/ota/latest"), hits)
    }

    @Test
    fun otaVersionComparatorHandlesSemanticVersionsAndBuildNumbers() {
        assertTrue(OtaVersionComparator.isNewer("1.0.100", 199, "1.0.99", 198))
        assertTrue(OtaVersionComparator.isNewer("1.0.82", 183, "1.0.82", 182))
        assertFalse(OtaVersionComparator.isNewer("1.0.82", 182, "1.0.82", 182))
        assertFalse(OtaVersionComparator.isNewer("1.0.81", 190, "1.0.82", 182))
    }

    @Test
    fun downloadApkAndVerifySha256ValidatesHashAndRejectsMismatch() {
        val payload = "zspeak-fake-apk-bytes".toByteArray(StandardCharsets.UTF_8)
        val expectedSha = MessageDigest.getInstance("SHA-256")
            .digest(payload)
            .joinToString("") { "%02x".format(it) }

        val server = LocalStubServer {
            StubHttpResponse(200, "", bodyBytes = payload)
        }.also {
            activeServer = it
            it.start()
        }

        val tempDir = Files.createTempDirectory("zspeak-ota-test-").toFile()
        try {
            val client = ZSpeakApiClient()
            val okTarget = File(tempDir, "ota/ok.apk")
            val progressReports = mutableListOf<Triple<Long, Long, Int>>()
            val downloaded = client.downloadApkAndVerifySha256(
                apkUrl = "${server.baseUrl}/apk",
                destinationFile = okTarget,
                expectedSha256 = expectedSha.uppercase(),
                requireHttps = false,
            ) { bytes, total, percent ->
                progressReports.add(Triple(bytes, total, percent))
            }
            assertArrayEquals(payload, downloaded.readBytes())
            assertTrue(progressReports.isNotEmpty())
            assertEquals(100, progressReports.last().third)
            assertEquals(payload.size.toLong(), progressReports.last().first)

            val badTarget = File(tempDir, "ota/bad.apk")
            val wrongValidSha = "0".repeat(64)
            try {
                client.downloadApkAndVerifySha256(
                    apkUrl = "${server.baseUrl}/apk",
                    destinationFile = badTarget,
                    expectedSha256 = wrongValidSha,
                    requireHttps = false,
                )
                fail("Era esperada falha de SHA-256")
            } catch (e: ZSpeakApiException.ServerError) {
                assertFalse(badTarget.exists())
                assertFalse(File(tempDir, "ota/bad.apk.tmp").exists())
            }
        } finally {
            tempDir.deleteRecursively()
        }
    }

    @Test
    fun downloadApkAndVerifySha256RejectsEmptyAndInvalidHashBeforeHttpRequest() {
        var requestCount = 0
        val server = LocalStubServer {
            requestCount += 1
            StubHttpResponse(200, "", bodyBytes = "apk".toByteArray(StandardCharsets.UTF_8))
        }.also {
            activeServer = it
            it.start()
        }

        val tempDir = Files.createTempDirectory("zspeak-ota-invalid-sha-").toFile()
        try {
            val client = ZSpeakApiClient()
            val target = File(tempDir, "ota/existing.apk")
            val invalidHashes = listOf(
                "",
                "   ",
                "0000",
                "a".repeat(63),
                "a".repeat(65),
                "g".repeat(64),
                "null",
            )
            for (invalid in invalidHashes) {
                try {
                    client.downloadApkAndVerifySha256(
                        apkUrl = "${server.baseUrl}/apk",
                        destinationFile = target,
                        expectedSha256 = invalid,
                        requireHttps = false,
                    )
                    fail("Esperava rejeição para sha256='$invalid'")
                } catch (e: ZSpeakApiException.ServerError) {
                    assertTrue(e.message.orEmpty().contains("SHA-256"))
                }
            }
            assertEquals(0, requestCount)
            assertFalse(target.exists())
            assertFalse(File(tempDir, "ota/existing.apk.tmp").exists())
        } finally {
            tempDir.deleteRecursively()
        }
    }

    @Test
    fun otaSha256AndParseOtaReleaseJsonNormalizeUppercaseAndNull() {
        val validUpper = "  " + "A1B2C3D4".repeat(8) + "  "
        val validLower = "a1b2c3d4".repeat(8)
        assertEquals(validLower, OtaSha256.normalizeOrNull(validUpper))
        assertNull(OtaSha256.normalizeOrNull(""))
        assertNull(OtaSha256.normalizeOrNull("abc123"))

        val parsedUpper = CloudSyncClient.parseOtaReleaseJson(
            """{"version":"1.0.109","build":209,"android":{"version":"1.0.109","versionCode":209,"apkUrl":"https://zspeak.example.com/app.apk","sha256":"$validUpper"}}""",
        )
        assertEquals(validLower, parsedUpper.android?.sha256)

        val parsedNull = CloudSyncClient.parseOtaReleaseJson(
            """{"version":"1.0.109","build":209,"android":{"version":"1.0.109","versionCode":209,"apkUrl":"https://zspeak.example.com/app.apk","sha256":null}}""",
        )
        assertEquals("", parsedNull.android?.sha256)
    }
}
