import AVFoundation
import Foundation
import Network
import Testing
@testable import zspeak

@Suite("Onda2RemoteSync")
struct Onda2RemoteSyncTests {

    private func makeIsolatedDefaults(prefix: String) -> TestUserDefaults {
        TestUserDefaults(prefix: prefix)
    }

    private func makeTmpDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zspeak-onda2-rs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Envia apenas o cabeçalho bruto via TCP e lê a resposta HTTP sem enviar nenhum byte de body.
    private func sendRawAndReadStatus(port: UInt16, raw: Data) async throws -> String {
        let nwPort = try #require(NWEndpoint.Port(rawValue: port))
        let connection = NWConnection(host: "127.0.0.1", port: nwPort, using: .tcp)
        defer { connection.cancel() }

        return try await withCheckedThrowingContinuation { continuation in
            final class RawProbe: @unchecked Sendable {
                private let connection: NWConnection
                private let continuation: CheckedContinuation<String, Error>
                private let raw: Data
                private let lock = NSLock()
                private var resumed = false
                private var buffer = Data()

                init(connection: NWConnection, raw: Data, continuation: CheckedContinuation<String, Error>) {
                    self.connection = connection
                    self.raw = raw
                    self.continuation = continuation
                }

                func start() {
                    let queue = DispatchQueue(label: "zspeak.test.onda2.rawprobe.\(UUID().uuidString)")
                    connection.stateUpdateHandler = { state in
                        switch state {
                        case .ready:
                            self.connection.send(content: self.raw, completion: .contentProcessed { error in
                                if let error {
                                    self.finish(.failure(error))
                                    return
                                }
                                self.readLoop()
                            })
                        case .failed(let error):
                            self.finish(.failure(error))
                        case .cancelled:
                            self.finish(.failure(CancellationError()))
                        default:
                            break
                        }
                    }
                    connection.start(queue: queue)
                }

                private func readLoop() {
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, error in
                        if let data, !data.isEmpty {
                            self.lock.lock()
                            self.buffer.append(data)
                            let text = String(data: self.buffer, encoding: .utf8)
                            self.lock.unlock()
                            if let text, text.contains("\r\n\r\n") {
                                self.finish(.success(text))
                                return
                            }
                        }
                        if isComplete {
                            self.lock.lock()
                            let text = String(data: self.buffer, encoding: .utf8) ?? ""
                            self.lock.unlock()
                            self.finish(.success(text))
                            return
                        }
                        if let error {
                            self.lock.lock()
                            let buffered = self.buffer
                            self.lock.unlock()
                            if !buffered.isEmpty, let text = String(data: buffered, encoding: .utf8) {
                                self.finish(.success(text))
                            } else {
                                self.finish(.failure(error))
                            }
                            return
                        }
                        self.readLoop()
                    }
                }

                private func finish(_ result: Result<String, Error>) {
                    lock.lock()
                    let already = resumed
                    resumed = true
                    lock.unlock()
                    guard !already else { return }
                    connection.stateUpdateHandler = nil
                    continuation.resume(with: result)
                }
            }
            RawProbe(connection: connection, raw: raw, continuation: continuation).start()
        }
    }

    // MARK: - SC-1: Validação pré-body, parser chunked O(n) e concorrência de uploads

    @Test("SC-1: parseHead valida cabeçalhos conflitantes, Content-Length inválido e limite 64 KB")
    func testParseHeadValidation() {
        let conflictingBoth = Data(
            "POST /v1/transcribe HTTP/1.1\r\nTransfer-Encoding: chunked\r\nContent-Length: 4\r\n\r\n".utf8
        )
        if case .invalid(let status, _) = RemoteHTTPParser.parseHead(conflictingBoth) {
            #expect(status == 400)
        } else {
            Issue.record("Esperado 400 quando Transfer-Encoding e Content-Length coexistem")
        }

        let conflictingLengths = Data(
            "POST /v1/transcribe HTTP/1.1\r\nContent-Length: 4\r\nContent-Length: 8\r\n\r\n".utf8
        )
        if case .invalid(let status, _) = RemoteHTTPParser.parseHead(conflictingLengths) {
            #expect(status == 400)
        } else {
            Issue.record("Esperado 400 para Content-Length conflitante")
        }

        let signedLength = Data(
            "POST /v1/transcribe HTTP/1.1\r\nContent-Length: +4\r\n\r\n".utf8
        )
        if case .invalid(let status, _) = RemoteHTTPParser.parseHead(signedLength) {
            #expect(status == 400)
        } else {
            Issue.record("Esperado 400 para Content-Length com sinal")
        }

        let oversizedHeader = Data("POST /v1/transcribe HTTP/1.1\r\nX-Pad: ".utf8)
            + Data(repeating: UInt8(ascii: "a"), count: RemoteHTTPParser.maxHeaderBytes + 16)
            + Data("\r\n\r\n".utf8)
        if case .invalid(let status, _) = RemoteHTTPParser.parseHead(oversizedHeader) {
            #expect(status == 400)
        } else {
            Issue.record("Esperado 400 para cabeçalho > 64 KB")
        }
    }

    @Test("SC-1: RemoteChunkedBodyDecoder decodifica byte a byte e em múltiplos chunks com complexidade O(n)")
    func testIncrementalChunkedDecoder() {
        let payload = Data("4;ext=foo\r\nWiki\r\n5\r\npedia\r\n0\r\nX-Trailer: 1\r\n\r\n".utf8)
        var byteDecoder = RemoteChunkedBodyDecoder(maxBodyBytes: 1024)
        var finished: Data?
        for i in payload.indices {
            let result = byteDecoder.feed(payload[i...i])
            switch result {
            case .incomplete:
                continue
            case .complete(let data):
                finished = data
            case .invalid(let code, let message):
                Issue.record("Erro inesperado \(code): \(message)")
                return
            }
        }
        #expect(finished == Data("Wikipedia".utf8))

        // Stress linear: 200 chunks de 4 KB (~800 KB) sem re-scan O(n²).
        let chunkBody = Data(repeating: 0x41, count: 4096)
        let chunkFrame = Data("1000\r\n".utf8) + chunkBody + Data("\r\n".utf8)
        var streamDecoder = RemoteChunkedBodyDecoder(maxBodyBytes: 2 * 1024 * 1024)
        let start = ContinuousClock.now
        for _ in 0..<200 {
            let res = streamDecoder.feed(chunkFrame[...])
            #expect(res == .incomplete)
        }
        let endResult = streamDecoder.feed(Data("0\r\n\r\n".utf8)[...])
        let elapsed = ContinuousClock.now - start
        guard case .complete(let assembled) = endResult else {
            Issue.record("Esperado conclusão do stream chunked")
            return
        }
        #expect(assembled.count == 200 * 4096)
        #expect(elapsed < .seconds(2))
    }

    @Test("SC-1: Servidor rejeita 401/400/404/405/413 logo após cabeçalho sem buffar body de 25 MB")
    @MainActor
    func testPreBodyHeaderRejectionAndChunkedUpload() async throws {
        let isolated = makeIsolatedDefaults(prefix: "zspeak.onda2.prebody")
        defer { isolated.cleanup() }
        isolated.defaults.set(false, forKey: RemoteBridgeServer.DefaultsKey.enabled)

        let server = RemoteBridgeServer(
            userDefaults: isolated.defaults,
            requestReadTimeoutSeconds: 3.0,
            transcribeSamples: { samples, _ in
                RemoteTranscriptionOutcome(text: "ok:\(samples.count)", durationSeconds: 0.1, processingMs: 5)
            }
        )
        let port = try await server.startAndWaitUntilReady(port: 0)
        defer { server.stop() }

        // 1. Não autenticado anunciando 25 MB -> 401 imediato sem enviar 1 byte de body
        let unauth25MB = Data(
            "POST /v1/transcribe HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 25000000\r\n\r\n".utf8
        )
        let unauthStart = ContinuousClock.now
        let unauthResp = try await sendRawAndReadStatus(port: port, raw: unauth25MB)
        #expect(unauthResp.contains("401 Unauthorized"))
        #expect(ContinuousClock.now - unauthStart < .seconds(2))

        // 2. GET autenticado com Content-Length > 0 -> 400 imediato sem body
        let getWithBody = Data(
            "GET /v1/ping HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(server.authToken)\r\nContent-Length: 1024\r\n\r\n".utf8
        )
        let getResp = try await sendRawAndReadStatus(port: port, raw: getWithBody)
        #expect(getResp.contains("400 Bad Request"))

        // 3. Rota inexistente anunciando 25 MB -> 404 imediato sem body
        let notFound25MB = Data(
            "POST /v1/nao-existe HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(server.authToken)\r\nContent-Length: 25000000\r\n\r\n".utf8
        )
        let notFoundResp = try await sendRawAndReadStatus(port: port, raw: notFound25MB)
        #expect(notFoundResp.contains("404 Not Found"))

        // 4. Método proibido anunciando 1 KB -> 405 imediato com Allow
        let badMethod = Data(
            "DELETE /v1/ping HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(server.authToken)\r\nContent-Length: 1024\r\n\r\n".utf8
        )
        let badMethodResp = try await sendRawAndReadStatus(port: port, raw: badMethod)
        #expect(badMethodResp.contains("405 Method Not Allowed"))
        #expect(badMethodResp.contains("Allow: GET"))

        // 5. Rota de controle anunciando 25 MB -> 413 imediato sem body
        let control25MB = Data(
            "POST /v1/remote/command HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(server.authToken)\r\nContent-Length: 25000000\r\n\r\n".utf8
        )
        let controlResp = try await sendRawAndReadStatus(port: port, raw: control25MB)
        #expect(controlResp.contains("413 Payload Too Large"))

        // 6. Upload /v1/transcribe acima de 25 MB -> 413 imediato sem body
        let uploadTooBig = Data(
            "POST /v1/transcribe HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(server.authToken)\r\nContent-Length: 26214401\r\n\r\n".utf8
        )
        let uploadTooBigResp = try await sendRawAndReadStatus(port: port, raw: uploadTooBig)
        #expect(uploadTooBigResp.contains("413 Payload Too Large"))

        // 7. Upload chunked válido em /v1/transcribe continua funcionando ponta a ponta
        let pcm = Data(count: 800 * 2) // 800 samples PCM16LE
        let half1 = pcm.prefix(600)
        let half2 = pcm.suffix(1000)
        var chunkedReq = Data(
            "POST /v1/transcribe HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(server.authToken)\r\nX-Audio-Format: pcm16le-16000-mono\r\nTransfer-Encoding: chunked\r\n\r\n".utf8
        )
        chunkedReq.append(Data("\(String(half1.count, radix: 16))\r\n".utf8))
        chunkedReq.append(half1)
        chunkedReq.append(Data("\r\n\(String(half2.count, radix: 16))\r\n".utf8))
        chunkedReq.append(half2)
        chunkedReq.append(Data("\r\n0\r\n\r\n".utf8))

        let chunkedResp = try await sendRawAndReadStatus(port: port, raw: chunkedReq)
        #expect(chunkedResp.contains("200 OK"))
        #expect(chunkedResp.contains("ok:800"))
    }

    @Test("SC-1: maxConcurrentUploads rejeita upload excedente com 503 sem bloquear /v1/ping")
    @MainActor
    func testMaxConcurrentUploadsLimit() async throws {
        let isolated = makeIsolatedDefaults(prefix: "zspeak.onda2.uploadlimit")
        defer { isolated.cleanup() }
        isolated.defaults.set(false, forKey: RemoteBridgeServer.DefaultsKey.enabled)

        var uploadStarted = false
        var releaseUpload: CheckedContinuation<Void, Never>?
        let server = RemoteBridgeServer(
            userDefaults: isolated.defaults,
            maxConcurrentConnections: 8,
            maxConcurrentUploads: 1,
            transcribeSamples: { _, _ in
                uploadStarted = true
                await withCheckedContinuation { continuation in
                    releaseUpload = continuation
                }
                return RemoteTranscriptionOutcome(text: "done", durationSeconds: 0.1, processingMs: 5)
            }
        )
        let port = try await server.startAndWaitUntilReady(port: 0)
        defer { server.stop() }

        let session = URLSession(configuration: .ephemeral)
        var uploadReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/transcribe")!)
        uploadReq.httpMethod = "POST"
        uploadReq.setValue("Bearer \(server.authToken)", forHTTPHeaderField: "Authorization")
        uploadReq.setValue("pcm16le-16000-mono", forHTTPHeaderField: "X-Audio-Format")
        uploadReq.httpBody = Data(count: 400)

        let firstUpload = Task {
            try await session.data(for: uploadReq)
        }

        let startDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !uploadStarted && ContinuousClock.now < startDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(uploadStarted)

        // 2º upload imediato (mesmo sem body) recebe 503
        let secondRaw = Data(
            "POST /v1/transcribe HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(server.authToken)\r\nContent-Length: 400\r\n\r\n".utf8
        )
        let secondResp = try await sendRawAndReadStatus(port: port, raw: secondRaw)
        #expect(secondResp.contains("503 Service Unavailable"))

        // Enquanto o upload está em curso, /v1/ping continua respondendo 200
        var pingReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/ping")!)
        pingReq.setValue("Bearer \(server.authToken)", forHTTPHeaderField: "Authorization")
        let (_, pingResp) = try await session.data(for: pingReq)
        #expect((pingResp as? HTTPURLResponse)?.statusCode == 200)

        // Libera o 1º upload e valida que o slot foi devolvido
        releaseUpload?.resume()
        let (_, firstResp) = try await firstUpload.value
        #expect((firstResp as? HTTPURLResponse)?.statusCode == 200)

        // Novo upload agora entra em slot livre (teste com erro 400 de áudio vazio é suficiente para passar pelo slot)
        let afterRaw = Data(
            "POST /v1/transcribe HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(server.authToken)\r\nContent-Length: 0\r\n\r\n".utf8
        )
        let afterResp = try await sendRawAndReadStatus(port: port, raw: afterRaw)
        #expect(!afterResp.contains("503 Service Unavailable"))
    }

    // MARK: - SC-3: localOnly fora de /v1/remote/history, token por dispositivo e aviso HTTP LAN

    @Test("SC-3: historyProvider de AppState oculta registros localOnly")
    @MainActor
    func testHistoryProviderFiltersLocalOnlyRecords() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let isolated = makeIsolatedDefaults(prefix: "zspeak.onda2.history")
        defer { isolated.cleanup() }

        let store = TranscriptionStore(baseDirectory: dir, userDefaults: isolated.defaults)
        _ = store.addRecord(text: "Público 1", modelName: "Parakeet", duration: 1.0, targetAppName: "Xcode", samples: nil, localOnly: false)
        _ = store.addRecord(text: "Privado localOnly", modelName: "Parakeet", duration: 2.0, targetAppName: "Notes", samples: nil, localOnly: true)
        _ = store.addRecord(text: "Público 2", modelName: "Parakeet", duration: 1.5, targetAppName: "Terminal", samples: nil, localOnly: false)

        let appState = AppState(skipBundlePermissionCheck: true)
        appState.store = store
        let provider = try #require(appState.remoteBridgeServer.historyProvider)
        let page = provider(0, 10)
        #expect(page.total == 2)
        #expect(!page.hasMore)
        #expect(page.items.map(\.text).contains("Privado localOnly") == false)
        #expect(Set(page.items.map(\.text)) == ["Público 1", "Público 2"])
    }

    @Test("SC-3: token revogável por dispositivo, compatibilidade legada e aviso sem TLS em localNetwork")
    @MainActor
    func testPerDeviceTokenRevocationAndLANWarning() async throws {
        let isolated = makeIsolatedDefaults(prefix: "zspeak.onda2.devtoken")
        defer { isolated.cleanup() }
        isolated.defaults.set(false, forKey: RemoteBridgeServer.DefaultsKey.enabled)
        isolated.defaults.set(RemoteBindScope.loopbackOnly.rawValue, forKey: RemoteBridgeServer.DefaultsKey.bindScope)

        let storage = InMemoryRemoteBridgeTokenStorage()
        let server = RemoteBridgeServer(userDefaults: isolated.defaults, tokenStorage: storage)
        #expect(!server.isPlaintextLANExposureActive)
        #expect(server.transportSecurityWarning == nil)

        server.bindScope = .localNetwork
        #expect(server.isPlaintextLANExposureActive)
        let warning = try #require(server.transportSecurityWarning)
        #expect(warning.contains("HTTP sem TLS"))
        server.bindScope = .loopbackOnly

        let tokenA = server.issueDeviceToken(for: "dev-a")
        let tokenB = server.issueDeviceToken(for: "dev-b")
        #expect(tokenA != tokenB)
        #expect(tokenA != server.authToken)
        #expect(storage.readDeviceTokens()["dev-a"] == tokenA)
        #expect(storage.readDeviceTokens()["dev-b"] == tokenB)

        let pairA = server.pairingURL(baseURL: "https://example.com", deviceId: "dev-a", masked: false)
        #expect(pairA.contains("token=\(tokenA)"))
        let maskedA = server.pairingURL(baseURL: "https://example.com", deviceId: "dev-a", masked: true)
        #expect(!maskedA.contains(tokenA))

        let port = try await server.startAndWaitUntilReady(port: 0)
        defer { server.stop() }
        let session = URLSession(configuration: .ephemeral)

        func ping(token: String, deviceId: String? = nil) async throws -> Int {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/ping")!)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            if let deviceId {
                req.setValue(deviceId, forHTTPHeaderField: "X-Device-Id")
            }
            let (_, resp) = try await session.data(for: req)
            return try #require(resp as? HTTPURLResponse).statusCode
        }

        // Token A tentando falsificar X-Device-Id de B registra como dev-a
        #expect(try await ping(token: tokenA, deviceId: "dev-b") == 200)
        #expect(server.connectedDevices.contains { $0.id == "dev-a" })
        #expect(!server.connectedDevices.contains { $0.id == "dev-b" })
        #expect(try await ping(token: tokenB) == 200)
        #expect(try await ping(token: server.authToken) == 200)

        // Remover dev-a revoga tokenA E bloqueia token legado com X-Device-Id: dev-a, mantendo dev-b e legado sem dev-a
        server.removeDevice(id: "dev-a")
        #expect(server.deviceToken(for: "dev-a") == nil)
        #expect(try await ping(token: tokenA) == 401)
        #expect(try await ping(token: server.authToken, deviceId: "dev-a") == 401)
        #expect(try await ping(token: tokenB) == 200)
        #expect(try await ping(token: server.authToken, deviceId: "dev-legacy") == 200)
    }

    // MARK: - SC-8: Falha explícita em saveToken

    @Test("SC-8: falha em saveToken/saveDeviceTokens sinaliza tokenPersistenceError e limpa ao recuperar")
    @MainActor
    func testSaveTokenFailureSignalsExplicitError() {
        let storage = FailingRemoteBridgeTokenStorage(shouldFailSaves: true)
        let isolated = makeIsolatedDefaults(prefix: "zspeak.onda2.savefail")
        defer { isolated.cleanup() }

        // 1. Geração inicial com Keychain falhando
        let server = RemoteBridgeServer(userDefaults: isolated.defaults, tokenStorage: storage)
        #expect(server.tokenPersistenceError != nil)
        #expect(server.lastError == server.tokenPersistenceError)

        // 2. Recuperação em regenerateToken limpa o erro
        storage.setShouldFailSaves(false)
        server.regenerateToken()
        #expect(server.tokenPersistenceError == nil)
        #expect(server.lastError == nil)

        // 3. Falha ao salvar token de dispositivo sinaliza novamente
        storage.setShouldFailSaves(true)
        _ = server.issueDeviceToken(for: "dev-x")
        #expect(server.tokenPersistenceError != nil)

        // 4. Migração de token legado com falha mantém token em UserDefaults
        let legacyStorage = FailingRemoteBridgeTokenStorage(shouldFailSaves: true)
        let legacyIsolated = makeIsolatedDefaults(prefix: "zspeak.onda2.legacysavefail")
        defer { legacyIsolated.cleanup() }
        legacyIsolated.defaults.set("legacy-keep-me", forKey: RemoteBridgeServer.DefaultsKey.token)
        let legacyServer = RemoteBridgeServer(userDefaults: legacyIsolated.defaults, tokenStorage: legacyStorage)
        #expect(legacyServer.authToken == "legacy-keep-me")
        #expect(legacyIsolated.defaults.string(forKey: RemoteBridgeServer.DefaultsKey.token) == "legacy-keep-me")
        #expect(legacyServer.tokenPersistenceError != nil)
    }

    // MARK: - SC-5: batches(), matchesRemote e reconciliação seletiva por ID

    @Test("SC-5: batches() respeita caps de contagem do servidor (5000 total, 3000 vocab/trans, 500 prompts)")
    func testPushBatchesRespectCountLimits() throws {
        let vocabs = (0..<5).map { i in
            MacCloudVocabularyDTO(
                id: "v-\(i)", term: "t\(i)", aliases: [], weight: 10.0,
                context: "global", isEnabled: true, createdAt: nil,
                updatedAt: "2026-01-01T00:00:00Z", deletedAt: nil
            )
        }
        let trans = (0..<4).map { i in
            MacCloudTranscriptionDTO(
                id: "t-\(i)", sourceRecordId: nil, text: "x\(i)",
                recordedAt: "2026-01-01T00:00:00Z", modelName: "Parakeet",
                durationSeconds: 1.0, processingMs: 10, targetAppName: "Xcode",
                origin: "local", deviceName: nil, devicePlatform: nil,
                speakerNames: nil, updatedAt: "2026-01-01T00:00:00Z", deletedAt: nil
            )
        }
        let prompts = (0..<3).map { i in
            MacCloudPromptDTO(
                id: "p-\(i)", name: "p\(i)", systemPrompt: "sp",
                isActive: false, updatedAt: "2026-01-01T00:00:00Z", deletedAt: nil
            )
        }

        let req = MacCloudSyncPushRequest(vocabulary: vocabs, transcriptions: trans, correctionPrompts: prompts)
        let batches = try req.batches(
            maxTotalItems: 4,
            maxVocabularyItems: 3,
            maxTranscriptionItems: 2,
            maxPromptItems: 2
        )
        #expect(batches.count >= 4)
        for batch in batches {
            let total = batch.vocabulary.count + batch.transcriptions.count + batch.correctionPrompts.count
            #expect(total <= 4)
            #expect(batch.vocabulary.count <= 3)
            #expect(batch.transcriptions.count <= 2)
            #expect(batch.correctionPrompts.count <= 2)
        }
        #expect(batches.flatMap(\.vocabulary).count == 5)
        #expect(batches.flatMap(\.transcriptions).count == 4)
        #expect(batches.flatMap(\.correctionPrompts).count == 3)

        // Verifica defaults exatos alinhados com cloud/src/repository.js
        #expect(MacCloudSyncPushRequest.defaultMaxTotalItems == 5000)
        #expect(MacCloudSyncPushRequest.defaultMaxVocabularyItems == 3000)
        #expect(MacCloudSyncPushRequest.defaultMaxTranscriptionItems == 3000)
        #expect(MacCloudSyncPushRequest.defaultMaxPromptItems == 500)
    }

    @Test("SC-5: vocabularyMatchesRemote e transcriptionMatchesRemote incluem weight, modelName, targetAppName e durationSeconds")
    @MainActor
    func testMatchesRemoteIncludesNewFields() {
        let baseVocab = MacCloudVocabularyDTO(
            id: "v1", term: "zspeak", aliases: ["z peak"], weight: 10.0,
            context: "global", isEnabled: true, createdAt: nil,
            updatedAt: "2026-01-01T00:00:00Z", deletedAt: nil
        )
        let sameWeightNil = MacCloudVocabularyDTO(
            id: "v1", term: "zspeak", aliases: ["z peak"], weight: nil,
            context: "global", isEnabled: true, createdAt: nil,
            updatedAt: "2026-01-01T00:00:00Z", deletedAt: nil
        )
        let diffWeight = MacCloudVocabularyDTO(
            id: "v1", term: "zspeak", aliases: ["z peak"], weight: 14.5,
            context: "global", isEnabled: true, createdAt: nil,
            updatedAt: "2026-01-01T00:00:00Z", deletedAt: nil
        )
        #expect(CloudSyncManager.vocabularyMatchesRemote(local: baseVocab, remote: sameWeightNil))
        #expect(!CloudSyncManager.vocabularyMatchesRemote(local: baseVocab, remote: diffWeight))

        let baseTrans = MacCloudTranscriptionDTO(
            id: "t1", sourceRecordId: nil, text: "Olá", recordedAt: "2026-01-01T00:00:00Z",
            modelName: "Parakeet Ultra", durationSeconds: 2.5, processingMs: 40,
            targetAppName: "Xcode", origin: "local", deviceName: nil, devicePlatform: nil,
            speakerNames: nil, updatedAt: "2026-01-01T00:00:00Z", deletedAt: nil
        )
        let diffModel = MacCloudTranscriptionDTO(
            id: "t1", sourceRecordId: nil, text: "Olá", recordedAt: "2026-01-01T00:00:00Z",
            modelName: "Parakeet v3", durationSeconds: 2.5, processingMs: 40,
            targetAppName: "Xcode", origin: "local", deviceName: nil, devicePlatform: nil,
            speakerNames: nil, updatedAt: "2026-01-01T00:00:00Z", deletedAt: nil
        )
        let diffApp = MacCloudTranscriptionDTO(
            id: "t1", sourceRecordId: nil, text: "Olá", recordedAt: "2026-01-01T00:00:00Z",
            modelName: "Parakeet Ultra", durationSeconds: 2.5, processingMs: 40,
            targetAppName: "Terminal", origin: "local", deviceName: nil, devicePlatform: nil,
            speakerNames: nil, updatedAt: "2026-01-01T00:00:00Z", deletedAt: nil
        )
        let diffDuration = MacCloudTranscriptionDTO(
            id: "t1", sourceRecordId: nil, text: "Olá", recordedAt: "2026-01-01T00:00:00Z",
            modelName: "Parakeet Ultra", durationSeconds: 3.1, processingMs: 40,
            targetAppName: "Xcode", origin: "local", deviceName: nil, devicePlatform: nil,
            speakerNames: nil, updatedAt: "2026-01-01T00:00:00Z", deletedAt: nil
        )
        let emptyAppA = MacCloudTranscriptionDTO(
            id: "t1", sourceRecordId: nil, text: "Olá", recordedAt: "2026-01-01T00:00:00Z",
            modelName: "Parakeet Ultra", durationSeconds: 2.5, processingMs: 40,
            targetAppName: "", origin: "local", deviceName: nil, devicePlatform: nil,
            speakerNames: nil, updatedAt: "2026-01-01T00:00:00Z", deletedAt: nil
        )
        let nilAppB = MacCloudTranscriptionDTO(
            id: "t1", sourceRecordId: nil, text: "Olá", recordedAt: "2026-01-01T00:00:00Z",
            modelName: "Parakeet Ultra", durationSeconds: 2.5, processingMs: 40,
            targetAppName: nil, origin: "local", deviceName: nil, devicePlatform: nil,
            speakerNames: nil, updatedAt: "2026-01-01T00:00:00Z", deletedAt: nil
        )

        #expect(!CloudSyncManager.transcriptionMatchesRemote(local: baseTrans, remote: diffModel))
        #expect(!CloudSyncManager.transcriptionMatchesRemote(local: baseTrans, remote: diffApp))
        #expect(!CloudSyncManager.transcriptionMatchesRemote(local: baseTrans, remote: diffDuration))
        #expect(CloudSyncManager.transcriptionMatchesRemote(local: emptyAppA, remote: nilAppB))
    }

    @Test("SC-5: CloudSyncManager reconcilia outcomes seletivamente sem falhar batch por perda LWW")
    @MainActor
    func testSelectiveOutcomesReconciliationWithoutFailingBatchOnStale() async throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let isolated = makeIsolatedDefaults(prefix: "zspeak.onda2.sc5")
        defer { isolated.cleanup() }

        let vocabStore = VocabularyStore(baseDirectory: dir)
        vocabStore.resetForAccountSwitch()
        let transStore = TranscriptionStore(baseDirectory: dir, userDefaults: isolated.defaults)
        let promptStore = CorrectionPromptStore(baseDirectory: dir)
        promptStore.resetForAccountSwitch()
        let appState = AppState(skipBundlePermissionCheck: true)
        let accountStore = MacCloudAccountStore(userDefaults: isolated.defaults, tokenStorage: InMemoryMacCloudTokenStorage())
        let client = SelectiveOutcomeMockClient()

        let manager = CloudSyncManager(
            accountStore: accountStore,
            client: client,
            userDefaults: isolated.defaults,
            appSupportDirectory: dir,
            periodicPullInterval: 0,
            observeSystemEvents: false
        )
        manager.attach(
            appState: appState,
            vocabularyStore: vocabStore,
            transcriptionStore: transStore,
            promptStore: promptStore
        )

        // Login inicial (sem dados)
        try await manager.login(email: "sc5@zspeak.dev", password: "Password123")

        // Cria 2 termos e 2 transcrições; servidor marca 1 como applied e 1 como stale (LWW loss)
        vocabStore.addEntry(term: "AppliedTerm", aliases: [])
        vocabStore.addEntry(term: "StaleTerm", aliases: [])
        let appliedVocabID = vocabStore.entries.first { $0.term == "AppliedTerm" }!.id.uuidString.lowercased()
        let staleVocabID = vocabStore.entries.first { $0.term == "StaleTerm" }!.id.uuidString.lowercased()
        let canonicalVocabID = UUID().uuidString.lowercased()

        let appliedTransID = transStore.addRecord(text: "Applied trans", modelName: "Parakeet", duration: 1.0, targetAppName: "Xcode", samples: nil).uuidString.lowercased()
        let staleTransID = transStore.addRecord(text: "Stale trans", modelName: "Parakeet", duration: 1.0, targetAppName: "Xcode", samples: nil).uuidString.lowercased()

        await client.configureNextPush { payload in
            // Decodifica JSON real no exato contrato #42 de w2-cloud-ops
            let rawJSON = """
            {
              "ok": true,
              "serverTime": "2026-12-20T21:00:00.000Z",
              "applied": {
                "vocabulary": 1,
                "transcriptions": 1,
                "correctionPrompts": 0,
                "preferences": false,
                "skippedCrossTenant": 0
              },
              "rekeyedVocabularyIds": {
                "\(appliedVocabID)": "\(canonicalVocabID)"
              },
              "outcomes": {
                "vocabulary": {
                  "applied": ["\(appliedVocabID)"],
                  "stale": ["\(staleVocabID)"],
                  "crossTenant": [],
                  "skipped": [],
                  "rekeyed": { "\(appliedVocabID)": "\(canonicalVocabID)" }
                },
                "transcriptions": {
                  "applied": ["\(appliedTransID)"],
                  "stale": ["\(staleTransID)"],
                  "crossTenant": [],
                  "skipped": []
                },
                "correctionPrompts": {
                  "applied": [],
                  "stale": [],
                  "crossTenant": [],
                  "skipped": []
                },
                "preferences": "stale"
              }
            }
            """
            _ = payload
            return try JSONDecoder().decode(MacCloudSyncPushResponse.self, from: Data(rawJSON.utf8))
        }

        // Marca preferências dirty para confirmar que preferences: "stale" não falha o batch
        isolated.defaults.set("clipboard", forKey: "pasteMode")
        manager.markPreferencesDirty()

        let ok = await manager.syncNow(userInitiated: true)
        #expect(ok == true)
        #expect(manager.lastSyncSucceeded == true)
        #expect(manager.lastStaleConflictCount == 3)
        #expect(manager.errorMessage == nil)
        // Rekey aplicado apenas ao item aceito
        #expect(vocabStore.entries.contains { $0.id.uuidString.lowercased() == canonicalVocabID })

        // Próximo sync envia SOMENTE os itens que ficaram stale (nunca reenvia applied/rekeyed)
        await client.configureNextPush { payload in
            MacCloudSyncPushResponse(
                ok: true,
                serverTime: "2026-12-20T21:00:05.000Z",
                applied: MacCloudSyncPushApplied(
                    vocabulary: payload.vocabulary.count,
                    transcriptions: payload.transcriptions.count,
                    correctionPrompts: payload.correctionPrompts.count,
                    preferences: payload.preferences != nil,
                    skippedCrossTenant: 0
                ),
                outcomes: MacCloudSyncPushOutcomes(
                    vocabulary: MacCloudSyncEntityOutcomes(applied: payload.vocabulary.map(\.id)),
                    transcriptions: MacCloudSyncEntityOutcomes(applied: payload.transcriptions.map(\.id)),
                    correctionPrompts: MacCloudSyncEntityOutcomes(applied: payload.correctionPrompts.map(\.id)),
                    preferences: payload.preferences == nil ? "skipped" : "applied"
                )
            )
        }
        _ = await manager.syncNow(userInitiated: true)
        let secondPayload = try #require(await client.lastPushPayload())
        #expect(secondPayload.vocabulary.map(\.id) == [staleVocabID])
        #expect(secondPayload.transcriptions.map(\.id) == [staleTransID])
        #expect(secondPayload.preferences != nil)

        // Quando outcomes reporta crossTenant, salva applied mas retorna false e preserva syncCursor
        let cursorBeforeCross = accountStore.syncCursor
        let crossTransID = transStore.addRecord(text: "Cross tenant", modelName: "Parakeet", duration: 1.0, targetAppName: "Xcode", samples: nil).uuidString.lowercased()
        let okTransID = transStore.addRecord(text: "Good trans", modelName: "Parakeet", duration: 1.0, targetAppName: "Xcode", samples: nil).uuidString.lowercased()
        await client.configureNextPush { _ in
            MacCloudSyncPushResponse(
                ok: true,
                serverTime: "2026-12-20T21:00:10.000Z",
                applied: MacCloudSyncPushApplied(vocabulary: 0, transcriptions: 1, correctionPrompts: 0, preferences: false, skippedCrossTenant: 1),
                outcomes: MacCloudSyncPushOutcomes(
                    transcriptions: MacCloudSyncEntityOutcomes(applied: [okTransID], crossTenant: [crossTransID])
                )
            )
        }
        let crossOk = await manager.syncNow(userInitiated: true)
        #expect(crossOk == false)
        #expect(accountStore.syncCursor == cursorBeforeCross)

        // Confirma que `okTransID` já ficou salvo no manifesto e não é reenviado após falha do `crossTransID`.
        await client.configureNextPush { payload in
            MacCloudSyncPushResponse(
                ok: true,
                serverTime: "2026-12-20T21:00:12.000Z",
                applied: MacCloudSyncPushApplied(vocabulary: 0, transcriptions: payload.transcriptions.count, correctionPrompts: 0, preferences: false, skippedCrossTenant: 0),
                outcomes: MacCloudSyncPushOutcomes(
                    transcriptions: MacCloudSyncEntityOutcomes(applied: payload.transcriptions.map(\.id))
                )
            )
        }
        let afterCrossOk = await manager.syncNow(userInitiated: true)
        #expect(afterCrossOk == true)
        let thirdPayload = try #require(await client.lastPushPayload())
        #expect(thirdPayload.transcriptions.map(\.id) == [crossTransID])
    }

    // MARK: - MU-3: Retranscrição fora do @MainActor

    @Test("MU-3: helpers de leitura, decode WAV, high-pass e normalização rodam fora da main thread")
    func testRetranscriptionAudioHelpersRunOffMainActor() async throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wavURL = dir.appendingPathComponent("sample.wav")

        let pcm16Settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let floatFormat = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let frameCount = AVAudioFrameCount(8_000)
        let buffer = AVAudioPCMBuffer(pcmFormat: floatFormat, frameCapacity: frameCount)!
        buffer.frameLength = frameCount
        if let channel = buffer.floatChannelData?[0] {
            for i in 0..<Int(frameCount) {
                channel[i] = sinf(Float(i) * 0.08) * 0.2
            }
        }
        do {
            let file = try AVAudioFile(
                forWriting: wavURL,
                settings: pcm16Settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            try file.write(from: buffer)
        }

        let loaded = try await AppState.loadAndFilterAudioForRetranscription(from: wavURL)
        #expect(!loaded.rawSamples.isEmpty)
        #expect(loaded.filtered.count == loaded.rawSamples.count)

        let prepared = await AppState.normalizeAndPrepareAudioForASR(
            vadTrimmed: nil,
            filtered: loaded.filtered,
            rawSamples: loaded.rawSamples
        )
        #expect(prepared.count >= 16_000)
    }
}

private final class FailingRemoteBridgeTokenStorage: RemoteBridgeTokenStorageProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var shouldFailSaves: Bool
    private var token: String?
    private var deviceTokens: [String: String] = [:]

    init(shouldFailSaves: Bool) {
        self.shouldFailSaves = shouldFailSaves
    }

    func setShouldFailSaves(_ fail: Bool) {
        lock.lock()
        shouldFailSaves = fail
        lock.unlock()
    }

    func readToken() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return token
    }

    @discardableResult
    func saveToken(_ token: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if shouldFailSaves { return false }
        self.token = token
        return true
    }

    func clearToken() {
        lock.lock()
        token = nil
        lock.unlock()
    }

    func readDeviceTokens() -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return deviceTokens
    }

    @discardableResult
    func saveDeviceTokens(_ tokens: [String: String]) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if shouldFailSaves { return false }
        deviceTokens = tokens
        return true
    }
}

private actor SelectiveOutcomeMockClient: MacCloudSyncClientProtocol {
    private let user = MacCloudUserProfile(
        id: "11111111-1111-1111-1111-111111111111",
        email: "sc5@zspeak.dev",
        name: "SC5",
        entitlements: ["zspeak-desktop"],
        createdAt: "2026-12-20T00:00:00Z"
    )
    private var pushHandler: (@Sendable (MacCloudSyncPushRequest) throws -> MacCloudSyncPushResponse)?
    private var storedLastPush: MacCloudSyncPushRequest?
    private var pullSeq = 0

    func configureNextPush(_ handler: @escaping @Sendable (MacCloudSyncPushRequest) throws -> MacCloudSyncPushResponse) {
        pushHandler = handler
    }

    func lastPushPayload() -> MacCloudSyncPushRequest? {
        storedLastPush
    }

    func register(baseURL: String, name: String, email: String, password: String, inviteCode: String?) async throws -> MacCloudAuthResponse {
        MacCloudAuthResponse(ok: true, token: "tok-sc5", expiresAt: "2027-03-01T00:00:00Z", user: user, session: nil)
    }

    func login(baseURL: String, email: String, password: String) async throws -> MacCloudAuthResponse {
        MacCloudAuthResponse(ok: true, token: "tok-sc5", expiresAt: "2027-03-01T00:00:00Z", user: user, session: nil)
    }

    func logout(baseURL: String, token: String) async throws {}
    func me(baseURL: String, token: String) async throws -> MacCloudMeResponse {
        MacCloudMeResponse(ok: true, user: user, session: nil)
    }
    func changePassword(baseURL: String, token: String, currentPassword: String, newPassword: String, revokeOtherSessions: Bool) async throws {}
    func listSessions(baseURL: String, token: String) async throws -> [MacCloudSessionInfo] { [] }
    func revokeSession(baseURL: String, token: String, sessionId: String) async throws {}

    func pullSync(baseURL: String, token: String, since: String?, cursor: String?, limit: Int?) async throws -> MacCloudSyncPullResponse {
        pullSeq += 1
        return MacCloudSyncPullResponse(
            ok: true,
            serverTime: "2026-12-20T20:00:0\(pullSeq).000Z",
            nextCursor: "v1.sc5-\(pullSeq)",
            hasMore: false,
            vocabulary: [],
            transcriptions: [],
            correctionPrompts: [],
            preferences: nil
        )
    }

    func pushSync(baseURL: String, token: String, payload: MacCloudSyncPushRequest) async throws -> MacCloudSyncPushResponse {
        storedLastPush = payload
        if let pushHandler {
            return try pushHandler(payload)
        }
        return MacCloudSyncPushResponse(
            ok: true,
            serverTime: "2026-12-20T20:00:10.000Z",
            applied: MacCloudSyncPushApplied(
                vocabulary: payload.vocabulary.count,
                transcriptions: payload.transcriptions.count,
                correctionPrompts: payload.correctionPrompts.count,
                preferences: payload.preferences != nil,
                skippedCrossTenant: 0
            )
        )
    }
}
