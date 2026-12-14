package com.zspeak.android

import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.BufferedInputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

private data class CloudCapturedReq(
    val method: String,
    val path: String,
    val headers: Map<String, String>,
    val bodyText: String,
)

private data class CloudStubResp(
    val statusCode: Int,
    val body: String,
    val headers: Map<String, String> = emptyMap(),
)

private class CloudLocalStubServer(
    private val handler: (CloudCapturedReq) -> CloudStubResp,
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
                        val req = readReq(input) ?: return@execute
                        val resp = handler(req)
                        val bodyBytes = resp.body.toByteArray(StandardCharsets.UTF_8)
                        val header = buildString {
                            append("HTTP/1.1 ${resp.statusCode} OK\r\n")
                            append("Content-Type: application/json; charset=utf-8\r\n")
                            append("Content-Length: ${bodyBytes.size}\r\n")
                            for ((k, v) in resp.headers) {
                                append("$k: $v\r\n")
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

    private fun readReq(input: BufferedInputStream): CloudCapturedReq? {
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
        val len = headers["content-length"]?.toIntOrNull() ?: 0
        val body = ByteArray(len)
        var read = 0
        while (read < len) {
            val n = input.read(body, read, len - read)
            if (n <= 0) break
            read += n
        }
        return CloudCapturedReq(method, path, headers, String(body, 0, read, StandardCharsets.UTF_8))
    }
}

class CloudSyncManagerTest {

    private var server: CloudLocalStubServer? = null

    @After
    fun tearDown() {
        server?.stop()
        server = null
    }

    private fun newFixture(): TestFixture {
        val dir = Files.createTempDirectory("zspeak-cloud-sync-test-").toFile()
        val cipher = AesGcmSecretCipher.inMemoryForTests()
        val pairingStore = PairingStore(InMemoryKeyValueStore(), cipher)
        val authStore = CloudAuthStore(InMemoryKeyValueStore(), cipher)
        val historyStore = TranscriptionHistoryStore(dir)
        val vocabStore = AndroidVocabularyStore(dir)
        val manager = CloudSyncManager(
            authStore = authStore,
            pairingStore = pairingStore,
            historyStore = historyStore,
            vocabularyStore = vocabStore,
            cloudClient = CloudSyncClient(),
            remoteApiClient = ZSpeakApiClient(),
            appVersionProvider = { "1.0.103" },
            deviceNameProvider = { "Pixel 8" },
        )
        return TestFixture(dir, pairingStore, authStore, historyStore, vocabStore, manager)
    }

    private data class TestFixture(
        val dir: java.io.File,
        val pairingStore: PairingStore,
        val authStore: CloudAuthStore,
        val historyStore: TranscriptionHistoryStore,
        val vocabStore: AndroidVocabularyStore,
        val manager: CloudSyncManager,
    ) {
        fun cleanup() {
            dir.deleteRecursively()
        }
    }

    @Test
    fun batchesRespectUtf8EscapingAndNeverSplitAnItem() {
        val now = CloudIsoTime.nowIso()
        val items = (1..5).map {
            CloudTranscriptionItem(
                id = UUID.randomUUID().toString(),
                text = "Olá 🔉 \"teste\"\n".repeat(40),
                recordedAt = now,
                updatedAt = now,
            )
        }
        val request = CloudSyncPushRequest(
            transcriptions = items,
            preferences = CloudPreferencesPayload(mapOf("android.hapticEnabled" to false), now),
        )
        val max = request.copy(transcriptions = items.take(1)).toJson().toString().toByteArray().size
        val batches = request.batches(max)
        assertTrue(batches.size > 1)
        assertEquals(items, batches.flatMap { it.transcriptions })
        assertEquals(1, batches.count { it.preferences != null })
        assertTrue(batches.all { it.toJson().toString().toByteArray().size <= max })
        assertTrue(runCatching { request.batches(180) }.exceptionOrNull() is CloudApiException.ServerError)
        assertTrue(CloudSyncPushRequest().batches().isEmpty())
    }

    @Test
    fun rejectedPushAndChangesDuringUploadRemainPending() {
        val fx = newFixture()
        try {
            val id = UUID.randomUUID().toString()
            var pushes = 0
            server = CloudLocalStubServer { req ->
                if (req.path.startsWith("/api/sync?")) {
                    CloudStubResp(200, """{"ok":true,"serverTime":"2026-12-09T05:00:00.000Z","nextCursor":"cursor"}""")
                } else {
                    pushes++
                    if (pushes == 2) fx.manager.recordLocalTranscription(id, "Editado durante envio")
                    val skipped = if (pushes == 1) 1 else 0
                    CloudStubResp(200, """{"ok":true,"applied":{"skippedCrossTenant":$skipped}}""")
                }
            }.also { it.start() }
            fx.authStore.baseUrl = server!!.baseUrl
            fx.authStore.saveAuthSession("token", CloudUserProfile("u-a", "a@zspeak.app", "Conta A"))
            fx.manager.recordLocalTranscription(id, "Antes do envio")
            assertFalse(fx.manager.syncNow().ok)
            assertTrue(id in fx.authStore.dirtyHistoryIds)
            assertTrue(fx.manager.syncNow().ok)
            assertTrue(id in fx.authStore.dirtyHistoryIds)
            assertTrue(fx.manager.syncNow().ok)
            assertFalse(id in fx.authStore.dirtyHistoryIds)
            assertEquals(3, pushes)
        } finally {
            fx.cleanup()
        }
    }

    @Test
    fun registerSendsOptionalInviteCodeAndHandlesClosedRegistration403() {
        val receivedBodies = mutableListOf<JSONObject>()
        server = CloudLocalStubServer { req ->
            when (req.path) {
                "/api/auth/register" -> {
                    val body = JSONObject(req.bodyText)
                    receivedBodies.add(body)
                    if (body.optString("inviteCode") != "BETA-2026") {
                        CloudStubResp(
                            403,
                            """{"error":"Convite inválido","code":"INVALID_INVITE_CODE"}""",
                        )
                    } else {
                        CloudStubResp(
                            201,
                            """
                            {
                              "ok": true,
                              "token": "cloud-tok-reg",
                              "expiresAt": "2027-01-01T00:00:00Z",
                              "user": { "id": "u-1", "email": "dev@zspeak.app", "name": "Michel", "entitlements": [] }
                            }
                            """.trimIndent(),
                        )
                    }
                }
                "/api/sync?limit=200" -> CloudStubResp(
                    200,
                    """{"ok":true,"serverTime":"2026-12-09T01:00:00.000Z","nextCursor":"v1.cur0","hasMore":false,"vocabulary":[],"transcriptions":[],"correctionPrompts":[],"preferences":null}""",
                )
                "/api/sync/push" -> CloudStubResp(
                    200,
                    """{"ok":true,"serverTime":"2026-12-09T01:00:01.000Z","applied":{"vocabulary":0,"transcriptions":0,"correctionPrompts":0,"preferences":true}}""",
                )
                else -> CloudStubResp(404, """{"error":"not found"}""")
            }
        }.also { it.start() }

        val fx = newFixture()
        try {
            // Sem inviteCode -> erro 403 claro.
            try {
                fx.manager.register(
                    baseUrl = server!!.baseUrl,
                    name = "Michel",
                    email = "dev@zspeak.app",
                    password = "Password123",
                    inviteCode = null,
                )
                fail("Esperava CloudApiException.RegistrationClosed")
            } catch (e: CloudApiException.RegistrationClosed) {
                assertEquals("INVALID_INVITE_CODE", e.code)
                assertFalse(receivedBodies.last().has("inviteCode"))
            }

            // Com inviteCode válido -> cadastra, salva token cifrado e sincroniza.
            val outcome = fx.manager.register(
                baseUrl = server!!.baseUrl,
                name = "Michel",
                email = "dev@zspeak.app",
                password = "Password123",
                inviteCode = "BETA-2026",
            )
            assertTrue(outcome.ok)
            assertEquals("BETA-2026", receivedBodies.last().optString("inviteCode"))
            assertTrue(fx.manager.isAuthenticated)
            assertEquals("v1.cur0", fx.authStore.lastSyncCursor)
            assertTrue(outcome.pushedPreferences)
        } finally {
            fx.cleanup()
        }
    }

    @Test
    fun paginatedPullAdvancesNextCursorAndDirtyFlagPushesOfflineClockSkewItems() {
        val pullPaths = mutableListOf<String>()
        val pushedPayloads = mutableListOf<JSONObject>()
        val idRemote1 = UUID.randomUUID().toString()
        val idRemote2 = UUID.randomUUID().toString()
        val idOfflineLocal = UUID.randomUUID().toString()
        val vocabRemoteId = UUID.randomUUID().toString()

        server = CloudLocalStubServer { req ->
            when {
                req.path.startsWith("/api/sync?") && !req.path.contains("cursor=") -> {
                    pullPaths.add(req.path)
                    CloudStubResp(
                        200,
                        """
                        {
                          "ok": true,
                          "serverTime": "2026-12-09T02:00:00.000Z",
                          "nextCursor": "v1.page1",
                          "hasMore": true,
                          "vocabulary": [
                            {
                              "id": "$vocabRemoteId",
                              "term": "Antigravity",
                              "aliases": ["anti-gravity"],
                              "weight": 10.0,
                              "context": "global",
                              "isEnabled": true,
                              "updatedAt": "2026-12-09T01:50:00.000Z",
                              "deletedAt": null
                            }
                          ],
                          "transcriptions": [
                            {
                              "id": "$idRemote1",
                              "text": "Ditando no Mac página 1",
                              "recordedAt": "2026-12-09T01:55:00.000Z",
                              "modelName": "Parakeet Ultra",
                              "origin": "local",
                              "devicePlatform": "macos",
                              "updatedAt": "2026-12-09T01:55:00.000Z"
                            }
                          ],
                          "correctionPrompts": [],
                          "preferences": null
                        }
                        """.trimIndent(),
                    )
                }
                req.path.contains("cursor=v1.page1") -> {
                    pullPaths.add(req.path)
                    CloudStubResp(
                        200,
                        """
                        {
                          "ok": true,
                          "serverTime": "2026-12-09T02:00:01.000Z",
                          "nextCursor": "v1.page2",
                          "hasMore": false,
                          "vocabulary": [],
                          "transcriptions": [
                            {
                              "id": "$idRemote2",
                              "text": "Ditando no iPhone página 2",
                              "recordedAt": "2026-12-09T01:59:00.000Z",
                              "modelName": "Parakeet Ultra",
                              "origin": "mobile",
                              "devicePlatform": "ios",
                              "updatedAt": "2026-12-09T01:59:00.000Z"
                            }
                          ],
                          "correctionPrompts": [],
                          "preferences": {
                            "values": { "android.hapticEnabled": false, "mac.custom": "keep-me" },
                            "updatedAt": "2026-12-09T01:59:30.000Z"
                          }
                        }
                        """.trimIndent(),
                    )
                }
                req.path.contains("cursor=v1.page2") -> {
                    pullPaths.add(req.path)
                    CloudStubResp(
                        200,
                        """{"ok":true,"serverTime":"2026-12-09T02:05:00.000Z","nextCursor":"v1.page3","hasMore":false,"vocabulary":[],"transcriptions":[],"correctionPrompts":[],"preferences":null}""",
                    )
                }
                req.path == "/api/sync/push" -> {
                    pushedPayloads.add(JSONObject(req.bodyText))
                    CloudStubResp(
                        200,
                        """{"ok":true,"serverTime":"2026-12-09T02:05:02.000Z","applied":{"vocabulary":1,"transcriptions":1,"correctionPrompts":0,"preferences":false}}""",
                    )
                }
                else -> CloudStubResp(404, """{"error":"unexpected ${req.path}"}""")
            }
        }.also { it.start() }

        val fx = newFixture()
        try {
            fx.authStore.baseUrl = server!!.baseUrl
            fx.authStore.saveAuthSession(
                token = "tok-paginated",
                user = CloudUserProfile("u-pag", "michel@zspeak.app", "Michel"),
            )
            // Alias local customizado no mesmo termo "Antigravity" não deve ser descartado no initial pull!
            fx.vocabStore.addOrMerge("Antigravity", aliases = listOf("antibrary"))

            val firstSync = fx.manager.syncNow(userInitiated = true, pageLimit = 1)
            assertTrue(firstSync.ok)
            assertEquals(2, firstSync.pagesFetched)
            assertEquals("v1.page2", fx.authStore.lastSyncCursor)
            assertFalse("Preferência remota aplicada sem gerar dirty", fx.pairingStore.hapticEnabled)
            assertFalse(fx.authStore.preferencesDirty)

            // Verifica que as 2 páginas do histórico foram mescladas e o alias local foi preservado no merge!
            val page = fx.historyStore.page(0, 10)
            assertEquals(2, page.total)
            val mergedVocab = fx.vocabStore.activeEntries().first { it.term == "Antigravity" }
            assertTrue(mergedVocab.aliases.contains("anti-gravity"))
            assertTrue(mergedVocab.aliases.contains("antibrary"))
            assertEquals(vocabRemoteId, mergedVocab.id)

            // Agora cria uma transcrição offline com timestamp ANTIGO (clock skew de 2h atrás!)
            // Mesmo com relógio atrasado, dirty-flag garante que ela seja enviada no próximo sync!
            fx.historyStore.append(
                id = idOfflineLocal,
                text = "Ditado offline com relógio atrasado",
                timestampEpochSeconds = 1_700_000_000.0,
            )
            fx.authStore.markHistoryDirty(idOfflineLocal)

            val secondSync = fx.manager.syncNow(userInitiated = true)
            assertTrue(secondSync.ok)
            assertEquals(1, secondSync.pushedTranscriptions)
            assertFalse("Preferências não foram reenviadas sem mudança", secondSync.pushedPreferences)
            assertTrue(fx.authStore.dirtyHistoryIds.isEmpty())

            val lastPushTrans = pushedPayloads.last().getJSONArray("transcriptions")
            assertEquals(1, lastPushTrans.length())
            assertEquals(idOfflineLocal, lastPushTrans.getJSONObject(0).getString("id"))
        } finally {
            fx.cleanup()
        }
    }

    @Test
    fun unauthorized401AndLogoutNeverWipeLocalDataAndChangePassword400KeepsSession() {
        val localId = UUID.randomUUID().toString()
        var syncShouldReturn401 = false

        server = CloudLocalStubServer { req ->
            when {
                req.path == "/api/auth/change-password" -> {
                    val body = JSONObject(req.bodyText)
                    if (body.optString("currentPassword") != "Certissima1") {
                        CloudStubResp(
                            400,
                            """{"error":"Senha atual incorreta","code":"INVALID_CURRENT_PASSWORD"}""",
                        )
                    } else {
                        CloudStubResp(200, """{"ok":true}""")
                    }
                }
                req.path == "/api/auth/logout" -> CloudStubResp(200, """{"ok":true}""")
                req.path.startsWith("/api/sync") && syncShouldReturn401 ->
                    CloudStubResp(401, """{"error":"Sessão expirada"}""")
                else -> CloudStubResp(404, """{"error":"not found"}""")
            }
        }.also { it.start() }

        val fx = newFixture()
        try {
            fx.authStore.baseUrl = server!!.baseUrl
            fx.authStore.saveAuthSession(
                token = "tok-alive",
                user = CloudUserProfile("u-sec", "michel@zspeak.app", "Michel"),
            )
            fx.manager.recordLocalTranscription(id = localId, text = "Nota offline preciosa")
            fx.manager.addOrMergeVocabulary(term = "zspeak", aliases = listOf("Zpeak"))

            // 1) change-password com senha atual errada -> HTTP 400 -> NÃO derruba sessão nem apaga dados!
            try {
                fx.manager.changePassword("Errada123", "NovaSenha123")
                fail("Esperava InvalidCurrentPassword")
            } catch (e: CloudApiException.InvalidCurrentPassword) {
                assertTrue(e.message!!.contains("Senha atual"))
                assertTrue("Sessão deve continuar autenticada em 400", fx.manager.isAuthenticated)
                assertFalse(fx.manager.isSessionExpired)
            }

            // 2) HTTP 401 no sync -> marca sessionExpired, pede re-login, ZERO wipe de dados locais!
            syncShouldReturn401 = true
            val expiredOutcome = fx.manager.syncNow(userInitiated = true)
            assertFalse(expiredOutcome.ok)
            assertTrue(expiredOutcome.sessionExpired)
            assertTrue(fx.manager.isSessionExpired)
            assertFalse(fx.manager.isAuthenticated)
            assertNull(fx.authStore.token)
            assertNotNull("Perfil preservado para re-login", fx.authStore.currentUser)
            assertEquals(1, fx.historyStore.activeCount())
            assertEquals(1, fx.vocabStore.activeEntries().size)
            assertTrue("Dirty-flag preservado para enviar após re-login", fx.authStore.dirtyHistoryIds.contains(localId))

            // 3) Logout explícito também preserva dados locais!
            fx.authStore.saveAuthSession("tok-alive-2", CloudUserProfile("u-sec", "michel@zspeak.app", "Michel"))
            fx.manager.logout()
            assertFalse(fx.manager.isAuthenticated)
            assertNull(fx.authStore.currentUser)
            assertEquals(1, fx.historyStore.activeCount())
            assertEquals(1, fx.vocabStore.activeEntries().size)
        } finally {
            fx.cleanup()
        }
    }

    @Test
    fun otaChecksCloudEndpointFirstAndFallsBackToRemoteBridgeEndpoint() {
        var cloudOtaStatus = 200
        val requestedPaths = mutableListOf<String>()

        server = CloudLocalStubServer { req ->
            requestedPaths.add(req.path)
            when (req.path) {
                "/api/ota/latest" -> {
                    if (cloudOtaStatus == 200) {
                        CloudStubResp(
                            200,
                            """{"ok":true,"version":"1.0.104","build":204,"android":{"version":"1.0.104","versionCode":204,"apkUrl":"https://cdn.example/cloud.apk","sha256":"aaa"}}""",
                        )
                    } else {
                        CloudStubResp(404, """{"error":"not found"}""")
                    }
                }
                "/v1/ota/latest" -> CloudStubResp(
                    200,
                    """{"ok":true,"version":"1.0.105","build":205,"android":{"version":"1.0.105","versionCode":205,"apkUrl":"https://cdn.example/bridge.apk","sha256":"bbb"}}""",
                )
                else -> CloudStubResp(404, """{"error":"not found"}""")
            }
        }.also { it.start() }

        val fx = newFixture()
        try {
            fx.authStore.baseUrl = server!!.baseUrl
            fx.authStore.saveAuthSession("cloud-tok", CloudUserProfile("u-ota", "a@b.com", "A"))
            val pairing = PairingConfig(server!!.baseUrl, "bridge-tok")
            fx.pairingStore.save(pairing)

            // Prioriza /api/ota/latest quando disponível.
            val fromCloud = fx.manager.fetchLatestOtaWithFallback(pairingConfig = pairing)
            assertEquals("1.0.104", fromCloud?.version)
            assertEquals(listOf("/api/ota/latest"), requestedPaths)

            // Quando /api/ota/latest retorna 404, faz fallback automático para /v1/ota/latest.
            requestedPaths.clear()
            cloudOtaStatus = 404
            val fromBridge = fx.manager.fetchLatestOtaWithFallback(pairingConfig = pairing)
            assertEquals("1.0.105", fromBridge?.version)
            assertEquals(listOf("/api/ota/latest", "/v1/ota/latest"), requestedPaths)
        } finally {
            fx.cleanup()
        }
    }

    @Test
    fun concurrentSyncNowQueuesPendingResyncAndRunsSecondCycle() {
        val enteredFirstPull = CountDownLatch(1)
        val allowFirstPullFinish = CountDownLatch(1)
        var pullCalls = 0

        val stubClient = object : CloudSyncClientApi {
            override fun register(baseUrl: String, name: String, email: String, password: String, inviteCode: String?, deviceName: String, appVersion: String) =
                throw UnsupportedOperationException()
            override fun login(baseUrl: String, email: String, password: String, deviceName: String, appVersion: String) =
                throw UnsupportedOperationException()
            override fun logout(baseUrl: String, token: String) = Unit
            override fun changePassword(baseUrl: String, token: String, currentPassword: String, newPassword: String, revokeOtherSessions: Boolean) = Unit
            override fun listSessions(baseUrl: String, token: String) = emptyList<CloudSessionInfo>()
            override fun revokeSession(baseUrl: String, token: String, sessionId: String) = Unit
            override fun fetchLatestOta(baseUrl: String, token: String): OtaReleaseInfo? = null

            override fun pullSync(baseUrl: String, token: String, cursor: String?, since: String?, limit: Int): CloudSyncPullResponse {
                pullCalls += 1
                if (pullCalls == 1) {
                    enteredFirstPull.countDown()
                    allowFirstPullFinish.await(3, TimeUnit.SECONDS)
                }
                return CloudSyncPullResponse(
                    ok = true,
                    serverTime = "2026-12-09T03:00:0$pullCalls.000Z",
                    nextCursor = "v1.c$pullCalls",
                    hasMore = false,
                )
            }

            override fun pushSync(baseUrl: String, token: String, payload: CloudSyncPushRequest): CloudSyncPushResponse =
                CloudSyncPushResponse(ok = true, serverTime = "2026-12-09T03:00:09.000Z")
        }

        val dir = Files.createTempDirectory("zspeak-pending-resync-").toFile()
        val cipher = AesGcmSecretCipher.inMemoryForTests()
        val authStore = CloudAuthStore(InMemoryKeyValueStore(), cipher).apply {
            saveAuthSession("tok-r", CloudUserProfile("u-r", "r@zspeak.app", "R"))
        }
        val manager = CloudSyncManager(
            authStore = authStore,
            pairingStore = PairingStore(InMemoryKeyValueStore(), cipher),
            historyStore = TranscriptionHistoryStore(dir),
            vocabularyStore = AndroidVocabularyStore(dir),
            cloudClient = stubClient,
            deviceNameProvider = { "Pixel" },
        )

        val executor = Executors.newSingleThreadExecutor()
        try {
            val future = executor.submit<CloudSyncOutcome> { manager.syncNow(userInitiated = true) }
            assertTrue(enteredFirstPull.await(3, TimeUnit.SECONDS))
            // Enquanto o 1º sync ainda está rodando, dispara um 2º syncNow -> deve marcar pendingResync.
            val concurrent = manager.syncNow(userInitiated = false)
            assertTrue(concurrent.ok)
            allowFirstPullFinish.countDown()

            val finalOutcome = future.get(5, TimeUnit.SECONDS)
            assertTrue(finalOutcome.ok)
            assertEquals("Deve executar 2º ciclo automático por pendingResync", 2, pullCalls)
            assertEquals("v1.c2", authStore.lastSyncCursor)
        } finally {
            executor.shutdownNow()
            dir.deleteRecursively()
        }
    }

    @Test
    fun accountALogoutThenAccountBLoginIsolatesDataAndNeverLeaksAcrossTenants() {
        val idA = UUID.randomUUID().toString()
        val idB = UUID.randomUUID().toString()
        val vocabBId = UUID.randomUUID().toString()
        val pushedByToken = mutableMapOf<String, MutableList<JSONObject>>()

        server = CloudLocalStubServer { req ->
            val auth = req.headers["authorization"].orEmpty()
            when {
                req.path == "/api/auth/login" -> {
                    val body = JSONObject(req.bodyText)
                    if (body.optString("email") == "conta-a@zspeak.app") {
                        CloudStubResp(
                            200,
                            """{"ok":true,"token":"tok-conta-a","expiresAt":"2027-01-01T00:00:00Z","user":{"id":"user-a","email":"conta-a@zspeak.app","name":"Conta A","entitlements":[]}}""",
                        )
                    } else {
                        CloudStubResp(
                            200,
                            """{"ok":true,"token":"tok-conta-b","expiresAt":"2027-01-01T00:00:00Z","user":{"id":"user-b","email":"conta-b@zspeak.app","name":"Conta B","entitlements":[]}}""",
                        )
                    }
                }
                req.path == "/api/auth/logout" -> CloudStubResp(200, """{"ok":true}""")
                req.path.startsWith("/api/sync?") && auth == "Bearer tok-conta-a" -> CloudStubResp(
                    200,
                    """{"ok":true,"serverTime":"2026-12-09T04:00:00.000Z","nextCursor":"v1.a1","hasMore":false,"vocabulary":[],"transcriptions":[],"correctionPrompts":[],"preferences":{"values":{"pasteMode":"clipboard","android.hapticEnabled":true},"updatedAt":"2026-12-09T03:50:00.000Z"}}""",
                )
                req.path.startsWith("/api/sync?") && auth == "Bearer tok-conta-b" -> CloudStubResp(
                    200,
                    """
                    {
                      "ok": true,
                      "serverTime": "2026-12-09T04:05:00.000Z",
                      "nextCursor": "v1.b1",
                      "hasMore": false,
                      "vocabulary": [
                        {"id":"$vocabBId","term":"Terraform","aliases":[],"weight":10.0,"context":"global","isEnabled":true,"updatedAt":"2026-12-09T04:04:00.000Z"}
                      ],
                      "transcriptions": [
                        {"id":"$idB","text":"Texto exclusivo da Conta B","recordedAt":"2026-12-09T04:04:00.000Z","modelName":"Parakeet Ultra","origin":"local","updatedAt":"2026-12-09T04:04:00.000Z"}
                      ],
                      "correctionPrompts": [],
                      "preferences": null
                    }
                    """.trimIndent(),
                )
                req.path == "/api/sync/push" -> {
                    pushedByToken.getOrPut(auth) { mutableListOf() }.add(JSONObject(req.bodyText))
                    CloudStubResp(
                        200,
                        """{"ok":true,"serverTime":"2026-12-09T04:06:00.000Z","applied":{"vocabulary":0,"transcriptions":0,"correctionPrompts":0,"preferences":false}}""",
                    )
                }
                else -> CloudStubResp(404, """{"error":"unexpected ${req.path}"}""")
            }
        }.also { it.start() }

        val fx = newFixture()
        try {
            // 1) Conta A faz login, cria dados locais e sincroniza.
            assertTrue(fx.manager.login(server!!.baseUrl, "conta-a@zspeak.app", "Password123").ok)
            fx.manager.recordLocalTranscription(id = idA, text = "Segredo da Conta A")
            fx.manager.addOrMergeVocabulary(term = "SegredoA", aliases = listOf("segredo a"))
            fx.pairingStore.lastText = "Segredo da Conta A"
            assertTrue(fx.manager.syncNow(userInitiated = true).ok)
            assertEquals("user-a", fx.authStore.lastSyncedUserId)

            // 2) Logout preserva dados localmente enquanto ninguém trocou de conta.
            fx.manager.logout()
            assertFalse(fx.manager.isAuthenticated)
            assertEquals("user-a", fx.authStore.lastSyncedUserId)
            assertEquals(1, fx.historyStore.activeCount())
            assertEquals(1, fx.vocabStore.activeEntries().size)

            // 3) Re-login na MESMA Conta A mantém dados locais intactos.
            assertTrue(fx.manager.login(server!!.baseUrl, "conta-a@zspeak.app", "Password123").ok)
            assertEquals(1, fx.historyStore.activeCount())
            assertTrue(fx.vocabStore.activeEntries().any { it.term == "SegredoA" })

            val offlineId = UUID.randomUUID().toString()
            fx.manager.recordLocalTranscription(offlineId, "Texto ainda sem confirmação")
            fx.manager.addOrMergeVocabulary("TermoPendente")
            val audio = PendingAudioRetryStore(fx.dir) { fx.authStore.localOwner }
            audio.save(byteArrayOf(1, 2), "pendente-a")

            // 4) Logout seguido de login na Conta B isola completamente os stores e ZERO vazamento no push!
            fx.manager.logout()
            assertTrue(fx.manager.login(server!!.baseUrl, "conta-b@zspeak.app", "Password123").ok)

            val pushesForB = pushedByToken["Bearer tok-conta-b"].orEmpty()
            for (payload in pushesForB) {
                val transJson = payload.optJSONArray("transcriptions")?.toString().orEmpty()
                val vocabJson = payload.optJSONArray("vocabulary")?.toString().orEmpty()
                assertFalse("Histórico da Conta A jamais pode vazar para Conta B", transJson.contains("Segredo da Conta A"))
                assertFalse("Vocabulário da Conta A jamais pode vazar para Conta B", vocabJson.contains("SegredoA"))
            }
            assertEquals(listOf("Texto exclusivo da Conta B"), fx.historyStore.page(0, 10).items.map { it.text })
            assertEquals(listOf("Terraform"), fx.vocabStore.activeEntries().map { it.term })
            assertEquals("user-b", fx.authStore.lastSyncedUserId)
            assertTrue("O primeiro pull não deve devolver ao servidor os dados baixados", pushesForB.isEmpty())
            assertFalse(audio.hasPendingAudio())

            fx.manager.logout()
            assertTrue(fx.manager.login(server!!.baseUrl, "conta-a@zspeak.app", "Password123").ok)
            assertEquals(listOf("Texto ainda sem confirmação"), fx.historyStore.page(0, 10).items.map { it.text })
            assertEquals(listOf("TermoPendente"), fx.vocabStore.activeEntries().map { it.term })
            assertTrue(pushedByToken.getValue("Bearer tok-conta-a").last().toString().contains(offlineId))
            assertTrue(fx.authStore.dirtyHistoryIds.isEmpty())
            assertTrue(fx.authStore.dirtyVocabularyIds.isEmpty())
            assertEquals("pendente-a", audio.metadata()?.requestId)
            assertTrue(fx.dir.listFiles().orEmpty().none { it.name.startsWith("pending-sync-") })
        } finally {
            fx.cleanup()
        }
    }

    @Test
    fun concurrentOfflineAndroidPrefEditPreservesRemoteDesktopPasteModeOnPush() {
        var pushedPrefsPayload: JSONObject? = null
        server = CloudLocalStubServer { req ->
            when {
                req.path.startsWith("/api/sync?") -> CloudStubResp(
                    200,
                    """
                    {
                      "ok": true,
                      "serverTime": "2026-12-09T05:00:00.000Z",
                      "nextCursor": "v1.pref2",
                      "hasMore": false,
                      "vocabulary": [],
                      "transcriptions": [],
                      "correctionPrompts": [],
                      "preferences": {
                        "values": {
                          "pasteMode": "clipboard",
                          "mac.autoPolish": true,
                          "android.hapticEnabled": true
                        },
                        "updatedAt": "2026-12-09T04:50:00.000Z"
                      }
                    }
                    """.trimIndent(),
                )
                req.path == "/api/sync/push" -> {
                    pushedPrefsPayload = JSONObject(req.bodyText).optJSONObject("preferences")
                    CloudStubResp(
                        200,
                        """{"ok":true,"serverTime":"2026-12-09T05:00:01.000Z","applied":{"vocabulary":0,"transcriptions":0,"correctionPrompts":0,"preferences":true}}""",
                    )
                }
                else -> CloudStubResp(404, """{"error":"unexpected ${req.path}"}""")
            }
        }.also { it.start() }

        val fx = newFixture()
        try {
            fx.authStore.baseUrl = server!!.baseUrl
            fx.authStore.saveAuthSession("tok-pref", CloudUserProfile("u-pref", "p@zspeak.app", "P"))
            fx.authStore.lastSyncedUserId = "u-pref"
            fx.authStore.lastSyncCursor = "v1.pref1"
            // Cache anterior tinha `pasteMode = "instant"` antes de o Mac/Windows mudar para `"clipboard"`.
            fx.authStore.cachedCloudPreferencesJson = """{"pasteMode":"instant","android.hapticEnabled":true}"""

            // Edição offline mais recente no Android (t = 04:55 > remoto 04:50).
            fx.pairingStore.hapticEnabled = false
            fx.authStore.markPreferencesDirty("2026-12-09T04:55:00.000Z")

            val outcome = fx.manager.syncNow(userInitiated = true)
            assertTrue(outcome.ok)
            assertTrue(outcome.pushedPreferences)
            assertFalse("Edição offline mais recente do Android vence LWW para android.hapticEnabled", fx.pairingStore.hapticEnabled)

            val pushedValues = pushedPrefsPayload?.optJSONObject("values")
            assertNotNull(pushedValues)
            assertEquals("Chave desktop remota deve ser preservada no push", "clipboard", pushedValues!!.optString("pasteMode"))
            assertEquals(true, pushedValues.optBoolean("mac.autoPolish"))
            assertEquals(false, pushedValues.optBoolean(CloudSyncManager.PREF_ANDROID_HAPTICS))
        } finally {
            fx.cleanup()
        }
    }
}
