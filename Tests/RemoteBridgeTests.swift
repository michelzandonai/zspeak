import AVFoundation
import Foundation
import Network
import Testing
@testable import zspeak

@Suite("Remote Bridge - Protocolo, Broker e Servidor TCP")
struct RemoteBridgeTests {

    /// Cria um `UserDefaults` isolado via `TestUserDefaults`, garantindo limpeza completa do `.plist`.
    private func makeIsolatedDefaults(prefix: String) -> (UserDefaults, TestUserDefaults) {
        let isolated = TestUserDefaults(prefix: prefix)
        return (isolated.defaults, isolated)
    }

    private func cleanupIsolatedDefaults(_ defaults: UserDefaults, suite isolated: TestUserDefaults) {
        _ = defaults
        isolated.cleanup()
    }

    // MARK: - Parser HTTP e Autenticação

    @Test("Parser suporta chegada fragmentada e valida Content-Length")
    func testHTTPParserFragmentationAndBody() {
        let header = "POST /v1/transcribe?foo=bar HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer secret\r\nContent-Length: 4\r\n\r\n"
        let partial = Data((header + "ab").utf8)
        #expect(RemoteHTTPParser.parse(partial) == .incomplete)

        let complete = Data((header + "abcd").utf8)
        guard case .complete(let request) = RemoteHTTPParser.parse(complete) else {
            Issue.record("Esperado request completo")
            return
        }

        #expect(request.method == "POST")
        #expect(request.path == "/v1/transcribe")
        #expect(request.queryItems["foo"] == "bar")
        #expect(request.headers["authorization"] == "Bearer secret")
        #expect(request.body == Data("abcd".utf8))
    }

    @Test("Parser suporta Transfer-Encoding: chunked incremental, extensões, trailers e limites")
    func testHTTPParserTransferEncodingChunked() {
        let headers = "POST /v1/transcribe HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n"

        // Fragmentado no meio do primeiro chunk
        let partial1 = Data((headers + "4\r\nWi").utf8)
        #expect(RemoteHTTPParser.parse(partial1) == .incomplete)

        // Fragmentado antes da linha vazia final após `0\r\n`
        let partial2 = Data((headers + "4\r\nWiki\r\n0\r\n").utf8)
        #expect(RemoteHTTPParser.parse(partial2) == .incomplete)

        // Múltiplos chunks (hex minúsculo/maiúsculo), chunk extension e trailer header
        let fullChunked = Data(
            (headers + "4;ext=1\r\nWiki\r\n5\r\npedia\r\nE\r\n in\r\n\r\nchunks.\r\n0\r\nX-Checksum: ok\r\n\r\n").utf8
        )
        guard case .complete(let request) = RemoteHTTPParser.parse(fullChunked) else {
            Issue.record("Esperado request chunked completo")
            return
        }
        #expect(request.method == "POST")
        #expect(request.path == "/v1/transcribe")
        #expect(String(data: request.body, encoding: .utf8) == "Wikipedia in\r\n\r\nchunks.")

        // Corpo chunked vazio (`0\r\n\r\n`)
        let emptyChunked = Data((headers + "0\r\n\r\n").utf8)
        guard case .complete(let emptyReq) = RemoteHTTPParser.parse(emptyChunked) else {
            Issue.record("Esperado request chunked vazio completo")
            return
        }
        #expect(emptyReq.body.isEmpty)

        // Excedendo `maxBodyBytes` ao somar chunks -> 413
        let oversizedChunked = Data((headers + "4\r\nabcd\r\n4\r\nefgh\r\n0\r\n\r\n").utf8)
        #expect(
            RemoteHTTPParser.parse(oversizedChunked, maxBodyBytes: 6)
                == .invalid(statusCode: 413, message: "Áudio excede o limite de 0 MB.")
        )

        // Delimitador inválido após dados do chunk -> 400
        let badDelimiter = Data((headers + "4\r\nabcdXX0\r\n\r\n").utf8)
        if case .invalid(let status, _) = RemoteHTTPParser.parse(badDelimiter) {
            #expect(status == 400)
        } else {
            Issue.record("Esperado erro 400 para delimitador de chunk inválido")
        }

        // Transfer-Encoding não suportado -> 400
        let unsupportedTE = Data("POST /v1/transcribe HTTP/1.1\r\nTransfer-Encoding: gzip\r\n\r\n".utf8)
        if case .invalid(let status, _) = RemoteHTTPParser.parse(unsupportedTE) {
            #expect(status == 400)
        } else {
            Issue.record("Esperado erro 400 para Transfer-Encoding não suportado")
        }
    }

    @Test("Parser rejeita payload acima do limite com 413 e header inválido com 400")
    func testHTTPParserErrors() {
        let oversized = Data("POST /v1/transcribe HTTP/1.1\r\nContent-Length: 99999999\r\n\r\n".utf8)
        #expect(
            RemoteHTTPParser.parse(oversized, maxBodyBytes: 1024)
                == .invalid(statusCode: 413, message: "Áudio excede o limite de 0 MB.")
        )

        let badLine = Data("INVALID\r\n\r\n".utf8)
        if case .invalid(let status, _) = RemoteHTTPParser.parse(badLine) {
            #expect(status == 400)
        } else {
            Issue.record("Esperado erro 400 para request line malformada")
        }
    }

    @Test("Autenticação Bearer compara tokens corretamente")
    func testTokenAuth() {
        #expect(RemoteTokenAuth.constantTimeEquals("abc123", "abc123"))
        #expect(!RemoteTokenAuth.constantTimeEquals("abc123", "abc124"))
        #expect(!RemoteTokenAuth.constantTimeEquals("abc", "abcd"))
        #expect(!RemoteTokenAuth.constantTimeEquals("", ""))

        let extracted = RemoteTokenAuth.extractBearerToken(from: ["authorization": "Bearer my-token"])
        #expect(extracted == "my-token")
        #expect(RemoteTokenAuth.extractBearerToken(from: ["authorization": "Basic xyz"]) == nil)
    }

    // MARK: - Decodificação de Áudio

    @Test("Decodifica PCM16LE em RAM sem arquivos temporários e rejeita bytes ímpares")
    func testPCM16Decoding() throws {
        // [0, 16384 (~0.5), -16384 (~-0.5)]
        var pcm = Data()
        for value in [Int16(0), Int16(16384), Int16(-16384)] {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { pcm.append(contentsOf: $0) }
        }

        let samples = try RemoteAudioDecoder.decodePCM16LE(pcm)
        #expect(samples.count == 3)
        #expect(abs(samples[0] - 0.0) < 0.0001)
        #expect(abs(samples[1] - 0.5) < 0.001)
        #expect(abs(samples[2] + 0.5) < 0.001)

        #expect(throws: RemoteAudioDecoderError.oddPCMByteCount) {
            _ = try RemoteAudioDecoder.decodePCM16LE(Data([0x01, 0x02, 0x03]))
        }
        #expect(throws: RemoteAudioDecoderError.emptyAudio) {
            _ = try RemoteAudioDecoder.decodePCM16LE(Data())
        }
    }

    @Test("Decodifica container WAV e remove arquivo temporário ao concluir")
    func testContainerWAVDecodingCleansUpTempFile() throws {
        let wavURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("zspeak-test-input-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: wavURL) }

        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let frameCount = AVAudioFrameCount(1_600)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)!
        buffer.frameLength = frameCount
        if let channel = buffer.floatChannelData?[0] {
            for i in 0..<Int(frameCount) {
                channel[i] = sinf(Float(i) * 0.1) * 0.25
            }
        }
        do {
            let file = try AVAudioFile(forWriting: wavURL, settings: format.settings)
            try file.write(from: buffer)
        }

        let wavData = try Data(contentsOf: wavURL)
        let beforeTempFiles = Set(try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path))

        let decoded = try RemoteAudioDecoder.decodeContainer(wavData, fileExtension: "wav")
        #expect(decoded.count >= 1_500)

        let afterTempFiles = Set(try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path))
        let leaked = afterTempFiles.subtracting(beforeTempFiles).filter { $0.hasPrefix("zspeak-remote-") }
        #expect(leaked.isEmpty)
    }

    // MARK: - Broker de Sessão

    @Test("Broker retorna companion_offline quando iPhone não está conectado e entrega comandos quando online")
    func testBrokerLifecycle() async {
        let broker = RemoteSessionBroker()

        let offlineStart = await broker.sendCommand(action: "start", requestId: "req-offline")
        #expect(!offlineStart.ok)
        #expect(offlineStart.reason == "companion_offline")

        let pollTask = Task {
            await broker.pollCompanion(sessionID: "s1", timeoutSeconds: 2.0)
        }
        try? await Task.sleep(for: .milliseconds(30))

        let onlineStart = await broker.sendCommand(action: "start", requestId: "req-1")
        #expect(onlineStart.ok)
        #expect(onlineStart.state == "recording")

        let event = await pollTask.value
        #expect(event.type == "start")
        #expect(event.requestId == "req-1")

        let waitResultTask = Task {
            await broker.waitForResult(requestId: "req-1", timeoutSeconds: 2.0)
        }
        try? await Task.sleep(for: .milliseconds(30))

        await broker.publishResult(
            requestId: "req-1",
            text: "Comando executado",
            durationSeconds: 1.0,
            processingMs: 42,
            error: nil
        )

        let result = await waitResultTask.value
        #expect(result.ready)
        #expect(result.text == "Comando executado")
        #expect(result.processingMs == 42)

        await broker.shutdown()
    }

    @Test("Broker substitui waiter antigo na troca Wi-Fi<->5G, cancela waiter morto e prioriza activeCompanionSessionID")
    func testBrokerDeadWaiterCancellationAndNetworkSwitch() async {
        let broker = RemoteSessionBroker()
        defer { Task { await broker.shutdown() } }

        // 1. Cancelamento de task (simulando queda TCP) limpa o waiter imediatamente
        let droppedPoll = Task {
            await broker.pollCompanion(sessionID: "wifi-drop", timeoutSeconds: 10.0)
        }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(await broker.activeCompanionWaiterCount == 1)

        droppedPoll.cancel()
        let droppedEvent = await droppedPoll.value
        #expect(droppedEvent.type == "noop")
        try? await Task.sleep(for: .milliseconds(30))
        #expect(await broker.activeCompanionWaiterCount == 0)

        // 2. Reconexão da mesma sessão (Wi-Fi -> 5G): novo poll substitui o antigo imediatamente
        let oldSameSessionPoll = Task {
            await broker.pollCompanion(sessionID: "session-same", timeoutSeconds: 10.0)
        }
        try? await Task.sleep(for: .milliseconds(30))

        let newSameSessionPoll = Task {
            await broker.pollCompanion(sessionID: "session-same", timeoutSeconds: 10.0)
        }
        let replacedEvent = await oldSameSessionPoll.value
        #expect(replacedEvent.type == "noop")
        #expect(await broker.activeCompanionWaiterCount == 1)

        let cmd1 = await broker.sendCommand(action: "start", requestId: "req-5g")
        #expect(cmd1.ok)
        let deliveredToNew = await newSameSessionPoll.value
        #expect(deliveredToNew.type == "start")
        #expect(deliveredToNew.requestId == "req-5g")

        // 3. Sessão mais nova (`s2`) recebe o comando mesmo se `s1` antigo ainda não expirou
        let staleSessionPoll = Task {
            await broker.pollCompanion(sessionID: "s1", timeoutSeconds: 2.0)
        }
        try? await Task.sleep(for: .milliseconds(25))

        let activeSessionPoll = Task {
            await broker.pollCompanion(sessionID: "s2", timeoutSeconds: 2.0)
        }
        try? await Task.sleep(for: .milliseconds(25))

        let cmd2 = await broker.sendCommand(action: "start", requestId: "req-s2")
        #expect(cmd2.ok)
        let s2Event = await activeSessionPoll.value
        #expect(s2Event.type == "start")
        #expect(s2Event.requestId == "req-s2")

        staleSessionPoll.cancel()
        _ = await staleSessionPoll.value
    }

    @Test("PreviewWaiter respeita afterVersion e não acorda em loop quando o texto não muda")
    func testPreviewWaiterRespectsAfterVersion() async {
        let broker = RemoteSessionBroker()
        defer { Task { await broker.shutdown() } }

        await broker.publishPreview(requestId: "req-v", text: "Olá")

        // Waiter já viu a versão 1 e aguarda versão > 1
        let waiterTask = Task {
            await broker.waitForPreview(requestId: "req-v", afterVersion: 1, timeoutSeconds: 2.0)
        }
        try? await Task.sleep(for: .milliseconds(40))

        // Publicar o mesmo texto (ou vazio) não incrementa versão nem deve acordar o waiter
        await broker.publishPreview(requestId: "req-v", text: "Olá")
        await broker.publishPreview(requestId: "req-v", text: "   ")
        try? await Task.sleep(for: .milliseconds(60))

        // Publicar texto novo incrementa versão para 2 e acorda imediatamente
        await broker.publishPreview(requestId: "req-v", text: "Olá mundo")
        let response = await waiterTask.value
        #expect(response.version == 2)
        #expect(response.text == "Olá mundo")
        #expect(!response.finished)
    }

    // MARK: - Segurança, Migração de Token para Keychain e Higiene de Dispositivos

    @Test("Migra token de UserDefaults para Keychain, aplica defaults seguros e mascara URL de pareamento")
    @MainActor
    func testTokenMigrationToKeychainSecureDefaultsAndMaskedURL() {
        let (defaults, suite) = makeIsolatedDefaults(prefix: "zspeak.remote.keychain.tests")
        defer { cleanupIsolatedDefaults(defaults, suite: suite) }

        // 1. Novos usuários: defaults seguros (desligado + loopbackOnly) e token nunca vai para UserDefaults
        let freshStorage = InMemoryRemoteBridgeTokenStorage()
        let freshServer = RemoteBridgeServer(userDefaults: defaults, tokenStorage: freshStorage)
        #expect(freshServer.isEnabled == false)
        #expect(freshServer.bindScope == .loopbackOnly)
        #expect(!freshServer.authToken.isEmpty)
        #expect(freshStorage.readToken() == freshServer.authToken)
        #expect(defaults.string(forKey: RemoteBridgeServer.DefaultsKey.token) == nil)

        // URL mascarada oculta o token; URL completa mantém o token
        let masked = freshServer.pairingURL(baseURL: "https://zspeak.example.com", masked: true)
        let full = freshServer.pairingURL(baseURL: "https://zspeak.example.com", masked: false)
        #expect(masked.contains("token=••••••••"))
        #expect(!masked.contains(freshServer.authToken))
        #expect(full.contains("token=\(freshServer.authToken)"))

        // 2. Migração transparente de token legado salvo em texto puro no UserDefaults
        let (legacyDefaults, legacySuite) = makeIsolatedDefaults(prefix: "zspeak.remote.legacy.tests")
        defer { cleanupIsolatedDefaults(legacyDefaults, suite: legacySuite) }
        legacyDefaults.set("legacy-plaintext-token-42", forKey: RemoteBridgeServer.DefaultsKey.token)
        legacyDefaults.set(true, forKey: RemoteBridgeServer.DefaultsKey.enabled)
        legacyDefaults.set(RemoteBindScope.localNetwork.rawValue, forKey: RemoteBridgeServer.DefaultsKey.bindScope)

        let migrationStorage = InMemoryRemoteBridgeTokenStorage()
        let migratedServer = RemoteBridgeServer(userDefaults: legacyDefaults, tokenStorage: migrationStorage)
        #expect(migratedServer.authToken == "legacy-plaintext-token-42")
        #expect(migrationStorage.readToken() == "legacy-plaintext-token-42")
        #expect(legacyDefaults.string(forKey: RemoteBridgeServer.DefaultsKey.token) == nil)
        // Valores já salvos no UserDefaults por quem configurou são preservados
        #expect(migratedServer.isEnabled == true)
        #expect(migratedServer.bindScope == .localNetwork)

        // Regeneração grava apenas no storage seguro e nunca no UserDefaults
        migratedServer.regenerateToken()
        #expect(migratedServer.authToken != "legacy-plaintext-token-42")
        #expect(migrationStorage.readToken() == migratedServer.authToken)
        #expect(legacyDefaults.string(forKey: RemoteBridgeServer.DefaultsKey.token) == nil)
    }

    @Test("Execução sob testes nunca instancia Keychain real por padrão")
    @MainActor
    func testDefaultInitUnderUnitTestsDoesNotTouchRealKeychain() {
        #expect(RemoteBridgeServer.isRunningUnderUnitTests == true)
        let defaultServer = RemoteBridgeServer()
        #expect(defaultServer.usesKeychainTokenStorage == false)
    }

    @Test("Limpa dispositivos fantasma antigos automaticamente, remove sob demanda e faz throttle em saveDevices")
    @MainActor
    func testGhostDeviceCleanupAndThrottledSaveDevices() async throws {
        let (defaults, suite) = makeIsolatedDefaults(prefix: "zspeak.remote.ghosts.tests")
        defer { cleanupIsolatedDefaults(defaults, suite: suite) }

        let now = Date()
        let seeded: [RemoteDeviceInfo] = [
            RemoteDeviceInfo(
                id: "ghost-stale",
                name: "Dispositivo móvel",
                platform: "Mobile",
                firstSeenAt: now.addingTimeInterval(-72 * 3600),
                lastSeenAt: now.addingTimeInterval(-48 * 3600),
                lastTranscriptionAt: nil,
                transcriptionCount: 0,
                lastProcessingMs: nil
            ),
            RemoteDeviceInfo(
                id: "ghost-recent",
                name: "iPhone duplicado",
                platform: "iOS",
                firstSeenAt: now.addingTimeInterval(-60),
                lastSeenAt: now.addingTimeInterval(-60),
                lastTranscriptionAt: nil,
                transcriptionCount: 0,
                lastProcessingMs: nil
            ),
            RemoteDeviceInfo(
                id: "real-iphone",
                name: "iPhone",
                platform: "iOS",
                firstSeenAt: now.addingTimeInterval(-96 * 3600),
                lastSeenAt: now.addingTimeInterval(-48 * 3600),
                lastTranscriptionAt: now.addingTimeInterval(-48 * 3600),
                transcriptionCount: 79,
                lastProcessingMs: 138
            ),
        ]
        defaults.set(try JSONEncoder().encode(seeded), forKey: RemoteBridgeServer.DefaultsKey.devices)

        let server = RemoteBridgeServer(
            userDefaults: defaults,
            deviceSaveMinInterval: 60
        )
        // Entrada fantasma antiga (>24h, count == 0) é removida no init; recente e ativa permanecem
        #expect(!server.connectedDevices.contains { $0.id == "ghost-stale" })
        #expect(server.connectedDevices.contains { $0.id == "ghost-recent" })
        #expect(server.connectedDevices.contains { $0.id == "real-iphone" })
        #expect(server.ghostDevicesCount == 1)

        let removedManual = server.removeGhostDevices()
        #expect(removedManual == 1)
        #expect(server.ghostDevicesCount == 0)
        #expect(server.connectedDevices.map(\.id) == ["real-iphone"])

        // Múltiplos pings do mesmo dispositivo dentro da janela de throttle não gravam JSON a cada request
        let port = try await server.startAndWaitUntilReady(port: 0)
        defer { server.stop() }

        let beforePersistCount = server.devicesPersistCount
        let session = URLSession(configuration: .ephemeral)
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/ping")!)
        req.setValue("Bearer \(server.authToken)", forHTTPHeaderField: "Authorization")
        req.setValue("real-iphone", forHTTPHeaderField: "X-Device-Id")
        req.setValue("iPhone", forHTTPHeaderField: "X-Device-Name")
        req.setValue("iOS", forHTTPHeaderField: "X-Device-Platform")

        for _ in 0..<5 {
            let (_, resp) = try await session.data(for: req)
            #expect((resp as? HTTPURLResponse)?.statusCode == 200)
        }
        // Como já houve gravação recente (removeGhostDevices), os 5 pings não escrevem repetidamente no UserDefaults
        #expect(server.devicesPersistCount == beforePersistCount)
    }

    @Test("Queda de conexão TCP durante long-poll cancela waiter morto no broker imediatamente")
    @MainActor
    func testTCPDisconnectCancelsCompanionWaiter() async throws {
        let (defaults, suite) = makeIsolatedDefaults(prefix: "zspeak.remote.tcpdrop.tests")
        defer { cleanupIsolatedDefaults(defaults, suite: suite) }

        let server = RemoteBridgeServer(userDefaults: defaults)
        let port = try await server.startAndWaitUntilReady(port: 0)
        defer { server.stop() }

        let nwPort = try #require(NWEndpoint.Port(rawValue: port))
        let connection = NWConnection(host: "127.0.0.1", port: nwPort, using: .tcp)
        defer { connection.cancel() }
        let clientQueue = DispatchQueue(label: "zspeak.test.tcpdrop")

        let rawRequest = Data(
            "GET /v1/remote/companion/poll?sessionId=tcp-drop&wait=15 HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(server.authToken)\r\n\r\n".utf8
        )
        connection.stateUpdateHandler = { state in
            if case .ready = state {
                connection.send(content: rawRequest, completion: .contentProcessed { _ in })
            }
        }
        connection.start(queue: clientQueue)

        let waitRegisteredDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await server.broker.activeCompanionWaiterCount == 0 && ContinuousClock.now < waitRegisteredDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(await server.broker.activeCompanionWaiterCount == 1)

        // Fecha o socket TCP abruptamente simulando queda de rede
        connection.cancel()

        let waitCleanedDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await server.broker.activeCompanionWaiterCount > 0 && ContinuousClock.now < waitCleanedDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(await server.broker.activeCompanionWaiterCount == 0)
    }

    // MARK: - Servidor TCP Real End-to-End

    @Test("Servidor TCP responde ping, exige auth e executa ciclo completo teclado -> Mac -> resultado")
    @MainActor
    func testTCPServerEndToEndFlow() async throws {
        let (defaults, suite) = makeIsolatedDefaults(prefix: "zspeak.remote.server.tests")
        defer { cleanupIsolatedDefaults(defaults, suite: suite) }

        let server = RemoteBridgeServer(
            userDefaults: defaults,
            transcribeSamples: { samples, sourceApp in
                #expect(sourceApp == "iPhone")
                #expect(samples.count == 3_200)
                return RemoteTranscriptionOutcome(
                    text: "Fala recebida do iPhone",
                    durationSeconds: 0.2,
                    processingMs: 18
                )
            },
            statusProvider: {
                ("Parakeet Ultra", true, "1.0.72")
            }
        )

        let port = try await server.startAndWaitUntilReady(port: 0)
        defer { server.stop() }

        let baseURL = URL(string: "http://127.0.0.1:\(port)")!
        let session = URLSession(configuration: .ephemeral)

        // 1. Sem token -> 401
        let unauthReq = URLRequest(url: baseURL.appendingPathComponent("/v1/ping"))
        let (_, unauthResp) = try await session.data(for: unauthReq)
        #expect((unauthResp as? HTTPURLResponse)?.statusCode == 401)

        // 2. Ping autenticado -> 200
        var pingReq = URLRequest(url: baseURL.appendingPathComponent("/v1/ping"))
        pingReq.setValue("Bearer \(server.authToken)", forHTTPHeaderField: "Authorization")
        let (pingData, pingResp) = try await session.data(for: pingReq)
        #expect((pingResp as? HTTPURLResponse)?.statusCode == 200)
        let ping = try JSONDecoder().decode(RemotePingResponse.self, from: pingData)
        #expect(ping.ok)
        #expect(ping.modelReady)
        #expect(ping.modelName == "Parakeet Ultra")

        // 3. Companion entra em long-poll
        var pollReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/remote/companion/poll?sessionId=sim&wait=5")!)
        pollReq.setValue("Bearer \(server.authToken)", forHTTPHeaderField: "Authorization")
        let companionPollTask = Task {
            try await session.data(for: pollReq)
        }
        try await Task.sleep(for: .milliseconds(40))

        // 4. Teclado envia "start"
        var cmdReq = URLRequest(url: baseURL.appendingPathComponent("/v1/remote/command"))
        cmdReq.httpMethod = "POST"
        cmdReq.setValue("Bearer \(server.authToken)", forHTTPHeaderField: "Authorization")
        cmdReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        cmdReq.httpBody = try JSONEncoder().encode(RemoteCommandRequest(action: "start", requestId: "e2e-1"))
        let (cmdData, _) = try await session.data(for: cmdReq)
        let cmdResp = try JSONDecoder().decode(RemoteCommandResponse.self, from: cmdData)
        #expect(cmdResp.ok)

        let (pollData, _) = try await companionPollTask.value
        let event = try JSONDecoder().decode(RemoteCompanionEvent.self, from: pollData)
        #expect(event.type == "start")
        #expect(event.requestId == "e2e-1")

        // 5. Teclado aguarda resultado enquanto companion envia PCM16
        var resultReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/remote/result?requestId=e2e-1&wait=5")!)
        resultReq.setValue("Bearer \(server.authToken)", forHTTPHeaderField: "Authorization")
        let resultPollTask = Task {
            try await session.data(for: resultReq)
        }
        try await Task.sleep(for: .milliseconds(40))

        var transcribeReq = URLRequest(url: baseURL.appendingPathComponent("/v1/transcribe"))
        transcribeReq.httpMethod = "POST"
        transcribeReq.setValue("Bearer \(server.authToken)", forHTTPHeaderField: "Authorization")
        transcribeReq.setValue("pcm16le-16000-mono", forHTTPHeaderField: "X-Audio-Format")
        transcribeReq.setValue("e2e-1", forHTTPHeaderField: "X-Request-Id")
        transcribeReq.setValue("iPhone", forHTTPHeaderField: "X-Source-App")
        transcribeReq.httpBody = Data(count: 3_200 * 2)

        let (trData, trResp) = try await session.data(for: transcribeReq)
        #expect((trResp as? HTTPURLResponse)?.statusCode == 200)
        let trDecoded = try JSONDecoder().decode(RemoteTranscribeResponse.self, from: trData)
        #expect(trDecoded.text == "Fala recebida do iPhone")

        let (resData, _) = try await resultPollTask.value
        let resDecoded = try JSONDecoder().decode(RemoteResultResponse.self, from: resData)
        #expect(resDecoded.ready)
        #expect(resDecoded.text == "Fala recebida do iPhone")
        #expect(resDecoded.processingMs == 18)
    }

    @Test("Modo preview transcreve rápido, retorna sequence 0 e não publica no broker")
    @MainActor
    func testTCPServerPreviewModeDoesNotPublishToBroker() async throws {
        let (defaults, suite) = makeIsolatedDefaults(prefix: "zspeak.remote.preview.tests")
        defer { cleanupIsolatedDefaults(defaults, suite: suite) }

        var finalCalled = false
        var previewCalled = false
        let server = RemoteBridgeServer(
            userDefaults: defaults,
            transcribeSamples: { _, _ in
                finalCalled = true
                return RemoteTranscriptionOutcome(text: "final", durationSeconds: 1.0, processingMs: 20)
            }
        )
        server.transcribePreviewSamples = { samples in
            previewCalled = true
            #expect(samples.count == 8_000)
            return RemoteTranscriptionOutcome(text: "prévia ao vivo", durationSeconds: 0.5, processingMs: 12)
        }

        let port = try await server.startAndWaitUntilReady(port: 0)
        defer { server.stop() }

        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/transcribe")!)
        req.httpMethod = "POST"
        req.setValue("Bearer \(server.authToken)", forHTTPHeaderField: "Authorization")
        req.setValue("pcm16le-16000-mono", forHTTPHeaderField: "X-Audio-Format")
        req.setValue("preview", forHTTPHeaderField: "X-Mode")
        req.httpBody = Data(count: 8_000 * 2)

        let (data, resp) = try await URLSession(configuration: .ephemeral).data(for: req)
        #expect((resp as? HTTPURLResponse)?.statusCode == 200)
        let decoded = try JSONDecoder().decode(RemoteTranscribeResponse.self, from: data)
        #expect(decoded.text == "prévia ao vivo")
        #expect(decoded.sequence == 0)
        #expect(previewCalled)
        #expect(!finalCalled)
        #expect(await server.broker.currentLatestSequence == 0)
    }

    @Test("TranscriptionRecord decodifica legado como .local e preserva origem .mobile com dispositivo")
    func testTranscriptionRecordOriginBackwardCompat() throws {
        let legacyJSON = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "text": "Olá local",
          "timestamp": 0,
          "modelName": "Parakeet Ultra",
          "duration": 1.2,
          "targetAppName": "Terminal",
          "audioFileName": null
        }
        """
        let legacy = try JSONDecoder().decode(TranscriptionRecord.self, from: Data(legacyJSON.utf8))
        #expect(legacy.origin == .local)
        #expect(legacy.deviceName == nil)
        #expect(legacy.devicePlatform == nil)

        let mobile = TranscriptionRecord(
            id: UUID(),
            text: "Olá mobile",
            timestamp: Date(),
            modelName: "Parakeet Ultra",
            duration: 1.5,
            targetAppName: "whatsapp",
            audioFileName: nil,
            origin: .mobile,
            deviceName: "Pixel 8",
            devicePlatform: "Android"
        )
        let encoded = try JSONEncoder().encode(mobile)
        let roundTrip = try JSONDecoder().decode(TranscriptionRecord.self, from: encoded)
        #expect(roundTrip.origin == .mobile)
        #expect(roundTrip.deviceName == "Pixel 8")
        #expect(roundTrip.devicePlatform == "Android")
    }

    @Test("Servidor registra dispositivos pelos headers e ignora contagem em preview")
    @MainActor
    func testDeviceTrackingAndSegregation() async throws {
        let (defaults, suite) = makeIsolatedDefaults(prefix: "zspeak.remote.devices.tests")
        defer { cleanupIsolatedDefaults(defaults, suite: suite) }

        let server = RemoteBridgeServer(
            userDefaults: defaults,
            transcribeSamples: { _, _ in
                RemoteTranscriptionOutcome(text: "ok", durationSeconds: 0.5, processingMs: 25)
            }
        )
        server.transcribePreviewSamples = { _ in
            RemoteTranscriptionOutcome(text: "parcial", durationSeconds: 0.5, processingMs: 10)
        }

        let port = try await server.startAndWaitUntilReady(port: 0)
        defer { server.stop() }

        let session = URLSession(configuration: .ephemeral)
        var previewReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/transcribe")!)
        previewReq.httpMethod = "POST"
        previewReq.setValue("Bearer \(server.authToken)", forHTTPHeaderField: "Authorization")
        previewReq.setValue("pcm16le-16000-mono", forHTTPHeaderField: "X-Audio-Format")
        previewReq.setValue("preview", forHTTPHeaderField: "X-Mode")
        previewReq.setValue("dev-pixel-8", forHTTPHeaderField: "X-Device-Id")
        previewReq.setValue("Pixel 8", forHTTPHeaderField: "X-Device-Name")
        previewReq.setValue("Android", forHTTPHeaderField: "X-Device-Platform")
        previewReq.httpBody = Data(count: 8_000 * 2)
        _ = try await session.data(for: previewReq)

        #expect(server.connectedDevices.count == 1)
        #expect(server.connectedDevices.first?.name == "Pixel 8")
        #expect(server.connectedDevices.first?.platform == "Android")
        #expect(server.connectedDevices.first?.transcriptionCount == 0)

        var finalReq = previewReq
        finalReq.setValue("final", forHTTPHeaderField: "X-Mode")
        _ = try await session.data(for: finalReq)

        #expect(server.connectedDevices.first?.transcriptionCount == 1)
        #expect(server.connectedDevices.first?.lastProcessingMs == 25)

        server.removeDevice(id: "dev-pixel-8")
        #expect(server.connectedDevices.isEmpty)
    }

    @Test("AppState expõe SettingsPage.remote e bloqueia transcrição remota sem modelo pronto")
    @MainActor
    func testAppStateRemoteGuardsAndSettingsPage() async {
        #expect(SettingsPage.allCases.contains(.remote))

        let appState = AppState(skipBundlePermissionCheck: true)
        appState.isModelReady = false

        await #expect(throws: Transcriber.TranscriberError.notInitialized) {
            _ = try await appState.transcribeRemoteSamples([Float](repeating: 0.1, count: 3200))
        }
    }

    // MARK: - Hardening de Segurança e Relay de Prévia ao Vivo

    @Test("Escopo loopbackOnly serve em 127.0.0.1 e inclui headers de segurança")
    @MainActor
    func testLoopbackOnlyBindScopeServesLocalhost() async throws {
        let (defaults, suite) = makeIsolatedDefaults(prefix: "zspeak.remote.loopback.tests")
        defer { cleanupIsolatedDefaults(defaults, suite: suite) }
        defaults.set(false, forKey: RemoteBridgeServer.DefaultsKey.enabled)
        defaults.set(RemoteBindScope.loopbackOnly.rawValue, forKey: RemoteBridgeServer.DefaultsKey.bindScope)

        let server = RemoteBridgeServer(userDefaults: defaults)
        #expect(server.bindScope == .loopbackOnly)

        let port = try await server.startAndWaitUntilReady(port: 0)
        defer { server.stop() }

        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/ping")!)
        req.setValue("Bearer \(server.authToken)", forHTTPHeaderField: "Authorization")

        let (_, resp) = try await URLSession(configuration: .ephemeral).data(for: req)
        let httpResp = try #require(resp as? HTTPURLResponse)
        #expect(httpResp.statusCode == 200)
        #expect(httpResp.value(forHTTPHeaderField: "X-Content-Type-Options") == "nosniff")
        #expect(httpResp.value(forHTTPHeaderField: "X-Frame-Options") == "DENY")
        #expect(httpResp.value(forHTTPHeaderField: "Cache-Control") == "no-store")
    }

    @Test("Rate limiter bloqueia IP após falhas repetidas e isola clientes por X-Real-IP")
    @MainActor
    func testAuthRateLimiterBlocksAfterRepeatedFailures() async throws {
        let (defaults, suite) = makeIsolatedDefaults(prefix: "zspeak.remote.ratelimit.tests")
        defer { cleanupIsolatedDefaults(defaults, suite: suite) }
        defaults.set(false, forKey: RemoteBridgeServer.DefaultsKey.enabled)
        defaults.set(RemoteBindScope.loopbackOnly.rawValue, forKey: RemoteBridgeServer.DefaultsKey.bindScope)

        let limiter = RemoteAuthRateLimiter(maxFailures: 3, windowSeconds: 60, lockoutSeconds: 120)
        let server = RemoteBridgeServer(userDefaults: defaults, authRateLimiter: limiter)
        let port = try await server.startAndWaitUntilReady(port: 0)
        defer { server.stop() }

        let session = URLSession(configuration: .ephemeral)
        let pingURL = URL(string: "http://127.0.0.1:\(port)/v1/ping")!

        func sendPing(realIP: String, token: String?) async throws -> HTTPURLResponse {
            var req = URLRequest(url: pingURL)
            req.setValue(realIP, forHTTPHeaderField: "X-Real-IP")
            if let token {
                req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
            let (_, resp) = try await session.data(for: req)
            return try #require(resp as? HTTPURLResponse)
        }

        let r1 = try await sendPing(realIP: "203.0.113.10", token: nil)
        #expect(r1.statusCode == 401)

        let r2 = try await sendPing(realIP: "203.0.113.10", token: nil)
        #expect(r2.statusCode == 401)

        let r3 = try await sendPing(realIP: "203.0.113.10", token: nil)
        #expect(r3.statusCode == 429)
        let retryAfter = try #require(r3.value(forHTTPHeaderField: "Retry-After"))
        #expect((Int(retryAfter) ?? 0) > 0)

        let blockedValid = try await sendPing(realIP: "203.0.113.10", token: server.authToken)
        #expect(blockedValid.statusCode == 429)

        let otherIPValid = try await sendPing(realIP: "203.0.113.11", token: server.authToken)
        #expect(otherIPValid.statusCode == 200)
    }

    @Test("Slowloris sem fim de cabeçalho expira com 408 Request Timeout")
    @MainActor
    func testSlowlorisReadTimeoutReturns408() async throws {
        let (defaults, suite) = makeIsolatedDefaults(prefix: "zspeak.remote.slowloris.tests")
        defer { cleanupIsolatedDefaults(defaults, suite: suite) }
        defaults.set(false, forKey: RemoteBridgeServer.DefaultsKey.enabled)

        let server = RemoteBridgeServer(
            userDefaults: defaults,
            requestReadTimeoutSeconds: 0.35
        )
        let port = try await server.startAndWaitUntilReady(port: 0)
        defer { server.stop() }

        let nwPort = try #require(NWEndpoint.Port(rawValue: port))
        let connection = NWConnection(host: "127.0.0.1", port: nwPort, using: .tcp)
        defer { connection.cancel() }

        let responseText = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            final class SlowlorisProbe: @unchecked Sendable {
                private let connection: NWConnection
                private let continuation: CheckedContinuation<String, Error>
                private let lock = NSLock()
                private var resumed = false
                private var buffer = Data()

                init(connection: NWConnection, continuation: CheckedContinuation<String, Error>) {
                    self.connection = connection
                    self.continuation = continuation
                }

                func start() {
                    let queue = DispatchQueue(label: "zspeak.test.slowloris")
                    connection.stateUpdateHandler = { newState in
                        switch newState {
                        case .ready:
                            let partial = Data("GET /v1/ping HTTP/1.1\r\nHost: localhost\r\n".utf8)
                            self.connection.send(content: partial, completion: .contentProcessed { sendError in
                                if let sendError {
                                    self.finish(.failure(sendError))
                                    return
                                }
                                self.readNext()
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

                private func readNext() {
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, error in
                        if let data, !data.isEmpty {
                            self.lock.lock()
                            self.buffer.append(data)
                            let text = String(data: self.buffer, encoding: .utf8)
                            self.lock.unlock()
                            if let text, text.contains("408 Request Timeout") {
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
                        self.readNext()
                    }
                }

                private func finish(_ result: Result<String, Error>) {
                    lock.lock()
                    let alreadyResumed = resumed
                    resumed = true
                    lock.unlock()
                    guard !alreadyResumed else { return }
                    connection.stateUpdateHandler = nil
                    continuation.resume(with: result)
                }
            }

            SlowlorisProbe(connection: connection, continuation: continuation).start()
        }

        #expect(responseText.contains("408 Request Timeout"))
    }

    @Test("Limite de conexões simultâneas rejeita excedente com 503")
    @MainActor
    func testMaxConcurrentConnectionsRejectsOverflowWith503() async throws {
        let (defaults, suite) = makeIsolatedDefaults(prefix: "zspeak.remote.maxconn.tests")
        defer { cleanupIsolatedDefaults(defaults, suite: suite) }
        defaults.set(false, forKey: RemoteBridgeServer.DefaultsKey.enabled)

        let server = RemoteBridgeServer(
            userDefaults: defaults,
            maxConcurrentConnections: 1
        )
        let port = try await server.startAndWaitUntilReady(port: 0)
        defer { server.stop() }

        let session1 = URLSession(configuration: .ephemeral)
        var pollReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/remote/companion/poll?sessionId=s1&wait=5")!)
        pollReq.setValue("Bearer \(server.authToken)", forHTTPHeaderField: "Authorization")

        let firstTask = Task {
            try await session1.data(for: pollReq)
        }

        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await !server.broker.isCompanionConnected && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await server.broker.isCompanionConnected)

        let session2 = URLSession(configuration: .ephemeral)
        var overflowReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/ping")!)
        overflowReq.setValue("Bearer \(server.authToken)", forHTTPHeaderField: "Authorization")

        let (_, overflowResp) = try await session2.data(for: overflowReq)
        let httpResp = try #require(overflowResp as? HTTPURLResponse)
        #expect(httpResp.statusCode == 503)

        // Encerra o long-poll ativo imediatamente (servidor cancela o waiter ao detectar FIN/RST)
        // em vez de aguardar os 5s inteiros do timeout de poll.
        firstTask.cancel()
        session1.invalidateAndCancel()
        _ = try? await firstTask.value
    }

    @Test("Valida método 405, 404 sem reflexão, 413 de controle e sanitização de headers de dispositivo")
    @MainActor
    func testStrictMethodPayloadAndHeaderSanitization() async throws {
        let (defaults, suite) = makeIsolatedDefaults(prefix: "zspeak.remote.strict.tests")
        defer { cleanupIsolatedDefaults(defaults, suite: suite) }
        defaults.set(false, forKey: RemoteBridgeServer.DefaultsKey.enabled)

        let server = RemoteBridgeServer(userDefaults: defaults)
        let port = try await server.startAndWaitUntilReady(port: 0)
        defer { server.stop() }

        let session = URLSession(configuration: .ephemeral)
        let baseURL = URL(string: "http://127.0.0.1:\(port)")!

        // 1. GET /v1/ping sem headers de dispositivo não polui connectedDevices
        var cleanPing = URLRequest(url: baseURL.appendingPathComponent("/v1/ping"))
        cleanPing.setValue("Bearer \(server.authToken)", forHTTPHeaderField: "Authorization")
        let (_, cleanPingResp) = try await session.data(for: cleanPing)
        #expect((cleanPingResp as? HTTPURLResponse)?.statusCode == 200)
        #expect(server.connectedDevices.isEmpty)

        // 2. DELETE /v1/ping -> 405 + Allow
        var deleteReq = URLRequest(url: baseURL.appendingPathComponent("/v1/ping"))
        deleteReq.httpMethod = "DELETE"
        deleteReq.setValue("Bearer \(server.authToken)", forHTTPHeaderField: "Authorization")
        let (_, deleteResp) = try await session.data(for: deleteReq)
        let deleteHTTP = try #require(deleteResp as? HTTPURLResponse)
        #expect(deleteHTTP.statusCode == 405)
        let allowHeader = try #require(deleteHTTP.value(forHTTPHeaderField: "Allow"))
        #expect(allowHeader.contains("GET"))

        // 3. Rota inexistente /v1/shell -> 404 sem ecoar /v1/shell
        var shellReq = URLRequest(url: baseURL.appendingPathComponent("/v1/shell"))
        shellReq.setValue("Bearer \(server.authToken)", forHTTPHeaderField: "Authorization")
        let (shellData, shellResp) = try await session.data(for: shellReq)
        #expect((shellResp as? HTTPURLResponse)?.statusCode == 404)
        let shellBody = String(data: shellData, encoding: .utf8) ?? ""
        #expect(!shellBody.contains("/v1/shell"))

        // 4. POST /v1/remote/command > 4096 bytes -> 413
        var bigCmdReq = URLRequest(url: baseURL.appendingPathComponent("/v1/remote/command"))
        bigCmdReq.httpMethod = "POST"
        bigCmdReq.setValue("Bearer \(server.authToken)", forHTTPHeaderField: "Authorization")
        bigCmdReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        bigCmdReq.httpBody = Data(repeating: UInt8(ascii: "a"), count: 4097)
        let (_, bigCmdResp) = try await session.data(for: bigCmdReq)
        #expect((bigCmdResp as? HTTPURLResponse)?.statusCode == 413)

        // 5. X-Device-Name com \r\n e > 80 chars é sanitizado/truncado
        let dirtyName = "Evil\r\nDevice " + String(repeating: "X", count: 90)
        let sanitizedUnit = RemoteHeaderSanitizer.sanitize(dirtyName, maxLength: 64)
        #expect(sanitizedUnit != nil)
        #expect(sanitizedUnit?.contains("\r") == false)
        #expect(sanitizedUnit?.contains("\n") == false)
        #expect((sanitizedUnit?.count ?? 999) <= 64)

        var dirtyPing = URLRequest(url: baseURL.appendingPathComponent("/v1/ping"))
        dirtyPing.setValue("Bearer \(server.authToken)", forHTTPHeaderField: "Authorization")
        dirtyPing.setValue("dev-dirty", forHTTPHeaderField: "X-Device-Id")
        dirtyPing.setValue(dirtyName, forHTTPHeaderField: "X-Device-Name")
        dirtyPing.setValue("iOS", forHTTPHeaderField: "X-Device-Platform")
        let (_, dirtyPingResp) = try await session.data(for: dirtyPing)
        #expect((dirtyPingResp as? HTTPURLResponse)?.statusCode == 200)

        let tracked = try #require(server.connectedDevices.first { $0.id == "dev-dirty" })
        #expect(!tracked.name.contains("\r"))
        #expect(!tracked.name.contains("\n"))
        #expect(tracked.name.count <= 64)
    }

    @Test("Relay de prévia ao vivo entrega versão parcial e encerra ao chegar transcrição final")
    @MainActor
    func testLivePreviewBrokerRelayAndFinish() async throws {
        let (defaults, suite) = makeIsolatedDefaults(prefix: "zspeak.remote.previewrelay.tests")
        defer { cleanupIsolatedDefaults(defaults, suite: suite) }
        defaults.set(false, forKey: RemoteBridgeServer.DefaultsKey.enabled)

        let server = RemoteBridgeServer(
            userDefaults: defaults,
            transcribeSamples: { _, _ in
                RemoteTranscriptionOutcome(text: "texto final", durationSeconds: 1.0, processingMs: 22)
            }
        )
        server.transcribePreviewSamples = { _ in
            RemoteTranscriptionOutcome(text: "prévia ao vivo", durationSeconds: 0.5, processingMs: 11)
        }

        let port = try await server.startAndWaitUntilReady(port: 0)
        defer { server.stop() }

        let session = URLSession(configuration: .ephemeral)
        let baseURL = URL(string: "http://127.0.0.1:\(port)")!

        var pollReq1 = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/remote/preview?requestId=req-prev&afterVersion=0&wait=3")!)
        pollReq1.setValue("Bearer \(server.authToken)", forHTTPHeaderField: "Authorization")
        let pollTask = Task {
            try await session.data(for: pollReq1)
        }
        try await Task.sleep(for: .milliseconds(40))

        var previewReq = URLRequest(url: baseURL.appendingPathComponent("/v1/transcribe"))
        previewReq.httpMethod = "POST"
        previewReq.setValue("Bearer \(server.authToken)", forHTTPHeaderField: "Authorization")
        previewReq.setValue("pcm16le-16000-mono", forHTTPHeaderField: "X-Audio-Format")
        previewReq.setValue("preview", forHTTPHeaderField: "X-Mode")
        previewReq.setValue("req-prev", forHTTPHeaderField: "X-Request-Id")
        previewReq.httpBody = Data(count: 8_000 * 2)

        let (_, prevResp) = try await session.data(for: previewReq)
        #expect((prevResp as? HTTPURLResponse)?.statusCode == 200)

        let (pollData1, pollHTTP1) = try await pollTask.value
        #expect((pollHTTP1 as? HTTPURLResponse)?.statusCode == 200)
        let decoded1 = try JSONDecoder().decode(RemotePreviewResponse.self, from: pollData1)
        #expect(decoded1.text == "prévia ao vivo")
        #expect(decoded1.version == 1)
        #expect(!decoded1.finished)

        var finalReq = URLRequest(url: baseURL.appendingPathComponent("/v1/transcribe"))
        finalReq.httpMethod = "POST"
        finalReq.setValue("Bearer \(server.authToken)", forHTTPHeaderField: "Authorization")
        finalReq.setValue("pcm16le-16000-mono", forHTTPHeaderField: "X-Audio-Format")
        finalReq.setValue("req-prev", forHTTPHeaderField: "X-Request-Id")
        finalReq.httpBody = Data(count: 3_200 * 2)

        let (_, finalResp) = try await session.data(for: finalReq)
        #expect((finalResp as? HTTPURLResponse)?.statusCode == 200)

        var pollReq2 = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/remote/preview?requestId=req-prev&afterVersion=1&wait=3")!)
        pollReq2.setValue("Bearer \(server.authToken)", forHTTPHeaderField: "Authorization")
        let (pollData2, pollHTTP2) = try await session.data(for: pollReq2)
        #expect((pollHTTP2 as? HTTPURLResponse)?.statusCode == 200)
        let decoded2 = try JSONDecoder().decode(RemotePreviewResponse.self, from: pollData2)
        #expect(decoded2.finished)
    }

    @Test("GET /v1/remote/history exige auth e pagina itens do mais novo para o mais antigo")
    @MainActor
    func testRemoteHistoryPaginationAndAuth() async throws {
        let (defaults, suite) = makeIsolatedDefaults(prefix: "zspeak.remote.history.tests")
        defer { cleanupIsolatedDefaults(defaults, suite: suite) }
        defaults.set(false, forKey: RemoteBridgeServer.DefaultsKey.enabled)

        let server = RemoteBridgeServer(userDefaults: defaults)
        let seededItems = (1...5).reversed().map { idx in
            RemoteHistoryItem(
                id: "hist-\(idx)",
                text: "Transcrição \(idx)",
                timestampEpochSeconds: 1_700_000_000.0 + Double(idx),
                durationSeconds: 1.5,
                processingMs: 60 + idx,
                sourceApp: "Antigravity",
                origin: "mobile"
            )
        }
        server.historyProvider = { offset, limit in
            let start = min(offset, seededItems.count)
            let end = min(start + limit, seededItems.count)
            return RemoteHistoryResponse(
                ok: true,
                items: Array(seededItems[start..<end]),
                offset: offset,
                limit: limit,
                total: seededItems.count,
                hasMore: end < seededItems.count
            )
        }

        let port = try await server.startAndWaitUntilReady(port: 0)
        defer { server.stop() }

        let session = URLSession(configuration: .ephemeral)

        // Sem bearer token -> 401
        let unauthReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/remote/history?offset=0&limit=2")!)
        let (_, unauthResp) = try await session.data(for: unauthReq)
        #expect((unauthResp as? HTTPURLResponse)?.statusCode == 401)

        // Página 1 (offset 0, limit 2)
        var req1 = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/remote/history?offset=0&limit=2")!)
        req1.setValue("Bearer \(server.authToken)", forHTTPHeaderField: "Authorization")
        let (data1, resp1) = try await session.data(for: req1)
        #expect((resp1 as? HTTPURLResponse)?.statusCode == 200)
        let page1 = try JSONDecoder().decode(RemoteHistoryResponse.self, from: data1)
        #expect(page1.total == 5)
        #expect(page1.hasMore)
        #expect(page1.items.map(\.id) == ["hist-5", "hist-4"])

        // Página 2 (offset 2, limit 2)
        var req2 = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/remote/history?offset=2&limit=2")!)
        req2.setValue("Bearer \(server.authToken)", forHTTPHeaderField: "Authorization")
        let (data2, resp2) = try await session.data(for: req2)
        #expect((resp2 as? HTTPURLResponse)?.statusCode == 200)
        let page2 = try JSONDecoder().decode(RemoteHistoryResponse.self, from: data2)
        #expect(page2.hasMore)
        #expect(page2.items.map(\.id) == ["hist-3", "hist-2"])

        // Página 3 (offset 4, limit 2) -> último item, hasMore == false
        var req3 = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/remote/history?offset=4&limit=2")!)
        req3.setValue("Bearer \(server.authToken)", forHTTPHeaderField: "Authorization")
        let (data3, resp3) = try await session.data(for: req3)
        #expect((resp3 as? HTTPURLResponse)?.statusCode == 200)
        let page3 = try JSONDecoder().decode(RemoteHistoryResponse.self, from: data3)
        #expect(!page3.hasMore)
        #expect(page3.items.map(\.id) == ["hist-1"])
    }
}
