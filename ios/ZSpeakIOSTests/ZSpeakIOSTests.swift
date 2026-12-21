import AVFoundation
import Foundation
#if canImport(UIKit)
import UIKit
#endif
import XCTest

// MARK: - Helper de espera determinística

private func waitUntil(
    timeoutMs: UInt64 = 2_000,
    intervalMs: UInt64 = 10,
    isolation: isolated (any Actor)? = #isolation,
    _ description: String = "condição não satisfeita",
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: () async -> Bool
) async throws {
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(timeoutMs))
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(intervalMs))
    }
    if await condition() { return }
    XCTFail("Timeout após \(timeoutMs)ms: \(description)", file: file, line: line)
}

// MARK: - Mock URLProtocol para testes de ZSpeakAPIClient

private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

// MARK: - Mock API Client para KeyboardSessionController

private actor MockRemoteClientState {
    var pingResponse = RemotePingResponse(
        ok: true,
        app: "zspeak",
        version: "1.0.72",
        modelName: "Parakeet Ultra",
        modelReady: true,
        companionConnected: true,
        companionState: "ready",
        latestSequence: 1
    )
    var commandResponses: [String: RemoteCommandResponse] = [:]
    var resultResponse = RemoteResultResponse(
        ok: true,
        ready: true,
        requestId: "req-1",
        text: "Olá mundo",
        durationSeconds: 1.2,
        processingMs: 140,
        sequence: 2,
        error: nil
    )
    var previewResponse = RemotePreviewResponse(
        ok: true,
        requestId: "req-1",
        text: "",
        version: 0,
        finished: true
    )
    var previewSequence: [RemotePreviewResponse] = []
    var transcribeResponse = RemoteTranscribeResponse(
        ok: true,
        requestId: "req-1",
        text: "Texto reenviado",
        durationSeconds: 1.0,
        processingMs: 75,
        sequence: 11
    )
    var transcribeError: Error?
    var pingError: Error?
    var remoteHistoryItems: [RemoteHistoryItem] = []
    var fetchedHistoryOffsets: [Int] = []
    var recordedActions: [(action: String, requestId: String)] = []
    var transcribeCallsCount = 0
    var completedPings = 0
    var simulatedDelayMs: UInt64 = 0

    func setSimulatedDelayMs(_ ms: UInt64) { simulatedDelayMs = ms }
    func recordPingCompleted() { completedPings += 1 }

    func setPing(_ ping: RemotePingResponse) { pingResponse = ping }
    func setPingError(_ error: Error?) { pingError = error }
    func setCommandResponse(action: String, response: RemoteCommandResponse) {
        commandResponses[action] = response
    }
    func setResult(_ result: RemoteResultResponse) { resultResponse = result }
    func setPreview(_ preview: RemotePreviewResponse) {
        previewResponse = preview
        previewSequence = []
    }
    func setPreviewSequence(_ sequence: [RemotePreviewResponse]) {
        previewSequence = sequence
    }
    func setTranscribeResponse(_ response: RemoteTranscribeResponse) {
        transcribeResponse = response
    }
    func setTranscribeError(_ error: Error?) {
        transcribeError = error
    }
    func setRemoteHistory(_ items: [RemoteHistoryItem]) {
        remoteHistoryItems = items
    }
    func historyPage(offset: Int, limit: Int) -> RemoteHistoryResponse {
        fetchedHistoryOffsets.append(offset)
        let sorted = remoteHistoryItems.sorted { $0.timestampEpochSeconds > $1.timestampEpochSeconds }
        let start = min(max(0, offset), sorted.count)
        let end = min(start + max(1, limit), sorted.count)
        return RemoteHistoryResponse(
            ok: true,
            items: Array(sorted[start..<end]),
            offset: offset,
            limit: limit,
            total: sorted.count,
            hasMore: end < sorted.count
        )
    }
    func nextPreview(afterVersion: Int) -> RemotePreviewResponse {
        if let next = previewSequence.first(where: { $0.version > afterVersion }) {
            return next
        }
        return previewResponse
    }
    func record(action: String, requestId: String) {
        recordedActions.append((action, requestId))
    }
    func incrementTranscribeCalls() {
        transcribeCallsCount += 1
    }
    func actions() -> [(action: String, requestId: String)] { recordedActions }
}

private final class MockRemoteClient: ZSpeakRemoteClientProtocol, @unchecked Sendable {
    let state = MockRemoteClientState()

    func ping(config: PairingConfig) async throws -> RemotePingResponse {
        let delay = await state.simulatedDelayMs
        if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
        if let err = await state.pingError {
            await state.recordPingCompleted()
            throw err
        }
        let response = await state.pingResponse
        await state.recordPingCompleted()
        return response
    }

    func sendCommand(config: PairingConfig, action: String, requestId: String) async throws -> RemoteCommandResponse {
        let delay = await state.simulatedDelayMs
        if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
        await state.record(action: action, requestId: requestId)
        if let custom = await state.commandResponses[action] {
            return custom
        }
        return RemoteCommandResponse(ok: true, state: "recording", reason: nil, requestId: requestId)
    }

    func transcribePCM16(
        config: PairingConfig,
        pcmData: Data,
        requestId: String?,
        sourceApp: String,
        mode: String
    ) async throws -> RemoteTranscribeResponse {
        await state.incrementTranscribeCalls()
        if let error = await state.transcribeError {
            throw error
        }
        return await state.transcribeResponse
    }

    func waitForResult(config: PairingConfig, requestId: String, waitSeconds: Int) async throws -> RemoteResultResponse {
        let delay = await state.simulatedDelayMs
        if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
        return await state.resultResponse
    }

    func waitForLatest(config: PairingConfig, afterSequence: Int, waitSeconds: Int) async throws -> RemoteResultResponse {
        await state.resultResponse
    }

    func waitForPreview(
        config: PairingConfig,
        requestId: String,
        afterVersion: Int,
        waitSeconds: Int
    ) async throws -> RemotePreviewResponse {
        let delay = await state.simulatedDelayMs
        if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
        let current = await state.nextPreview(afterVersion: afterVersion)
        if afterVersion >= current.version && !current.finished {
            try await Task.sleep(for: .milliseconds(30))
        }
        return await state.nextPreview(afterVersion: afterVersion)
    }

    func fetchHistory(config: PairingConfig, offset: Int, limit: Int) async throws -> RemoteHistoryResponse? {
        let delay = await state.simulatedDelayMs
        if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
        return await state.historyPage(offset: offset, limit: limit)
    }
}

// MARK: - Testes

final class PairingConfigTests: XCTestCase {
    func testAudioDestinationHidesCredentialsAndURLParameters() {
        let config = PairingConfig(baseURL: "https://user:secret@host.example:8443/path?token=private#key", token: "token")
        XCTAssertEqual(config.audioDestination, "host.example:8443")
        XCTAssertEqual(PairingConfig(baseURL: "https://host.example", token: "token").audioDestination, "host.example")
    }

    func testParseAndRoundTripValidPairingURL() {
        let raw = "  zspeak://pair?url=http%3A%2F%2F100.64.1.2%3A48731&token=abc_123  "
        let parsed = PairingConfig.parse(pairingString: raw)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.baseURL, "http://100.64.1.2:48731")
        XCTAssertEqual(parsed?.token, "abc_123")

        let regenerated = PairingConfig.parse(pairingString: parsed!.pairingURLString)
        XCTAssertEqual(regenerated, parsed)
    }

    func testRejectsInvalidURLs() {
        XCTAssertNil(PairingConfig.parse(pairingString: "https://example.com"))
        XCTAssertNil(PairingConfig.parse(pairingString: "zspeak://pair?url=ftp://1.2.3.4&token=abc"))
        XCTAssertNil(PairingConfig.parse(pairingString: "zspeak://pair?url=http://127.0.0.1:48731&token="))
    }

    func testStoreSaveLoadAndClear() {
        let suiteName = "zspeak.ios.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = PairingConfigStore(userDefaults: defaults)
        XCTAssertNil(store.load())

        let config = PairingConfig(baseURL: "http://127.0.0.1:48731/", token: "tok-1")
        store.save(config)
        XCTAssertEqual(store.load(), PairingConfig(baseURL: "http://127.0.0.1:48731", token: "tok-1"))

        store.clear()
        XCTAssertNil(store.load())
    }

    func testPairingConfigStorePersistsHapticsAndAutoRecord() {
        let suiteName = "zspeak.ios.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = PairingConfigStore(userDefaults: defaults)
        XCTAssertTrue(store.hapticEnabled)
        XCTAssertFalse(store.autoRecordOnOpen)

        store.hapticEnabled = false
        store.autoRecordOnOpen = true

        let reloadedStore = PairingConfigStore(userDefaults: defaults)
        XCTAssertFalse(reloadedStore.hapticEnabled)
        XCTAssertTrue(reloadedStore.autoRecordOnOpen)
    }

    func testStoreMigratesLegacyDefaultsIntoSharedSuite() {
        let legacySuite = "zspeak.ios.tests.legacy.\(UUID().uuidString)"
        let sharedSuite = "zspeak.ios.tests.shared.\(UUID().uuidString)"
        let legacy = UserDefaults(suiteName: legacySuite)!
        let shared = UserDefaults(suiteName: sharedSuite)!
        defer {
            legacy.removePersistentDomain(forName: legacySuite)
            shared.removePersistentDomain(forName: sharedSuite)
        }

        let legacyStore = PairingConfigStore(userDefaults: legacy)
        legacyStore.save(PairingConfig(baseURL: "https://zspeak.example.com", token: "tok-legacy"))
        legacyStore.hapticEnabled = false
        legacyStore.autoRecordOnOpen = true

        let migratedStore = PairingConfigStore(userDefaults: shared, legacyDefaults: legacy)
        XCTAssertEqual(migratedStore.load(), PairingConfig(baseURL: "https://zspeak.example.com", token: "tok-legacy"))
        XCTAssertFalse(migratedStore.hapticEnabled)
        XCTAssertTrue(migratedStore.autoRecordOnOpen)

        // Alteração já existente na suite compartilhada não deve ser sobrescrita pela migração.
        migratedStore.save(PairingConfig(baseURL: "https://novo.example.com", token: "tok-novo"))
        let secondLoad = PairingConfigStore(userDefaults: shared, legacyDefaults: legacy)
        XCTAssertEqual(secondLoad.load(), PairingConfig(baseURL: "https://novo.example.com", token: "tok-novo"))
    }

    func testPairingConfigStoreMigratesPlaintextTokenToKeychainAndNeverLeaksToUserDefaults() {
        let suiteName = "zspeak.ios.tests.kc.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Simula instalação antiga com token em texto puro no UserDefaults.
        defaults.set("https://zspeak.barberon.zandonais.com:8444", forKey: "zspeak.remote.baseURL")
        defaults.set("tok-plaintext-antigo", forKey: "zspeak.remote.token")

        let tokenStorage = InMemoryPairingTokenStorage()
        let store = PairingConfigStore(userDefaults: defaults, tokenStorage: tokenStorage)

        // Deve ter migrado transparentemente e removido a chave plaintext do UserDefaults.
        XCTAssertNil(defaults.string(forKey: "zspeak.remote.token"))
        XCTAssertEqual(store.load(), PairingConfig(baseURL: "https://zspeak.barberon.zandonais.com:8444", token: "tok-plaintext-antigo"))

        // Novo save grava apenas no tokenStorage (Keychain) e nunca em UserDefaults.
        store.save(PairingConfig(baseURL: "https://zspeak.example.com", token: "tok-seguro-keychain"))
        XCTAssertNil(defaults.string(forKey: "zspeak.remote.token"))
        let dict = defaults.persistentDomain(forName: suiteName) ?? [:]
        XCTAssertFalse(dict.values.contains { String(describing: $0).contains("tok-seguro-keychain") })
        XCTAssertEqual(store.load()?.token, "tok-seguro-keychain")

        store.clear()
        XCTAssertNil(store.load())
    }

    func testSharedKeychainAccessGroupResolverValidatesPrefixAndRejectsUnexpandedPlaceholder() {
        // Valor válido expandido pelo Xcode no Info.plist (`<TEAM_ID>.com.michelzandonai.zspeak.shared`).
        let resolved = SharedKeychainAccessGroupResolver.resolve(
            infoDictionaryOverride: [
                SharedKeychainAccessGroupResolver.infoPlistKey: "TEAM123456.com.michelzandonai.zspeak.shared"
            ],
            keychainPrefixProbe: { nil }
        )
        XCTAssertEqual(resolved, "TEAM123456.com.michelzandonai.zspeak.shared")

        // Placeholder não expandido `$(AppIdentifierPrefix)...` deve ser rejeitado e recorrer ao probe de prefixo.
        let fromProbe = SharedKeychainAccessGroupResolver.resolve(
            infoDictionaryOverride: [
                SharedKeychainAccessGroupResolver.infoPlistKey: "$(AppIdentifierPrefix)com.michelzandonai.zspeak.shared"
            ],
            keychainPrefixProbe: { "ABCDE98765." }
        )
        XCTAssertEqual(fromProbe, "ABCDE98765.com.michelzandonai.zspeak.shared")

        // App Group (sem sufixo compartilhado correto) não é aceito como access group de Keychain.
        XCTAssertNil(SharedKeychainAccessGroupResolver.validatedGroup("group.com.michelzandonai.zspeak"))

        // KeychainPairingTokenStorage e KeychainCloudTokenStorage recebem o access group resolvido.
        let pairingKC = KeychainPairingTokenStorage(accessGroup: resolved)
        let cloudKC = KeychainCloudTokenStorage(accessGroup: resolved)
        XCTAssertEqual(pairingKC.accessGroup, "TEAM123456.com.michelzandonai.zspeak.shared")
        XCTAssertEqual(cloudKC.accessGroup, "TEAM123456.com.michelzandonai.zspeak.shared")
    }

    func testAccidentalCaptureGuardRejectsTooShortSilenceAndClicksAndAcceptsSpeech() {
        // 1) Captura muito curta (< 0.35s) -> descartada como toque acidental.
        let shortSamples = [Float](repeating: 0.2, count: 3_200) // 0.20s a 16 kHz
        XCTAssertEqual(AccidentalCaptureGuard.evaluate(samples: shortSamples), .discarded(.tooShort))

        // 2) Silêncio / ruído ambiente baixo (1.0s) -> descartado.
        var ambientNoise = [Float](repeating: 0, count: 16_000)
        for i in ambientNoise.indices {
            ambientNoise[i] = 0.004 * sin(Float(i) * 0.15)
        }
        XCTAssertEqual(AccidentalCaptureGuard.evaluate(samples: ambientNoise), .discarded(.silenceOrAmbientNoise))

        // 3) Clique impulsivo único (~10ms) no meio de silêncio -> descartado (< 3 frames sustentados).
        var singleClick = [Float](repeating: 0, count: 16_000)
        for i in 4_000..<4_160 {
            singleClick[i] = 0.45
        }
        XCTAssertEqual(AccidentalCaptureGuard.evaluate(samples: singleClick), .discarded(.silenceOrAmbientNoise))

        // 4) Fala válida (>= 0.35s com energia sustentada) -> aceita.
        var speech = [Float](repeating: 0, count: 16_000)
        for i in 2_000..<12_000 {
            speech[i] = 0.22 * sin(Float(i) * 0.09)
        }
        XCTAssertEqual(AccidentalCaptureGuard.evaluate(samples: speech), .valid)
    }
}

final class PCM16AudioEncoderTests: XCTestCase {
    func testEncodePCM16LEClampingAndLittleEndianBytes() {
        let samples: [Float] = [0.0, 1.0, -1.0, 2.5, -2.5, .nan]
        let data = PCM16AudioEncoder.encodePCM16LE(samples)
        XCTAssertEqual(data.count, samples.count * 2)

        func int16At(_ index: Int) -> Int16 {
            let lo = UInt16(data[index * 2])
            let hi = UInt16(data[index * 2 + 1]) << 8
            return Int16(bitPattern: lo | hi)
        }

        XCTAssertEqual(int16At(0), 0)
        XCTAssertEqual(int16At(1), 32767)
        XCTAssertEqual(int16At(2), -32767)
        XCTAssertEqual(int16At(3), 32767)
        XCTAssertEqual(int16At(4), -32767)
        XCTAssertEqual(int16At(5), 0)
    }

    func testNormalizedRMSAndResampling() {
        XCTAssertEqual(PCM16AudioEncoder.normalizedRMS([]), 0)
        // Ruído ambiente (-46 dBFS) e silêncio devem permanecer zerados
        XCTAssertEqual(PCM16AudioEncoder.normalizedRMS([Float](repeating: 0.001, count: 64)), 0)
        XCTAssertEqual(PCM16AudioEncoder.normalizedRMS([Float](repeating: 0.005, count: 64)), 0)

        // Fala normal (~0.08 ≈ -22 dBFS) fica expressiva sem bater no teto 1.0
        let normalSpeech = [Float](repeating: 0.08, count: 64)
        let normalLevel = PCM16AudioEncoder.normalizedRMS(normalSpeech)
        XCTAssertGreaterThan(normalLevel, 0.45)
        XCTAssertLessThan(normalLevel, 0.70)

        // Fala forte (~0.2 ≈ -14 dBFS) e pico alto (~0.5 ≈ -6 dBFS)
        let loudLevel = PCM16AudioEncoder.normalizedRMS([0.2, -0.2, 0.2, -0.2])
        XCTAssertGreaterThan(loudLevel, 0.70)
        XCTAssertLessThan(loudLevel, 0.90)
        XCTAssertGreaterThanOrEqual(PCM16AudioEncoder.normalizedRMS([0.5, -0.5, 0.5, -0.5]), 0.95)

        let source48k = [Float](repeating: 0.5, count: 480)
        let resampled = PCM16AudioEncoder.resampleTo16kMono(source48k, sourceSampleRate: 48_000)
        XCTAssertEqual(resampled.count, 160)
    }

    func testNormalizeForSpeechBoostsQuietArmLengthVoiceWithoutClippingAndPreservesSilence() {
        let silence: [Float] = [0.0002, -0.0003, 0.0001, -0.0002]
        let silenceOut = PCM16AudioEncoder.normalizeForSpeech(silence)
        XCTAssertEqual(silenceOut, silence)

        let quietSpeech = [Float](repeating: 0.025, count: 160)
        let boosted = PCM16AudioEncoder.normalizeForSpeech(quietSpeech)
        XCTAssertGreaterThan(boosted[0], 0.09)
        XCTAssertLessThanOrEqual(boosted[0], 0.80)
    }
}

final class ZSpeakAPIClientTests: XCTestCase {
    private func makeMockClient() -> ZSpeakAPIClient {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockURLProtocol.self]
        return ZSpeakAPIClient(session: URLSession(configuration: cfg))
    }

    func testTranscribePCM16SendsExpectedHeadersAndDecodesResponse() async throws {
        let client = makeMockClient()
        let config = PairingConfig(baseURL: "http://127.0.0.1:48731", token: "secret-xyz")

        MockURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/v1/transcribe")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer secret-xyz")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Audio-Format"), "pcm16le-16000-mono")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Request-Id"), "req-42")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Source-App"), "WhatsApp")

            let payload = RemoteTranscribeResponse(
                ok: true,
                requestId: "req-42",
                text: "Teste rápido",
                durationSeconds: 0.8,
                processingMs: 95,
                sequence: 7
            )
            let data = try JSONEncoder().encode(payload)
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, data)
        }

        let response = try await client.transcribePCM16(
            config: config,
            pcmData: Data([0, 0, 1, 0]),
            requestId: "req-42",
            sourceApp: "WhatsApp"
        )
        XCTAssertEqual(response.text, "Teste rápido")
        XCTAssertEqual(response.processingMs, 95)
        XCTAssertEqual(response.sequence, 7)
    }

    func testUnauthorizedMapsToUnauthorizedError() async {
        let client = makeMockClient()
        let config = PairingConfig(baseURL: "http://127.0.0.1:48731", token: "wrong")

        MockURLProtocol.handler = { request in
            let resp = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
            return (resp, Data("{\"ok\":false,\"error\":\"nope\"}".utf8))
        }

        do {
            _ = try await client.ping(config: config)
            XCTFail("Era esperado erro unauthorized")
        } catch let error as ZSpeakAPIError {
            XCTAssertEqual(error, .unauthorized)
        } catch {
            XCTFail("Erro inesperado: \(error)")
        }
    }

    func testTranscribePreviewSendsPreviewHeaderAndIOSMetadata() async throws {
        let client = makeMockClient()
        let config = PairingConfig(baseURL: "http://127.0.0.1:48731", token: "secret-xyz")

        MockURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/v1/transcribe")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer secret-xyz")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Mode"), "preview")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Device-Platform"), "iOS")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Request-Id"), "req-preview")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Source-App"), "Notes")

            let payload = RemoteTranscribeResponse(
                ok: true,
                requestId: "req-preview",
                text: "Prévia",
                durationSeconds: 0.4,
                processingMs: 42,
                sequence: 8
            )
            let data = try JSONEncoder().encode(payload)
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, data)
        }

        let response = try await client.transcribePCM16(
            config: config,
            pcmData: Data([0, 0, 1, 0]),
            requestId: "req-preview",
            sourceApp: "Notes",
            mode: "preview"
        )
        XCTAssertEqual(response.text, "Prévia")
        XCTAssertEqual(response.sequence, 8)
    }

    func testRateLimitedMapsToRateLimitedError() async {
        let client = makeMockClient()
        let config = PairingConfig(baseURL: "http://127.0.0.1:48731", token: "tok")

        MockURLProtocol.handler = { request in
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 429,
                httpVersion: nil,
                headerFields: ["Retry-After": "30"]
            )!
            return (resp, Data("{\"ok\":false,\"error\":\"rate_limited\"}".utf8))
        }

        do {
            _ = try await client.ping(config: config)
            XCTFail("Era esperado erro rateLimited")
        } catch let error as ZSpeakAPIError {
            XCTAssertEqual(error, .rateLimited(30))
        } catch {
            XCTFail("Erro inesperado: \(error)")
        }
    }

    func testClientUsesVPSSafeTimeouts() async throws {
        let client = makeMockClient()
        let config = PairingConfig(baseURL: "https://zspeak.example.com", token: "tok")
        var observedTimeouts: [String: TimeInterval] = [:]

        MockURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            let mode = request.value(forHTTPHeaderField: "X-Mode") ?? ""
            let key = mode.isEmpty ? path : "\(path):\(mode)"
            observedTimeouts[key] = request.timeoutInterval

            let body: Data
            if path == "/v1/ping" {
                body = try JSONEncoder().encode(
                    RemotePingResponse(
                        ok: true,
                        app: "zspeak",
                        version: "1.0.77",
                        modelName: "Parakeet Ultra",
                        modelReady: true,
                        companionConnected: true,
                        companionState: "ready",
                        latestSequence: 1
                    )
                )
            } else if path == "/v1/remote/command" {
                body = try JSONEncoder().encode(
                    RemoteCommandResponse(ok: true, state: "recording", reason: nil, requestId: "req")
                )
            } else {
                body = try JSONEncoder().encode(
                    RemoteTranscribeResponse(
                        ok: true,
                        requestId: "req",
                        text: "ok",
                        durationSeconds: 0.5,
                        processingMs: 50,
                        sequence: 1
                    )
                )
            }
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, body)
        }

        _ = try await client.ping(config: config)
        _ = try await client.sendCommand(config: config, action: "start", requestId: "req")
        _ = try await client.transcribePCM16(config: config, pcmData: Data([0, 0, 1, 0]), requestId: "req", mode: "preview")
        _ = try await client.transcribePCM16(config: config, pcmData: Data([0, 0, 1, 0]), requestId: "req", mode: "final")

        XCTAssertGreaterThanOrEqual(observedTimeouts["/v1/ping"] ?? 0, 10)
        XCTAssertGreaterThanOrEqual(observedTimeouts["/v1/remote/command"] ?? 0, 10)
        XCTAssertGreaterThanOrEqual(observedTimeouts["/v1/transcribe:preview"] ?? 0, 8)
        XCTAssertGreaterThanOrEqual(observedTimeouts["/v1/transcribe:final"] ?? 0, 45)
    }

    func testFetchLatestOTADecodesReleaseMetadataWithBearerHeader() async throws {
        let client = makeMockClient()
        let config = PairingConfig(baseURL: "https://zspeak.example.com:8444", token: "tok-ota")

        MockURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/v1/ota/latest")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer tok-ota")

            let payload = RemoteOTAReleaseInfo(
                ok: true,
                version: "1.0.83",
                build: 183,
                publishedAt: "2026-11-29T00:00:00Z",
                notes: "Melhorias OTA",
                ios: RemoteOTAIOSInfo(
                    version: "1.0.83",
                    build: 183,
                    manifestUrl: "https://zspeak.example.com:8444/ota/abc/manifest.plist",
                    installUrl: "itms-services://?action=download-manifest&url=https%3A%2F%2Fzspeak.example.com%3A8444%2Fota%2Fabc%2Fmanifest.plist",
                    pageUrl: "https://zspeak.example.com:8444/ota/abc/"
                ),
                android: RemoteOTAAndroidInfo(
                    version: "1.0.83",
                    versionCode: 183,
                    apkUrl: "https://zspeak.example.com:8444/ota/abc/zspeak-android.apk",
                    sha256: "deadbeef"
                )
            )
            let data = try JSONEncoder().encode(payload)
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, data)
        }

        let release = try await client.fetchLatestOTA(config: config)
        XCTAssertEqual(release?.version, "1.0.83")
        XCTAssertEqual(release?.ios?.build, 183)
        XCTAssertEqual(release?.notes, "Melhorias OTA")
    }

    func testFetchLatestOTAReturnsNilOn404WithoutThrowing() async throws {
        let client = makeMockClient()
        let config = PairingConfig(baseURL: "http://127.0.0.1:48731", token: "tok-local")

        MockURLProtocol.handler = { request in
            let resp = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (resp, Data("{\"ok\":false,\"error\":\"not_found\"}".utf8))
        }

        let release = try await client.fetchLatestOTA(config: config)
        XCTAssertNil(release)
    }

    func testAppVersionComparatorHandlesSemanticAndBuildNumbers() {
        XCTAssertTrue(AppVersionComparator.isNewer(remoteVersion: "1.0.100", remoteBuild: 199, thanVersion: "1.0.99", currentBuild: 198))
        XCTAssertTrue(AppVersionComparator.isNewer(remoteVersion: "1.0.82", remoteBuild: 183, thanVersion: "1.0.82", currentBuild: 182))
        XCTAssertFalse(AppVersionComparator.isNewer(remoteVersion: "1.0.82", remoteBuild: 182, thanVersion: "1.0.82", currentBuild: 182))
        XCTAssertFalse(AppVersionComparator.isNewer(remoteVersion: "1.0.81", remoteBuild: 190, thanVersion: "1.0.82", currentBuild: 182))
    }

    func testPairingStoreTracksAndConsumesCompletedOTAInstall() {
        let suite = "zspeak.ota.track.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        XCTAssertNil(store.consumeCompletedOTAInstall(currentVersion: "1.0.91", currentBuild: 191))

        store.markPendingOTAInstall(version: "1.0.92", build: 192)
        // Ainda na build anterior -> não consome nem exibe confirmação
        XCTAssertNil(store.consumeCompletedOTAInstall(currentVersion: "1.0.91", currentBuild: 191))
        XCTAssertEqual(store.pendingOTAInstallBuild, 192)

        // App reaberto já na build alvo -> consome e limpa o marcador
        XCTAssertEqual(store.consumeCompletedOTAInstall(currentVersion: "1.0.92", currentBuild: 192), "1.0.92")
        XCTAssertEqual(store.pendingOTAInstallBuild, 0)
        XCTAssertNil(store.consumeCompletedOTAInstall(currentVersion: "1.0.92", currentBuild: 192))
    }

    func testOTAInstallProgressEstimatorAdvancesSmoothlyAndStallsAtThreshold() {
        guard case .installing(let v0, let p0, let e0, _) = OTAInstallProgressEstimator.evaluate(version: "1.0.92", elapsedSeconds: 0) else {
            return XCTFail("Esperado .installing em 0s")
        }
        XCTAssertEqual(v0, "1.0.92")
        XCTAssertEqual(e0, 0)
        XCTAssertGreaterThan(p0, 0.1)

        guard case .installing(_, let p3, _, _) = OTAInstallProgressEstimator.evaluate(version: "1.0.92", elapsedSeconds: 3) else {
            return XCTFail("Esperado .installing em 3s")
        }
        guard case .installing(_, let p10, _, _) = OTAInstallProgressEstimator.evaluate(version: "1.0.92", elapsedSeconds: 10) else {
            return XCTFail("Esperado .installing em 10s")
        }
        XCTAssertGreaterThan(p3, p0)
        XCTAssertGreaterThan(p10, p3)
        XCTAssertLessThan(p10, 0.95)

        XCTAssertEqual(
            OTAInstallProgressEstimator.evaluate(version: "1.0.92", elapsedSeconds: OTAInstallProgressEstimator.stallThresholdSeconds),
            .stalled(version: "1.0.92")
        )
    }
}

@MainActor
final class KeyboardSessionControllerTests: XCTestCase {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "zspeak.kbd.tests.\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    func testWarmSessionRecordsAndInsertsTextWithoutLeavingApp() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "http://127.0.0.1:48731", token: "tok"))
        store.micActivationMode = .alwaysReady

        let client = MockRemoteClient()
        await client.state.setResult(
            RemoteResultResponse(
                ok: true,
                ready: true,
                requestId: "r1",
                text: "Texto ditado pelo iPhone",
                durationSeconds: 1.5,
                processingMs: 110,
                sequence: 3,
                error: nil
            )
        )

        var insertedTexts: [String] = []
        var openedURLs: [URL] = []

        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { insertedTexts.append($0) },
            onOpenURL: { openedURLs.append($0) }
        )

        XCTAssertEqual(controller.state, .idle)

        controller.toggleDictation()
        try await Task.sleep(for: .milliseconds(60))

        guard case .recording = controller.state else {
            return XCTFail("Esperado estado .recording, atual: \(controller.state)")
        }
        XCTAssertTrue(openedURLs.isEmpty)

        controller.toggleDictation()
        try await Task.sleep(for: .milliseconds(80))

        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(insertedTexts, ["Texto ditado pelo iPhone"])
        XCTAssertEqual(controller.lastLatencyMs, 110)

        let actions = await client.state.actions().map(\.action)
        XCTAssertEqual(actions, ["start", "stop"])
    }

    func testOfflineCompanionTriggersColdStartURLAndInsertsOnReturn() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "http://127.0.0.1:48731", token: "tok"))
        store.micActivationMode = .alwaysReady

        let client = MockRemoteClient()
        await client.state.setCommandResponse(
            action: "start",
            response: RemoteCommandResponse(ok: false, state: "offline", reason: "companion_offline", requestId: "req")
        )
        await client.state.setResult(
            RemoteResultResponse(
                ok: true,
                ready: true,
                requestId: "req",
                text: "Retorno automático",
                durationSeconds: 1.0,
                processingMs: 85,
                sequence: 4,
                error: nil
            )
        )

        var insertedTexts: [String] = []
        var openedURLs: [URL] = []

        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { insertedTexts.append($0) },
            onOpenURL: { openedURLs.append($0) }
        )

        controller.toggleDictation()
        try await Task.sleep(for: .milliseconds(60))

        guard case .waitingReturn(let reqID) = controller.state else {
            return XCTFail("Esperado .waitingReturn, atual: \(controller.state)")
        }
        XCTAssertEqual(openedURLs.count, 1)
        XCTAssertEqual(openedURLs.first?.scheme, "zspeak")
        XCTAssertEqual(openedURLs.first?.host, "record")
        XCTAssertEqual(store.pendingRequestID, reqID)

        controller.onAppear()
        try await Task.sleep(for: .milliseconds(80))

        XCTAssertEqual(controller.state, .idle)
        XCTAssertNil(store.pendingRequestID)
        XCTAssertEqual(insertedTexts, ["Retorno automático"])
    }

    func testKeyboardControllerUpdatesLivePreviewDuringRecordingAndClearsOnFinish() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "http://127.0.0.1:48731", token: "tok"))
        store.micActivationMode = .alwaysReady

        let client = MockRemoteClient()
        await client.state.setPreview(
            RemotePreviewResponse(
                ok: true,
                requestId: "req-preview",
                text: "Texto parcial em tempo real",
                version: 1,
                finished: true
            )
        )
        await client.state.setResult(
            RemoteResultResponse(
                ok: true,
                ready: true,
                requestId: "req-preview",
                text: "Texto final completo",
                durationSeconds: 1.4,
                processingMs: 90,
                sequence: 5,
                error: nil
            )
        )

        var buffer = ""
        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { buffer.append($0) },
            onOpenURL: { _ in },
            onDeleteBackward: {
                if !buffer.isEmpty { buffer.removeLast() }
            },
            contextBeforeCursor: { buffer }
        )

        controller.toggleDictation()
        for _ in 0..<60 {
            if case .recording = controller.state,
               controller.livePreviewText == "Texto parcial em tempo real" {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        guard case .recording = controller.state else {
            return XCTFail("Esperado estado .recording, atual: \(controller.state)")
        }
        // Prévia fica estagiada no card compositor sem sujar o input do app
        XCTAssertEqual(controller.livePreviewText, "Texto parcial em tempo real")
        XCTAssertEqual(buffer, "")

        controller.stopAndInsert()
        for _ in 0..<80 {
            if controller.state == .idle,
               controller.livePreviewText.isEmpty,
               buffer == "Texto final completo" {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(controller.livePreviewText, "")
        XCTAssertEqual(buffer, "Texto final completo")
    }

    func testStagedPreviewDoesNotMutateHostBufferAllowsReviewAndCancelsCleanly() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://vps.zspeak.app", token: "tok"))
        store.micActivationMode = .alwaysReady

        let client = MockRemoteClient()
        await client.state.setPreviewSequence([
            RemotePreviewResponse(ok: true, requestId: "req-1", text: "Olá muto", version: 1, finished: false),
            RemotePreviewResponse(ok: true, requestId: "req-1", text: "Olá mundo", version: 2, finished: true),
        ])
        await client.state.setResult(
            RemoteResultResponse(
                ok: true,
                ready: true,
                requestId: "req-1",
                text: "Olá mundo!",
                durationSeconds: 1.8,
                processingMs: 54,
                sequence: 9,
                error: nil
            )
        )

        var insertedBuffer = "Oi"
        var submitCount = 0
        var deleteCalls = 0
        let historyDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zspeak-ios-hist-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: historyDir) }

        let controller = KeyboardSessionController(
            store: store,
            historyStore: TranscriptionHistoryStore(directory: historyDir),
            client: client,
            onInsertText: { insertedBuffer.append($0) },
            onSubmitInput: { submitCount += 1 },
            onOpenURL: { _ in },
            onDeleteBackward: {
                deleteCalls += 1
                if !insertedBuffer.isEmpty { insertedBuffer.removeLast() }
            },
            contextBeforeCursor: { insertedBuffer },
            submitDelayMs: 0
        )

        XCTAssertEqual(controller.routeBadge, "VPS TLS")

        // Grava e para com ■ (cola diretamente no cursor sem submeter)
        controller.toggleDictation()
        try await waitUntil("estado .recording com prévia 'Olá mundo'") {
            if case .recording = controller.state, controller.livePreviewText == "Olá mundo" {
                return true
            }
            return false
        }

        guard case .recording = controller.state else {
            return XCTFail("Esperado estado .recording, atual: \(controller.state)")
        }
        XCTAssertEqual(controller.livePreviewText, "Olá mundo")
        XCTAssertEqual(insertedBuffer, "Oi")

        controller.stopForReview()
        try await waitUntil("retorno a .idle após stopForReview") {
            controller.state == .idle
        }

        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(insertedBuffer, "Oi Olá mundo!")
        XCTAssertEqual(submitCount, 0)
        XCTAssertEqual(controller.lastLatencyMs, 54)

        // Segunda gravação cancelada (✕) nunca apaga nem altera texto do app
        await client.state.setPreviewSequence([
            RemotePreviewResponse(ok: true, requestId: "req-2", text: "Texto descartado", version: 1, finished: true),
        ])

        controller.toggleDictation()
        try await Task.sleep(for: .milliseconds(90))
        XCTAssertEqual(controller.livePreviewText, "Texto descartado")
        XCTAssertEqual(insertedBuffer, "Oi Olá mundo!")

        controller.cancelDictation()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(insertedBuffer, "Oi Olá mundo!")
        XCTAssertEqual(deleteCalls, 0)
    }

    func testRouteBadgeAndMultipleDictationsAppendCleanlyWithSpace() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "http://127.0.0.1:48731", token: "tok"))
        store.micActivationMode = .alwaysReady

        let client = MockRemoteClient()
        await client.state.setResult(
            RemoteResultResponse(
                ok: true,
                ready: true,
                requestId: "req-m",
                text: "segunda parte",
                durationSeconds: 1.0,
                processingMs: 40,
                sequence: 10,
                error: nil
            )
        )

        var insertedBuffer = "Primeira parte,"
        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { insertedBuffer.append($0) },
            onOpenURL: { _ in },
            onDeleteBackward: {
                if !insertedBuffer.isEmpty { insertedBuffer.removeLast() }
            },
            contextBeforeCursor: { insertedBuffer }
        )

        XCTAssertEqual(controller.routeBadge, "Local")

        controller.toggleDictation()
        try await Task.sleep(for: .milliseconds(60))
        controller.stopAndInsert()
        try await Task.sleep(for: .milliseconds(80))

        XCTAssertEqual(insertedBuffer, "Primeira parte, segunda parte")
    }

    func testRecoverPendingRequestResumesRecordingWhenCompanionIsRecording() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://vps.zspeak.app", token: "tok"))
        store.micActivationMode = .alwaysReady
        store.pendingRequestID = "req-live"

        let client = MockRemoteClient()
        await client.state.setPing(
            RemotePingResponse(
                ok: true,
                app: "zspeak",
                version: "1.0.77",
                modelName: "Parakeet Ultra",
                modelReady: true,
                companionConnected: true,
                companionState: "recording",
                latestSequence: 1
            )
        )
        await client.state.setPreview(
            RemotePreviewResponse(ok: true, requestId: "req-live", text: "Falando agora", version: 1, finished: true)
        )

        var buffer = ""
        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { buffer.append($0) },
            onOpenURL: { _ in },
            contextBeforeCursor: { buffer }
        )

        controller.onAppear()
        for _ in 0..<40 {
            if case .recording = controller.state, controller.livePreviewText == "Falando agora" {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        guard case .recording(let reqID) = controller.state else {
            return XCTFail("Esperado estado .recording ao retornar com gravação ativa, atual: \(controller.state)")
        }
        XCTAssertEqual(reqID, "req-live")
        XCTAssertNil(store.pendingRequestID)
        XCTAssertEqual(controller.livePreviewText, "Falando agora")
        XCTAssertEqual(buffer, "")
    }

    func testRecoverPendingRequestFailsFastWhenCompanionOfflineAndNoResult() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://vps.zspeak.app", token: "tok"))
        store.micActivationMode = .alwaysReady
        store.pendingRequestID = "req-stale"

        let client = MockRemoteClient()
        await client.state.setPing(
            RemotePingResponse(
                ok: true,
                app: "zspeak",
                version: "1.0.77",
                modelName: "Parakeet Ultra",
                modelReady: true,
                companionConnected: false,
                companionState: "offline",
                latestSequence: 1
            )
        )
        await client.state.setResult(
            RemoteResultResponse(
                ok: true,
                ready: false,
                requestId: "req-stale",
                text: nil,
                durationSeconds: nil,
                processingMs: nil,
                sequence: 1,
                error: nil
            )
        )

        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { _ in },
            onOpenURL: { _ in }
        )

        controller.onAppear()
        try await Task.sleep(for: .milliseconds(80))

        guard case .error = controller.state else {
            return XCTFail("Esperado erro imediato quando companheiro está offline, atual: \(controller.state)")
        }
        XCTAssertNil(store.pendingRequestID)
    }

    @MainActor
    func testKeyboardReadsLivePreviewFromAppGroupWithoutMutatingHostText() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://zspeak.example.com", token: "tok"))

        let client = MockRemoteClient()
        var buffer = ""
        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { buffer.append($0) },
            onOpenURL: { _ in },
            contextBeforeCursor: { buffer }
        )

        controller.toggleDictation()
        try await Task.sleep(for: .milliseconds(40))

        guard case .recording(let reqID) = controller.state else {
            return XCTFail("Esperado .recording, atual: \(controller.state)")
        }

        store.livePreviewRequestID = reqID
        store.livePreviewText = "Prévia rápida via App Group"
        try await waitUntil("prévia via App Group propagada") {
            controller.livePreviewText == "Prévia rápida via App Group"
        }

        XCTAssertEqual(controller.livePreviewText, "Prévia rápida via App Group")
        XCTAssertEqual(buffer, "")
    }

    @MainActor
    func testStopAndInsertWritesLocalStopControlAndConsumesAppGroupCompletedResult() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://zspeak.example.com", token: "tok"))

        let client = MockRemoteClient()
        await client.state.setResult(
            RemoteResultResponse(
                ok: true,
                ready: false,
                requestId: nil,
                text: nil,
                durationSeconds: nil,
                processingMs: nil,
                sequence: 0,
                error: nil
            )
        )

        var buffer = ""
        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { buffer.append($0) },
            onOpenURL: { _ in },
            contextBeforeCursor: { buffer }
        )

        controller.toggleDictation()
        try await Task.sleep(for: .milliseconds(40))

        guard case .recording(let reqID) = controller.state else {
            return XCTFail("Esperado .recording, atual: \(controller.state)")
        }

        controller.stopAndInsert()
        XCTAssertEqual(store.localControlAction, "stop")
        XCTAssertEqual(store.localControlRequestID, reqID)

        store.completedResultRequestID = reqID
        store.completedResultText = "Finalizado localmente no iPhone"
        store.completedResultLatencyMs = 72
        store.lastSequence = 19

        try await waitUntil("resultado local consumido no App Group") {
            controller.state == .idle && buffer == "Finalizado localmente no iPhone"
        }

        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(buffer, "Finalizado localmente no iPhone")
        XCTAssertEqual(controller.lastLatencyMs, 72)
    }

    @MainActor
    func testHandleKeyboardDisappearPreservesRecordingAndReconnectsOnAppear() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .local
        store.localModelInstalled = true
        store.autoRecordOnOpen = true
        store.updateCompanionHeartbeat(state: "ready", macReachable: true, modelName: "Parakeet Ultra")

        var insertedTexts: [String] = []
        var submitCount = 0
        let controller = KeyboardSessionController(
            store: store,
            client: MockRemoteClient(),
            onInsertText: { insertedTexts.append($0) },
            onSubmitInput: { submitCount += 1 },
            onOpenURL: { _ in }
        )

        controller.toggleDictation()
        try await Task.sleep(for: .milliseconds(40))
        guard case .recording(let reqID) = controller.state else {
            return XCTFail("Esperado .recording, atual: \(controller.state)")
        }
        let originalStartedAt = try XCTUnwrap(controller.recordingStartedAt)

        // Simula o companion continuando a gravação e gerando prévia após minimizar o teclado
        store.updateCompanionHeartbeat(state: "recording", macReachable: true, modelName: "Parakeet Ultra")
        store.livePreviewRequestID = reqID
        store.livePreviewText = "Áudio longo em andamento"

        controller.handleKeyboardDisappear()
        XCTAssertEqual(controller.state, .recording(requestId: reqID))
        XCTAssertNotEqual(store.localControlAction, "cancel")
        XCTAssertEqual(store.activeRecordingRequestID, reqID)
        XCTAssertEqual(store.pendingRequestID, reqID)
        XCTAssertGreaterThan(store.activeRecordingStartedAt, 0)

        // Reabrir o teclado reconecta na mesma gravação sem iniciar outra e restaura timer + prévia
        controller.onAppear()
        guard case .recording(let resumedReqID) = controller.state else {
            return XCTFail("Esperado reconectar em .recording, atual: \(controller.state)")
        }
        XCTAssertEqual(resumedReqID, reqID)
        XCTAssertEqual(controller.livePreviewText, "Áudio longo em andamento")
        XCTAssertEqual(
            try XCTUnwrap(controller.recordingStartedAt).timeIntervalSince1970,
            originalStartedAt.timeIntervalSince1970,
            accuracy: 0.5
        )

        // Se minimizar novamente e a transcrição concluir antes de reabrir, recupera e cola sem enviar Enter
        controller.handleKeyboardDisappear()
        store.updateCompanionHeartbeat(state: "ready", macReachable: true, modelName: "Parakeet Ultra")
        store.completedResultRequestID = reqID
        store.completedResultText = "Texto recuperado após minimizar"
        store.completedResultLatencyMs = 42

        controller.onAppear()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(insertedTexts, ["Texto recuperado após minimizar"])
        XCTAssertEqual(submitCount, 0)
        XCTAssertNil(store.activeRecordingRequestID)
    }

    func testRecordingTimerFormatterFormatsMinutesHoursAndClampsNegatives() {
        XCTAssertEqual(RecordingTimerFormatter.format(elapsedSeconds: -5), "00:00")
        XCTAssertEqual(RecordingTimerFormatter.format(elapsedSeconds: 0), "00:00")
        XCTAssertEqual(RecordingTimerFormatter.format(elapsedSeconds: 59.9), "00:59")
        XCTAssertEqual(RecordingTimerFormatter.format(elapsedSeconds: 60), "01:00")
        XCTAssertEqual(RecordingTimerFormatter.format(elapsedSeconds: 3665), "1:01:05")
    }
}

@MainActor
final class HighLatency5GPerformanceTests: XCTestCase {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "zspeak.perf5g.tests.\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    func testKeyboardOpensAlreadySyncedUnder1200ms5GDelayWithoutAutoStartingWhenToggleOff() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://vps.zspeak.app", token: "tok-5g"))
        store.micActivationMode = .alwaysReady
        store.autoRecordOnOpen = false
        store.updateCompanionHeartbeat(state: "ready", macReachable: true, modelName: "Parakeet Ultra")

        let client = MockRemoteClient()
        await client.state.setSimulatedDelayMs(1200)

        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { _ in },
            onOpenURL: { _ in }
        )

        let started = CFAbsoluteTimeGetCurrent()
        controller.onAppear()
        let syncElapsedMs = (CFAbsoluteTimeGetCurrent() - started) * 1000.0

        XCTAssertLessThan(syncElapsedMs, 50.0)
        XCTAssertTrue(controller.isCompanionConnected)
        XCTAssertTrue(controller.isMacReachable)
        XCTAssertEqual(controller.state, .idle)

        try await waitUntil(timeoutMs: 3_000, "refreshPing com latência 5G concluído") {
            await client.state.completedPings >= 1
        }
        await Task.yield()
        XCTAssertEqual(controller.state, .idle)
    }

    func testStartPreviewAndCancelAreInstantUnder1200ms5GDelayViaLocalIPC() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://vps.zspeak.app", token: "tok-5g"))
        store.micActivationMode = .alwaysReady
        store.updateCompanionHeartbeat(state: "ready", macReachable: true, modelName: "Parakeet Ultra")

        let client = MockRemoteClient()
        await client.state.setSimulatedDelayMs(1200)

        var buffer = ""
        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { buffer.append($0) },
            onOpenURL: { _ in },
            contextBeforeCursor: { buffer }
        )

        let startAt = CFAbsoluteTimeGetCurrent()
        let companionAckObserver = SharedDarwinObserver(events: [.localCommand]) { _ in
            if store.localControlAction == "start", let ackID = store.localControlRequestID {
                store.companionAckRequestID = ackID
                store.updateCompanionHeartbeat(state: "recording", macReachable: true, modelName: "Parakeet Ultra")
                SharedDarwinBridge.post(.companionStateChanged)
            }
        }
        defer { _ = companionAckObserver }

        controller.toggleDictation()
        for _ in 0..<20 {
            if case .recording = controller.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let startElapsedMs = (CFAbsoluteTimeGetCurrent() - startAt) * 1000.0

        XCTAssertLessThan(startElapsedMs, 150.0)
        guard case .recording(let reqID) = controller.state else {
            return XCTFail("Esperado .recording confirmado via ACK local, atual: \(controller.state)")
        }
        XCTAssertEqual(store.localControlAction, "start")
        XCTAssertEqual(store.localControlRequestID, reqID)

        store.livePreviewRequestID = reqID
        store.livePreviewText = "Falando sem delay"
        SharedDarwinBridge.post(.previewUpdated)
        try await Task.sleep(for: .milliseconds(80))

        XCTAssertEqual(controller.livePreviewText, "Falando sem delay")
        XCTAssertEqual(buffer, "")

        let cancelAt = CFAbsoluteTimeGetCurrent()
        controller.cancelDictation()
        let cancelElapsedMs = (CFAbsoluteTimeGetCurrent() - cancelAt) * 1000.0

        // Permite jitter de agendamento no iOS Simulator de CI (visto até ~778 ms),
        // mantendo a garantia de não aguardar o RTT 5G simulado de 1200 ms.
        XCTAssertLessThan(cancelElapsedMs, 1000.0)
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(store.localControlAction, "cancel")
        let remoteActions = await client.state.actions()
        XCTAssertTrue(remoteActions.isEmpty)
    }

    func testStopAndInsertCompletesWithoutExtraNetworkRTTUnder1200ms5GDelay() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://vps.zspeak.app", token: "tok-5g"))
        store.micActivationMode = .alwaysReady
        store.updateCompanionHeartbeat(state: "ready", macReachable: true, modelName: "Parakeet Ultra")

        let client = MockRemoteClient()
        await client.state.setSimulatedDelayMs(1200)
        await client.state.setResult(
            RemoteResultResponse(
                ok: true,
                ready: false,
                requestId: nil,
                text: nil,
                durationSeconds: nil,
                processingMs: nil,
                sequence: 0,
                error: nil
            )
        )

        var buffer = ""
        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { buffer.append($0) },
            onOpenURL: { _ in },
            contextBeforeCursor: { buffer }
        )

        let companionAckObserver = SharedDarwinObserver(events: [.localCommand]) { _ in
            if store.localControlAction == "start", let ackID = store.localControlRequestID {
                store.companionAckRequestID = ackID
                store.updateCompanionHeartbeat(state: "recording", macReachable: true, modelName: "Parakeet Ultra")
                SharedDarwinBridge.post(.companionStateChanged)
            }
        }
        defer { _ = companionAckObserver }

        controller.toggleDictation()
        for _ in 0..<20 {
            if case .recording = controller.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .recording(let reqID) = controller.state else {
            return XCTFail("Esperado .recording, atual: \(controller.state)")
        }

        let stopAt = CFAbsoluteTimeGetCurrent()
        controller.stopAndInsert()
        guard case .transcribing(let transReq) = controller.state, transReq == reqID else {
            return XCTFail("Esperado .transcribing, atual: \(controller.state)")
        }
        XCTAssertEqual(store.localControlAction, "stop")

        try await Task.sleep(for: .milliseconds(25))
        store.completedResultRequestID = reqID
        store.completedResultText = "Texto via IPC local"
        store.completedResultLatencyMs = 85
        store.lastSequence = 19
        SharedDarwinBridge.post(.resultReady)

        for _ in 0..<10 {
            if controller.state == .idle { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let totalElapsedMs = (CFAbsoluteTimeGetCurrent() - stopAt) * 1000.0

        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(buffer, "Texto via IPC local")
        XCTAssertLessThan(totalElapsedMs, 450.0)
    }

    func testExpiredPendingRequestDoesNotAutoStartRecordingOnAppear() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://vps.zspeak.app", token: "tok-5g"))
        store.micActivationMode = .alwaysReady
        store.autoRecordOnOpen = false
        store.pendingRequestID = "req-expired"
        store.setPendingRequestTimestamp(CFAbsoluteTimeGetCurrent() - 200)

        let client = MockRemoteClient()
        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { _ in },
            onOpenURL: { _ in }
        )

        controller.onAppear()
        try await Task.sleep(for: .milliseconds(60))

        XCTAssertEqual(controller.state, .idle)
        XCTAssertNil(store.pendingRequestID)
    }

    func testStartDictationNeverEntersFakeRecordingWhenSuspendedCompanionFailsToAck() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://vps.zspeak.app", token: "tok-5g"))
        store.micActivationMode = .alwaysReady
        // Heartbeat recente de 1s atrás, porém companheiro foi suspenso e não confirma ACK.
        store.updateCompanionHeartbeat(
            state: "ready",
            macReachable: true,
            modelName: "Parakeet Ultra",
            now: CFAbsoluteTimeGetCurrent() - 1.0
        )

        let client = MockRemoteClient()
        await client.state.setCommandResponse(
            action: "start",
            response: RemoteCommandResponse(ok: false, state: "offline", reason: "companion_offline", requestId: "req")
        )

        var openedURLs: [URL] = []
        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { _ in },
            onOpenURL: { openedURLs.append($0) }
        )

        controller.toggleDictation()
        guard case .recording = controller.state else {
            return XCTFail("Esperado abertura otimista em .recording, atual: \(controller.state)")
        }

        for _ in 0..<95 {
            if case .waitingReturn = controller.state { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        guard case .waitingReturn(let fallbackReqID) = controller.state else {
            return XCTFail("Não deveria ficar preso em gravação falsa nem exigir 2º toque com .error; esperado .waitingReturn abrindo zspeak://record, atual: \(controller.state)")
        }
        XCTAssertFalse(controller.isCompanionConnected)
        XCTAssertEqual(openedURLs.count, 1)
        XCTAssertEqual(openedURLs.first?.scheme, "zspeak")
        XCTAssertEqual(openedURLs.first?.host, "record")
        XCTAssertEqual(store.pendingRequestID, fallbackReqID)
        XCTAssertNil(store.localControlAction)
    }

    func testKeyboardStartsLocalRecordingInstantlyEvenWhenMacIsOfflineAndAutoSyncsWhenServerRecovers() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://vps.zspeak.app", token: "tok-5g"))
        store.micActivationMode = .alwaysReady
        store.autoRecordOnOpen = false
        // Companheiro local ativo, porém Mac temporariamente inacessível (5G offline/oscilando).
        store.updateCompanionHeartbeat(state: "ready", macReachable: false, modelName: "Parakeet Ultra")

        let client = MockRemoteClient()
        await client.state.setPingError(ZSpeakAPIError.networkError("offline"))
        await client.state.setSimulatedDelayMs(50)
        await client.state.setResult(
            RemoteResultResponse(
                ok: true,
                ready: false,
                requestId: nil,
                text: nil,
                durationSeconds: nil,
                processingMs: nil,
                sequence: 0,
                error: nil
            )
        )

        var buffer = ""
        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { buffer.append($0) },
            onOpenURL: { _ in },
            contextBeforeCursor: { buffer }
        )

        controller.onAppear()
        try await waitUntil("falha de rede do servidor confirmada mantendo companion pronto") {
            !controller.isMacReachable && controller.hasConfirmedMacOffline
        }
        // Mesmo com falha de ping no servidor, o ponto continua pronto/verde localmente e marca falha de rede do servidor.
        XCTAssertTrue(controller.isCompanionConnected)
        XCTAssertFalse(controller.isMacReachable)
        XCTAssertTrue(controller.hasConfirmedMacOffline)

        let companionAckObserver = SharedDarwinObserver(events: [.localCommand]) { _ in
            if store.localControlAction == "start", let ackID = store.localControlRequestID {
                store.companionAckRequestID = ackID
                store.updateCompanionHeartbeat(state: "recording", macReachable: false, modelName: "Parakeet Ultra")
                SharedDarwinBridge.post(.companionStateChanged)
            }
        }
        defer { _ = companionAckObserver }

        let startAt = CFAbsoluteTimeGetCurrent()
        controller.toggleDictation()
        let startMs = (CFAbsoluteTimeGetCurrent() - startAt) * 1000.0
        XCTAssertLessThan(startMs, 40.0)
        guard case .recording(let reqID) = controller.state else {
            return XCTFail("Gravação local deve iniciar imediatamente sem esperar servidor, atual: \(controller.state)")
        }

        try await Task.sleep(for: .milliseconds(40))
        controller.stopAndInsert()
        guard case .transcribing(let transID) = controller.state, transID == reqID else {
            return XCTFail("Esperado .transcribing após parar com Mac reconectando, atual: \(controller.state)")
        }
        // Simula app tentando enviar assim que o servidor reconecta.
        store.updateCompanionHeartbeat(state: "transcribing", macReachable: false, modelName: "Parakeet Ultra")
        try await Task.sleep(for: .milliseconds(80))
        guard case .transcribing = controller.state else {
            return XCTFail("Teclado não pode abortar com erro enquanto companheiro está em retry")
        }

        store.markMacReachable()
        store.completedResultRequestID = reqID
        store.completedResultText = "Gravado offline e enviado ao conectar"
        store.completedResultLatencyMs = 95
        store.lastSequence = 25
        store.updateCompanionHeartbeat(state: "ready", macReachable: true, modelName: "Parakeet Ultra")
        SharedDarwinBridge.post(.resultReady)

        try await waitUntil("resultado offline entregue após reconexão") {
            controller.state == .idle && buffer == "Gravado offline e enviado ao conectar"
        }
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(buffer, "Gravado offline e enviado ao conectar")
    }

    func testPhantomMacCompanionConnectedNeverCausesFakeRecordingWhenAppGroupShowsOffline() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://vps.zspeak.app", token: "tok-5g"))
        store.micActivationMode = .alwaysReady
        // Bridge local existe e indica explicitamente que o app foi encerrado ("offline").
        store.updateCompanionHeartbeat(state: "offline", macReachable: true, modelName: "Parakeet Ultra")

        let client = MockRemoteClient()
        // Mac ainda reporta companionConnected = true (janela fantasma antiga de 35s).
        await client.state.setPing(
            RemotePingResponse(
                ok: true,
                app: "zspeak",
                version: "1.0.75",
                modelName: "Parakeet Ultra",
                modelReady: true,
                companionConnected: true,
                companionState: "ready",
                latestSequence: 30
            )
        )

        var openedURLs: [URL] = []
        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { _ in },
            onOpenURL: { openedURLs.append($0) }
        )

        controller.onAppear()
        try await Task.sleep(for: .milliseconds(60))

        XCTAssertFalse(controller.isCompanionConnected)

        controller.toggleDictation()
        for _ in 0..<45 {
            if case .waitingReturn = controller.state { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        guard case .waitingReturn(let reqID) = controller.state else {
            return XCTFail("Sem microfone vivo local, deve abrir zspeak://record no mesmo 1º toque sem entrar em .recording falso; atual: \(controller.state)")
        }
        XCTAssertEqual(openedURLs.count, 1)
        XCTAssertEqual(openedURLs.first?.host, "record")
        XCTAssertEqual(store.pendingRequestID, reqID)
        let actions = await client.state.actions()
        XCTAssertTrue(actions.isEmpty)
    }

    func testOnClickModeNeverTrustsPhantomMacConnectedState() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://vps.zspeak.app", token: "tok-5g"))
        store.micActivationMode = .onClick

        let client = MockRemoteClient()
        await client.state.setPing(
            RemotePingResponse(
                ok: true,
                app: "zspeak",
                version: "1.0.75",
                modelName: "Parakeet Ultra",
                modelReady: true,
                companionConnected: true,
                companionState: "ready",
                latestSequence: 30
            )
        )

        var openedURLs: [URL] = []
        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { _ in },
            onOpenURL: { openedURLs.append($0) }
        )

        controller.onAppear()
        try await Task.sleep(for: .milliseconds(60))

        XCTAssertFalse(controller.isCompanionConnected)

        controller.toggleDictation()
        guard case .waitingReturn = controller.state else {
            return XCTFail("Em modo onClick nunca deve confiar no ping fantasma; atual: \(controller.state)")
        }
        XCTAssertEqual(openedURLs.first?.host, "record")
    }

    func testKeyboardSendsLocalPingOnAppearToWakeCoalescedHeartbeat() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://vps.zspeak.app", token: "tok-5g"))
        store.micActivationMode = .alwaysReady
        store.autoRecordOnOpen = false
        // Simula heartbeat que passou da janela (15s atrás) porque iOS coalesceu o timer.
        store.updateCompanionHeartbeat(
            state: "ready",
            macReachable: true,
            modelName: "Parakeet Ultra",
            now: CFAbsoluteTimeGetCurrent() - 15.0
        )

        var receivedPing = false
        let companionObserver = SharedDarwinObserver(events: [.localCommand]) { _ in
            if store.localControlAction == "ping" {
                receivedPing = true
                store.clearLocalControl()
                store.updateCompanionHeartbeat(state: "ready", macReachable: true, modelName: "Parakeet Ultra")
                SharedDarwinBridge.post(.companionStateChanged)
            }
        }
        defer { _ = companionObserver }

        let client = MockRemoteClient()
        await client.state.setSimulatedDelayMs(800)
        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { _ in },
            onOpenURL: { _ in }
        )

        controller.onAppear()
        try await Task.sleep(for: .milliseconds(60))

        XCTAssertTrue(receivedPing)
        XCTAssertTrue(controller.isCompanionConnected)
        XCTAssertTrue(controller.isMacReachable)
        XCTAssertFalse(controller.hasConfirmedMacOffline)
    }

    func testKeyboardAutoRecordsImmediatelyOnOpenWithoutWaitingFor5G() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://vps.zspeak.app", token: "tok-5g"))
        store.micActivationMode = .alwaysReady
        XCTAssertFalse(store.autoRecordOnOpen)
        store.autoRecordOnOpen = true
        store.updateCompanionHeartbeat(state: "ready", macReachable: false, modelName: "Parakeet Ultra")

        let companionAckObserver = SharedDarwinObserver(events: [.localCommand]) { _ in
            if store.localControlAction == "start", let ackID = store.localControlRequestID {
                store.companionAckRequestID = ackID
                store.updateCompanionHeartbeat(state: "recording", macReachable: false, modelName: "Parakeet Ultra")
                SharedDarwinBridge.post(.companionStateChanged)
            }
        }
        defer { _ = companionAckObserver }

        let client = MockRemoteClient()
        await client.state.setSimulatedDelayMs(1200)
        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { _ in },
            onOpenURL: { _ in }
        )

        let started = CFAbsoluteTimeGetCurrent()
        controller.onAppear()
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - started) * 1000.0

        XCTAssertLessThan(elapsedMs, 40.0)
        guard case .recording = controller.state else {
            return XCTFail("Ao abrir o teclado com microfone pronto, deve iniciar gravação imediatamente em 0 ms sem esperar servidor; atual: \(controller.state)")
        }
    }

    func testKeyboardDoesNotAutoRecordByDefaultOnOpen() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://vps.zspeak.app", token: "tok-manual"))
        store.micActivationMode = .alwaysReady
        XCTAssertFalse(store.autoRecordOnOpen)
        store.updateCompanionHeartbeat(state: "ready", macReachable: true, modelName: "Parakeet Ultra")

        let client = MockRemoteClient()
        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { _ in },
            onOpenURL: { _ in }
        )

        controller.onAppear()
        XCTAssertEqual(controller.state, .idle)
        XCTAssertNil(store.localControlAction)

        controller.toggleDictation()
        guard case .recording = controller.state else {
            return XCTFail("Ao tocar em Falar manualmente, deve iniciar gravação; atual: \(controller.state)")
        }
    }

    func testKeyboardAutoRecordsImmediatelyWhenLocalPingWakesCoalescedCompanion() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://vps.zspeak.app", token: "tok-5g"))
        store.micActivationMode = .alwaysReady
        store.autoRecordOnOpen = true
        // Heartbeat coalescido (15s atrás)
        store.updateCompanionHeartbeat(
            state: "ready",
            macReachable: true,
            modelName: "Parakeet Ultra",
            now: CFAbsoluteTimeGetCurrent() - 15.0
        )

        let companionObserver = SharedDarwinObserver(events: [.localCommand]) { _ in
            switch store.localControlAction {
            case "ping":
                store.clearLocalControl()
                store.updateCompanionHeartbeat(state: "ready", macReachable: true, modelName: "Parakeet Ultra")
                SharedDarwinBridge.post(.companionStateChanged)
            case "start":
                if let ackID = store.localControlRequestID {
                    store.companionAckRequestID = ackID
                    store.updateCompanionHeartbeat(state: "recording", macReachable: true, modelName: "Parakeet Ultra")
                    SharedDarwinBridge.post(.companionStateChanged)
                }
            default:
                break
            }
        }
        defer { _ = companionObserver }

        let client = MockRemoteClient()
        await client.state.setSimulatedDelayMs(1200)
        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { _ in },
            onOpenURL: { _ in }
        )

        controller.onAppear()
        for _ in 0..<20 {
            if case .recording = controller.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        guard case .recording = controller.state else {
            return XCTFail("Ao acordar via ping local com autoRecordOnOpen ligado, deve iniciar gravação em < 120 ms sem esperar ping 5G; atual: \(controller.state)")
        }
    }

    func testKeyboardToggleMicSessionDeactivatesLocallyWithoutOpeningApp() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://vps.zspeak.app", token: "tok-5g"))
        store.micActivationMode = .alwaysReady
        store.autoRecordOnOpen = false
        store.updateCompanionHeartbeat(state: "ready", macReachable: true, modelName: "Parakeet Ultra")

        let client = MockRemoteClient()
        var openedURLs: [URL] = []
        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { _ in },
            onOpenURL: { openedURLs.append($0) }
        )

        XCTAssertTrue(controller.isCompanionConnected)
        controller.toggleMicSession()

        XCTAssertFalse(controller.isCompanionConnected)
        XCTAssertTrue(store.micSessionExplicitlyDisabled)
        XCTAssertEqual(store.localControlAction, "deactivate")
        XCTAssertTrue(openedURLs.isEmpty)
        XCTAssertEqual(controller.state, .idle)
    }

    func testKeyboardToggleMicSessionReactivatesLocallyWhenCompanionIsStillResident() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://vps.zspeak.app", token: "tok-5g"))
        store.micActivationMode = .alwaysReady
        store.autoRecordOnOpen = false
        store.micSessionExplicitlyDisabled = true
        store.updateCompanionHeartbeat(state: "offline", macReachable: true, modelName: "Parakeet Ultra")

        let companionObserver = SharedDarwinObserver(events: [.localCommand]) { _ in
            if store.localControlAction == "activate" {
                store.clearLocalControl()
                store.micSessionExplicitlyDisabled = false
                store.updateCompanionHeartbeat(state: "ready", macReachable: true, modelName: "Parakeet Ultra")
                SharedDarwinBridge.post(.companionStateChanged)
            }
        }
        defer { _ = companionObserver }

        let client = MockRemoteClient()
        var openedURLs: [URL] = []
        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { _ in },
            onOpenURL: { openedURLs.append($0) }
        )

        XCTAssertFalse(controller.isCompanionConnected)
        controller.toggleMicSession()

        for _ in 0..<20 {
            if controller.isCompanionConnected && !controller.isActivatingMic { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertTrue(controller.isCompanionConnected)
        XCTAssertFalse(controller.isActivatingMic)
        XCTAssertFalse(store.micSessionExplicitlyDisabled)
        XCTAssertTrue(openedURLs.isEmpty)
    }

    func testKeyboardNeverSwitchesScreensWhenCompanionIsSuspended() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://vps.zspeak.app", token: "tok-5g"))
        store.micActivationMode = .alwaysReady
        store.autoRecordOnOpen = false
        store.updateCompanionHeartbeat(state: "offline", macReachable: true, modelName: "Parakeet Ultra")

        let client = MockRemoteClient()
        var openedURLs: [URL] = []
        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { _ in },
            onOpenURL: { openedURLs.append($0) }
        )

        controller.toggleMicSession()
        XCTAssertTrue(controller.isActivatingMic)
        for _ in 0..<60 {
            if !controller.isActivatingMic { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertFalse(controller.isActivatingMic)
        XCTAssertFalse(controller.isCompanionConnected)
        XCTAssertTrue(openedURLs.isEmpty)
        guard case .error = controller.state else {
            return XCTFail("Sem troca de tela, deveria exibir orientação no teclado; atual: \(controller.state)")
        }
    }

    func testTappingSpeakAutoActivatesMicInPlaceWithoutLeavingKeyboard() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://vps.zspeak.app", token: "tok-5g"))
        store.micActivationMode = .alwaysReady
        store.autoRecordOnOpen = false
        store.micSessionExplicitlyDisabled = true
        store.updateCompanionHeartbeat(state: "offline", macReachable: true, modelName: "Parakeet Ultra")

        let companionObserver = SharedDarwinObserver(events: [.localCommand]) { _ in
            if store.localControlAction == "start", let ackID = store.localControlRequestID {
                store.clearLocalControl()
                store.micSessionExplicitlyDisabled = false
                store.companionAckRequestID = ackID
                store.updateCompanionHeartbeat(state: "recording", macReachable: true, modelName: "Parakeet Ultra")
                SharedDarwinBridge.post(.companionStateChanged)
            }
        }
        defer { _ = companionObserver }

        let client = MockRemoteClient()
        var openedURLs: [URL] = []
        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { _ in },
            onOpenURL: { openedURLs.append($0) }
        )

        XCTAssertFalse(controller.isCompanionConnected)
        controller.toggleDictation()
        for _ in 0..<40 {
            if case .recording = controller.state, controller.isCompanionConnected { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        XCTAssertFalse(store.micSessionExplicitlyDisabled)
        XCTAssertTrue(controller.isCompanionConnected)
        XCTAssertTrue(openedURLs.isEmpty)
        guard case .recording = controller.state else {
            return XCTFail("Tocar em Falar deve ativar e gravar direto no teclado; atual: \(controller.state)")
        }
    }

    func testStartDictationToleratesSlowBackgroundWakeupOver500msWithoutFalselyMarkingOffline() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://vps.zspeak.app", token: "tok-5g"))
        store.micActivationMode = .alwaysReady
        store.autoRecordOnOpen = false
        store.updateCompanionHeartbeat(state: "ready", macReachable: true, modelName: "Parakeet Ultra")

        var ackSent = false
        let companionAckObserver = SharedDarwinObserver(events: [.localCommand]) { _ in
            if store.localControlAction == "start", let ackID = store.localControlRequestID {
                Task { @MainActor in
                    // Latência simulada real (> 500ms) exigida pelo contrato do teste.
                    try? await Task.sleep(for: .milliseconds(600))
                    store.companionAckRequestID = ackID
                    store.updateCompanionHeartbeat(state: "recording", macReachable: true, modelName: "Parakeet Ultra")
                    SharedDarwinBridge.post(.companionStateChanged)
                    ackSent = true
                }
            }
        }
        defer { _ = companionAckObserver }

        let client = MockRemoteClient()
        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { _ in },
            onOpenURL: { _ in }
        )

        controller.toggleDictation()
        try await waitUntil(timeoutMs: 2_000, "ACK lento de 600ms recebido") {
            ackSent
        }
        await Task.yield()

        guard case .recording = controller.state else {
            return XCTFail("ACK em 600 ms deveria manter .recording sem falso erro; atual: \(controller.state)")
        }
        XCTAssertTrue(controller.isCompanionConnected)
        XCTAssertNotEqual(store.companionState, "offline")
    }

    func testCompanionHeartbeatSurvivesBriefTimerCoalescingUpTo10Seconds() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        let now = CFAbsoluteTimeGetCurrent()
        store.updateCompanionHeartbeat(state: "ready", macReachable: true, modelName: "Parakeet Ultra", now: now)

        XCTAssertTrue(store.isCompanionLocallyAlive(now: now + 9.0))
        XCTAssertFalse(store.isCompanionLocallyAlive(now: now + 13.0))

        store.updateCompanionHeartbeat(state: "offline", macReachable: true, modelName: "Parakeet Ultra", now: now + 13.0)
        XCTAssertFalse(store.isCompanionLocallyAlive(now: now + 13.0))
    }

    func testAudioLevelUserDefaultsFallbackPublishesAndExpires() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        let now = CFAbsoluteTimeGetCurrent()
        store.publishAudioLevel(0.62, now: now)
        XCTAssertEqual(store.readRecentAudioLevel(maxAge: 0.45, now: now + 0.1), 0.62, accuracy: 0.001)
        XCTAssertEqual(store.readRecentAudioLevel(maxAge: 0.45, now: now + 0.6), 0.0, accuracy: 0.001)

        store.publishAudioLevel(0, now: now + 0.65)
        XCTAssertEqual(store.readRecentAudioLevel(maxAge: 0.45, now: now + 0.65), 0.0, accuracy: 0.001)
    }
}

final class BackgroundAudioDSPTests: XCTestCase {
    @MainActor
    func testSilentRenderBlockExecutesSafelyOffMainThread() {
        let renderBlock = BackgroundAudioDSP.makeSilentRenderBlock()
        final class RenderResult: @unchecked Sendable {
            var status: OSStatus = -1
            var isSilent = false
        }
        let result = RenderResult()
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let byteCount = 256
            let ptr = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
            defer { ptr.deallocate() }
            memset(ptr, 0xFF, byteCount)

            var audioBufferList = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: UInt32(byteCount),
                    mData: ptr
                )
            )
            var timestamp = AudioTimeStamp()
            result.status = withUnsafeMutablePointer(to: &audioBufferList) { listPtr in
                var isSilence = ObjCBool(false)
                return renderBlock(&isSilence, &timestamp, 64, listPtr)
            }
            let samples = UnsafeBufferPointer(start: ptr.assumingMemoryBound(to: Float.self), count: byteCount / MemoryLayout<Float>.size)
            let allSubAudible = samples.allSatisfy { abs($0) <= 1e-4 }
            let allNonZero = samples.allSatisfy { $0 != 0 }
            let isInBandQuarterRate = samples.count >= 4
                && samples[0] == samples[1]
                && samples[2] == -samples[0]
                && samples[3] == -samples[0]
            let dcSum = samples.reduce(Float(0), +)
            let meanSquare = samples.reduce(Float(0)) { $0 + ($1 * $1) } / Float(max(1, samples.count))
            let rms = sqrt(meanSquare)
            result.isSilent = allSubAudible && allNonZero && isInBandQuarterRate && abs(dcSum) < 1e-6 && rms >= 5e-5
            group.leave()
        }

        XCTAssertEqual(group.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(result.status, noErr)
        XCTAssertTrue(result.isSilent)
    }

    @MainActor
    func testInputTapBlockAppendsSamplesOffMainThread() {
        let accumulator = SampleAccumulator()
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        accumulator.prepare(inputFormat: format)
        accumulator.beginCapture()

        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480)!
        buffer.frameLength = 480
        if let channel = buffer.floatChannelData?[0] {
            for i in 0..<480 {
                channel[i] = 0.25
            }
        }

        let tapBlock = BackgroundAudioDSP.makeInputTapBlock(accumulator: accumulator)
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            tapBlock(buffer, AVAudioTime(hostTime: 0))
            group.leave()
        }

        XCTAssertEqual(group.wait(timeout: .now() + 2), .success)
        let captured = accumulator.finishCapture()
        XCTAssertFalse(captured.isEmpty)
    }

    @MainActor
    func testSampleAccumulatorFallsBackToResamplerOnFormatMismatch() {
        let accumulator = SampleAccumulator()
        let initialFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        accumulator.prepare(inputFormat: initialFormat)
        accumulator.beginCapture()

        let changedFormat = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: changedFormat, frameCapacity: 441)!
        buffer.frameLength = 441
        if let channel = buffer.floatChannelData?[0] {
            for i in 0..<441 {
                channel[i] = 0.3
            }
        }

        accumulator.append(buffer: buffer)
        let captured = accumulator.finishCapture()
        XCTAssertFalse(captured.isEmpty)
    }

    @MainActor
    func testBackgroundAudioRecorderIgnoresCategoryChangeOnMinimize() {
        XCTAssertFalse(BackgroundAudioRecorder.shouldReconfigure(forRouteChangeReason: .categoryChange))
        XCTAssertFalse(BackgroundAudioRecorder.shouldReconfigure(forRouteChangeReason: .override))
        XCTAssertFalse(BackgroundAudioRecorder.shouldReconfigure(forRouteChangeReason: nil))
        XCTAssertTrue(BackgroundAudioRecorder.shouldReconfigure(forRouteChangeReason: .newDeviceAvailable))
        XCTAssertTrue(BackgroundAudioRecorder.shouldReconfigure(forRouteChangeReason: .oldDeviceUnavailable))
    }

    @MainActor
    func testBackgroundAudioRecorderAlwaysMixesWithExternalAudio() {
        let standbyOpts = BackgroundAudioRecorder.standbyCategoryOptions
        XCTAssertTrue(standbyOpts.contains(.mixWithOthers))
        XCTAssertTrue(standbyOpts.contains(.defaultToSpeaker))
        XCTAssertTrue(standbyOpts.contains(.allowBluetoothA2DP))
        XCTAssertFalse(standbyOpts.contains(.allowBluetoothHFP))

        let recOpts = BackgroundAudioRecorder.recordingCategoryOptions
        XCTAssertTrue(recOpts.contains(.mixWithOthers))
        XCTAssertTrue(recOpts.contains(.defaultToSpeaker))
        XCTAssertTrue(recOpts.contains(.allowBluetoothHFP))
        XCTAssertTrue(recOpts.contains(.allowBluetoothA2DP))

        XCTAssertGreaterThan(
            BackgroundAudioRecorder.standbyIOBufferDurationSeconds,
            BackgroundAudioRecorder.recordingIOBufferDurationSeconds
        )
        XCTAssertGreaterThanOrEqual(BackgroundAudioRecorder.recoveryBackoffDelaysMs.count, 3)
    }
}

final class SharedAudioAndRetryTests: XCTestCase {
    func testSharedAudioLevelChannelPublishesOffMainThreadExpiresAndResets() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-lvl-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let channel = SharedAudioLevelChannel(fileURL: dir.appendingPathComponent("level.bin"))
        let baseTime: TimeInterval = 1_000.0
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            channel.publish(level: 0.72, now: baseTime)
            group.leave()
        }
        XCTAssertEqual(group.wait(timeout: .now() + 2), .success)

        XCTAssertEqual(channel.readLevel(maxAge: 0.35, now: baseTime + 0.1), 0.72, accuracy: 0.001)
        // Amostra expirada deve retornar silêncio
        XCTAssertEqual(channel.readLevel(maxAge: 0.35, now: baseTime + 0.5), 0, accuracy: 0.001)

        channel.reset()
        XCTAssertEqual(channel.readLevel(maxAge: 0.35, now: baseTime + 0.01), 0, accuracy: 0.001)
    }

    func testVoiceRibbonDynamicsSilenceFlatAndSpeechResponsive() {
        let lowNoise = VoiceRibbonDynamics.nextSmoothedLevel(rawLevel: 0.08, previous: 0)
        XCTAssertEqual(lowNoise, 0, accuracy: 0.001)

        let speechRise = VoiceRibbonDynamics.nextSmoothedLevel(rawLevel: 0.55, previous: 0)
        XCTAssertGreaterThan(speechRise, 0.18)
        XCTAssertLessThan(speechRise, 0.45)

        let speechDecay = VoiceRibbonDynamics.nextSmoothedLevel(rawLevel: 0, previous: speechRise)
        XCTAssertGreaterThan(speechDecay, 0.10)
        XCTAssertLessThan(speechDecay, speechRise)

        XCTAssertEqual(VoiceRibbonDynamics.edgeEnvelope(0), 0, accuracy: 0.001)
        XCTAssertEqual(VoiceRibbonDynamics.edgeEnvelope(0.5), 1, accuracy: 0.001)
        XCTAssertEqual(VoiceRibbonDynamics.edgeEnvelope(1), 0, accuracy: 0.001)
    }

    func testVoiceEqualizerLayoutProducesVisibleRestingDotsAndTallerSpeechBars() {
        let silentProfile = Array(repeating: Float(0), count: VoiceEqualizerLayout.defaultBarCount)
        let resting = VoiceEqualizerLayout.bars(
            in: CGSize(width: 240, height: 28),
            profile: silentProfile
        )
        XCTAssertEqual(resting.count, VoiceEqualizerLayout.defaultBarCount)
        XCTAssertEqual(Double(resting[0].frame.height), 3.0, accuracy: 0.01)
        XCTAssertGreaterThan(resting[0].opacity, 0.40)

        let speechProfile = Array(repeating: Float(0.85), count: VoiceEqualizerLayout.defaultBarCount)
        let active = VoiceEqualizerLayout.bars(
            in: CGSize(width: 240, height: 28),
            profile: speechProfile
        )
        XCTAssertEqual(active.count, VoiceEqualizerLayout.defaultBarCount)
        XCTAssertGreaterThan(active[VoiceEqualizerLayout.defaultBarCount / 2].frame.height, 10.0)
        XCTAssertGreaterThan(active[VoiceEqualizerLayout.defaultBarCount / 2].opacity, 0.70)
    }

    func testPendingAudioRetryStoreSavesLoadsAndClearsAtomically() {
        let suite = "zspeak.ios.tests.retry.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-retry-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let configStore = PairingConfigStore(userDefaults: defaults)
        let retryStore = PendingAudioRetryStore(directory: dir, configStore: configStore)
        XCTAssertFalse(retryStore.hasPendingAudio)

        let audio = Data([0x01, 0x00, 0x02, 0x00, 0x03, 0x00])
        retryStore.save(pcmData: audio, requestId: "req-retry-1", durationSeconds: 58.2, errorMessage: "Timeout VPS")
        XCTAssertTrue(retryStore.hasPendingAudio)
        XCTAssertEqual(retryStore.load(), audio)
        XCTAssertEqual(retryStore.metadata?.requestId, "req-retry-1")
        XCTAssertEqual(retryStore.metadata?.durationSeconds ?? 0, 58.2, accuracy: 0.01)
        XCTAssertEqual(retryStore.metadata?.errorMessage, "Timeout VPS")

        retryStore.clear()
        XCTAssertFalse(retryStore.hasPendingAudio)
        XCTAssertNil(retryStore.load())
        XCTAssertNil(retryStore.metadata)
    }

    @MainActor
    func testMicActivationModeOnClickOpensCompanionImmediatelyAndInsertsCompletedResultFromAppGroup() async throws {
        let suite = "zspeak.ios.tests.onclick.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-onclick-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://zspeak.example.com", token: "tok"))
        XCTAssertEqual(store.micActivationMode, .alwaysReady)
        store.micActivationMode = .onClick
        XCTAssertEqual(store.micActivationMode, .onClick)

        let retryStore = PendingAudioRetryStore(directory: dir, configStore: store)
        let client = MockRemoteClient()
        var openedURLs: [URL] = []
        var buffer = ""

        let controller = KeyboardSessionController(
            store: store,
            retryStore: retryStore,
            client: client,
            onInsertText: { buffer.append($0) },
            onOpenURL: { openedURLs.append($0) },
            contextBeforeCursor: { buffer }
        )

        // Com micActivationMode == .onClick e app ocioso, deve abrir o app direto sem esperar comando start.
        controller.toggleDictation()
        guard case .waitingReturn(let reqID) = controller.state else {
            return XCTFail("Esperado .waitingReturn imediato em .onClick, atual: \(controller.state)")
        }
        XCTAssertEqual(openedURLs.first?.host, "record")
        let actions = await client.state.actions()
        XCTAssertTrue(actions.isEmpty)

        // App companheiro grava o resultado finalizado no App Group antes de voltar ao app anterior.
        store.completedResultRequestID = reqID
        store.completedResultText = "Texto gravado sob demanda"
        store.completedResultLatencyMs = 88

        controller.onAppear()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(buffer, "Texto gravado sob demanda")
        XCTAssertEqual(controller.lastLatencyMs, 88)
        XCTAssertNil(store.pendingRequestID)
    }

    @MainActor
    func testOnClickModeInsertsCompletedResultEvenAfterLongSpeechOver30Seconds() async throws {
        let suite = "zspeak.ios.tests.onclicklong.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-onclicklong-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://zspeak.example.com", token: "tok"))
        store.micActivationMode = .onClick
        let reqID = "req-long-75s"
        store.pendingRequestID = reqID
        store.setPendingRequestTimestamp(CFAbsoluteTimeGetCurrent() - 75)
        store.completedResultRequestID = reqID
        store.completedResultText = "Fala longa de setenta segundos preservada"
        store.completedResultLatencyMs = 210

        let client = MockRemoteClient()
        let retryStore = PendingAudioRetryStore(directory: dir, configStore: store)
        var buffer = ""

        let controller = KeyboardSessionController(
            store: store,
            retryStore: retryStore,
            client: client,
            onInsertText: { buffer.append($0) },
            onOpenURL: { _ in },
            contextBeforeCursor: { buffer }
        )

        controller.onAppear()
        try await Task.sleep(for: .milliseconds(60))

        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(buffer, "Fala longa de setenta segundos preservada")
        XCTAssertEqual(controller.lastLatencyMs, 210)
        XCTAssertNil(store.pendingRequestID)
    }

    @MainActor
    func testOnClickModeRecoverPendingRequestWaitsWhenCompanionIsStillTranscribing() async throws {
        let suite = "zspeak.ios.tests.onclickwait.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-onclickwait-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://zspeak.example.com", token: "tok"))
        store.micActivationMode = .onClick
        let reqID = "req-transcribing-5g"
        store.pendingRequestID = reqID
        store.updateCompanionHeartbeat(state: "transcribing", macReachable: true, modelName: "Parakeet Ultra")

        let client = MockRemoteClient()
        await client.state.setSimulatedDelayMs(50)
        await client.state.setResult(
            RemoteResultResponse(
                ok: true,
                ready: false,
                requestId: reqID,
                text: nil,
                durationSeconds: nil,
                processingMs: nil,
                sequence: 0,
                error: nil
            )
        )

        let retryStore = PendingAudioRetryStore(directory: dir, configStore: store)
        var buffer = ""

        let controller = KeyboardSessionController(
            store: store,
            retryStore: retryStore,
            client: client,
            onInsertText: { buffer.append($0) },
            onOpenURL: { _ in },
            contextBeforeCursor: { buffer }
        )

        controller.onAppear()
        try await Task.sleep(for: .milliseconds(30))
        guard case .transcribing(let activeReq) = controller.state, activeReq == reqID else {
            return XCTFail("Esperado .transcribing aguardando upload em segundo plano no onClick, atual: \(controller.state)")
        }

        store.completedResultRequestID = reqID
        store.completedResultText = "Entregue mesmo voltando antes do fim"
        store.completedResultLatencyMs = 140
        store.updateCompanionHeartbeat(state: "offline", macReachable: true, modelName: "Parakeet Ultra")
        SharedDarwinBridge.post(.resultReady)

        try await waitUntil("resultado pendente entregue no modo onClick") {
            controller.state == .idle
                && buffer == "Entregue mesmo voltando antes do fim"
                && store.pendingRequestID == nil
        }
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(buffer, "Entregue mesmo voltando antes do fim")
        XCTAssertNil(store.pendingRequestID)
    }

    @MainActor
    func testKeyboardRetriesFailedAudioDirectlyAndDeletesOnlyAfterSuccess() async throws {
        let suite = "zspeak.ios.tests.retrydirect.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-retrydirect-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://zspeak.example.com", token: "tok"))
        let retryStore = PendingAudioRetryStore(directory: dir, configStore: store)
        retryStore.save(pcmData: Data([0x01, 0x00, 0x02, 0x00]), requestId: "req-fail", durationSeconds: 14.0, errorMessage: "Sem rede")

        let client = MockRemoteClient()
        await client.state.setTranscribeError(ZSpeakAPIError.networkError("offline"))

        var buffer = ""
        let controller = KeyboardSessionController(
            store: store,
            retryStore: retryStore,
            client: client,
            onInsertText: { buffer.append($0) },
            onOpenURL: { _ in },
            contextBeforeCursor: { buffer }
        )
        XCTAssertTrue(controller.hasPendingRetryAudio)

        // 1a tentativa falha: áudio continua salvo para não perder a gravação.
        controller.retryPendingAudio()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(controller.hasPendingRetryAudio)
        XCTAssertTrue(retryStore.hasPendingAudio)
        guard case .error = controller.state else {
            return XCTFail("Esperado .error mantendo áudio pendente")
        }

        // 2a tentativa tem sucesso: texto é inserido e áudio pendente é limpo.
        await client.state.setTranscribeError(nil)
        await client.state.setTranscribeResponse(
            RemoteTranscribeResponse(
                ok: true,
                requestId: "req-fail",
                text: "Áudio recuperado com sucesso",
                durationSeconds: 14.0,
                processingMs: 64,
                sequence: 12
            )
        )
        controller.retryPendingAudio()
        try await Task.sleep(for: .milliseconds(60))

        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(buffer, "Áudio recuperado com sucesso")
        XCTAssertEqual(controller.lastLatencyMs, 64)
        XCTAssertFalse(controller.hasPendingRetryAudio)
        XCTAssertFalse(retryStore.hasPendingAudio)
    }
}

final class QWERTYKeyboardEngineTests: XCTestCase {
    func testHitTestHasZeroDeadZonesAcrossKeyGaps() {
        let size = CGSize(width: 393, height: 212)
        let keys = QWERTYLayoutEngine.keys(
            in: size,
            isSymbols: false,
            shiftState: .off,
            needsInputModeSwitchKey: true
        )
        XCTAssertFalse(keys.isEmpty)

        let row1Keys = keys.filter { $0.id.hasPrefix("r1-") }
        XCTAssertEqual(row1Keys.count, 10)
        // Ponto exatamente no vão horizontal entre 'q' e 'w'
        let gapX = (row1Keys[0].frame.maxX + row1Keys[1].frame.minX) / 2
        let gapY = row1Keys[0].frame.midY
        let resolvedHorizontal = QWERTYLayoutEngine.hitTestKey(at: CGPoint(x: gapX, y: gapY), keys: keys)
        XCTAssertNotNil(resolvedHorizontal)

        let row2Keys = keys.filter { $0.id.hasPrefix("r2-") }
        // Ponto exatamente no vão vertical entre linha 1 e linha 2
        let verticalGapY = (row1Keys[0].frame.maxY + row2Keys[0].frame.minY) / 2
        let resolvedVertical = QWERTYLayoutEngine.hitTestKey(
            at: CGPoint(x: row1Keys[2].frame.midX, y: verticalGapY),
            keys: keys
        )
        XCTAssertNotNil(resolvedVertical)
    }

    func testRolloverCommitsFirstKeyImmediatelyWhenSecondFingerPressesBeforeLift() {
        let keys = QWERTYLayoutEngine.keys(
            in: CGSize(width: 393, height: 212),
            isSymbols: false,
            shiftState: .off,
            needsInputModeSwitchKey: false
        )
        let keyV = keys.first { $0.label == "v" }!
        let keyA = keys.first { $0.label == "a" }!

        var tracker = QWERTYRolloverTracker<Int>()
        var emitted: [QWERTYKeyAction] = []

        // Polegar 1 pressiona 'v'
        emitted.append(contentsOf: tracker.beginTouch(1, key: keyV))
        XCTAssertTrue(emitted.isEmpty)

        // Polegar 2 pressiona 'a' antes do polegar 1 soltar 'v' -> 'v' precisa comitar na ordem exata
        emitted.append(contentsOf: tracker.beginTouch(2, key: keyA))
        XCTAssertEqual(emitted, [.character("v")])

        // Polegar 1 solta 'v' (já comitado) e polegar 2 solta 'a'
        if let end1 = tracker.endTouch(1) { emitted.append(end1) }
        if let end2 = tracker.endTouch(2) { emitted.append(end2) }
        XCTAssertEqual(emitted, [.character("v"), .character("a")])
    }

    func testShiftStateMachineResetsAfterLetterAndSupportsDoubleTapCapsLock() {
        var machine = QWERTYShiftStateMachine()
        XCTAssertEqual(machine.state, .off)

        XCTAssertEqual(machine.handleShiftTap(now: 1.0), .once)
        XCTAssertTrue(machine.handleCharacterCommitted(isSymbols: false))
        XCTAssertEqual(machine.state, .off)

        // Duplo toque rápido ativa Caps Lock
        XCTAssertEqual(machine.handleShiftTap(now: 2.0), .once)
        XCTAssertEqual(machine.handleShiftTap(now: 2.2), .capsLock)
        XCTAssertFalse(machine.handleCharacterCommitted(isSymbols: false))
        XCTAssertEqual(machine.state, .capsLock)

        XCTAssertEqual(machine.handleShiftTap(now: 3.0), .off)
    }

    func testNativeIOS26LayoutMatches10_9_7GridAnd4KeyBottomRow() {
        let size = CGSize(width: 393, height: 213)
        let keysNoGlobe = QWERTYLayoutEngine.keys(
            in: size,
            layer: .letters,
            shiftState: .off,
            needsInputModeSwitchKey: false
        )

        let row1 = keysNoGlobe.filter { $0.id.hasPrefix("r1-") }
        let row2 = keysNoGlobe.filter { $0.id.hasPrefix("r2-") }
        let row3Letters = keysNoGlobe.filter { $0.id.hasPrefix("r3-") && $0.style == .letter }
        let row4 = keysNoGlobe.filter { $0.id.hasPrefix("r4-") }

        XCTAssertEqual(row1.count, 10)
        XCTAssertEqual(row2.count, 9)
        XCTAssertEqual(row2.map(\.label), ["a", "s", "d", "f", "g", "h", "j", "k", "l"])
        XCTAssertEqual(row3Letters.count, 7)

        // Linha 2 tem a mesma largura de tecla que a linha 1 e fica centralizada horizontalmente
        XCTAssertEqual(row2[0].frame.width, row1[0].frame.width, accuracy: 0.5)
        let leftMargin = row2.first!.frame.minX
        let rightMargin = size.width - row2.last!.frame.maxX
        XCTAssertEqual(leftMargin, rightMargin, accuracy: 0.5)
        XCTAssertGreaterThan(leftMargin, 10)

        // Linha 4 sem globo: 123, emoji, espaço sem rótulo, return neutro
        XCTAssertEqual(row4.map(\.id), ["r4-mode", "r4-emoji", "r4-space", "r4-return"])
        XCTAssertEqual(row4[0].label, "123")
        XCTAssertEqual(row4[1].action, .toggleEmoji)
        XCTAssertEqual(row4[1].symbolName, "face.smiling")
        XCTAssertEqual(row4[2].label, "")
        XCTAssertEqual(row4[3].style, .returnKey)

        // Com globo: substitui emoji por globe
        let keysWithGlobe = QWERTYLayoutEngine.keys(
            in: size,
            layer: .letters,
            shiftState: .off,
            needsInputModeSwitchKey: true
        )
        let row4Globe = keysWithGlobe.filter { $0.id.hasPrefix("r4-") }
        XCTAssertEqual(row4Globe.map(\.id), ["r4-mode", "r4-globe", "r4-space", "r4-return"])
        XCTAssertEqual(row4Globe[1].action, .nextKeyboard)

        // Camadas numérica e secundária de símbolos
        let numbers = QWERTYLayoutEngine.keys(
            in: size,
            layer: .numbers,
            shiftState: .off,
            needsInputModeSwitchKey: false
        )
        XCTAssertEqual(numbers.first { $0.id == "r3-sym-toggle" }?.label, "#+=")
        XCTAssertEqual(numbers.first { $0.id == "r4-mode" }?.label, "ABC")

        let symbols = QWERTYLayoutEngine.keys(
            in: size,
            layer: .symbols,
            shiftState: .off,
            needsInputModeSwitchKey: false
        )
        XCTAssertEqual(symbols.first { $0.id == "r3-sym-toggle" }?.label, "123")
        XCTAssertEqual(symbols.first { $0.id == "r1-0" }?.label, "[")
    }

    func testAccentCatalogAndAutoCapitalizationWorkForPTBR() {
        XCTAssertEqual(QWERTYAccentCatalog.variants(for: "c"), ["ç", "c"])
        XCTAssertEqual(QWERTYAccentCatalog.variants(for: "C"), ["Ç", "C"])
        XCTAssertEqual(QWERTYAccentCatalog.variants(for: "a"), ["á", "à", "â", "ã", "ä", "a"])
        XCTAssertEqual(QWERTYAccentCatalog.variants(for: "A"), ["Á", "À", "Â", "Ã", "Ä", "A"])
        XCTAssertTrue(QWERTYAccentCatalog.variants(for: "k").isEmpty)

        var shift = QWERTYShiftStateMachine()
        shift.applyAutoCapitalization(contextBeforeCursor: nil)
        XCTAssertEqual(shift.state, .once)

        shift.applyAutoCapitalization(contextBeforeCursor: "Olá")
        XCTAssertEqual(shift.state, .off)

        shift.applyAutoCapitalization(contextBeforeCursor: "Tudo bem. ")
        XCTAssertEqual(shift.state, .once)

        shift.applyAutoCapitalization(contextBeforeCursor: "Linha 1\n")
        XCTAssertEqual(shift.state, .once)
    }

    func testLowercaseTypographyAppliesUniformOpticalCenteringAndZeroOffsetForUppercaseAndSymbols() {
        let size = CGSize(width: 390, height: 216)
        let lowerKeys = QWERTYLayoutEngine.keys(
            in: size,
            layer: .letters,
            shiftState: .off,
            needsInputModeSwitchKey: false
        )
        let upperKeys = QWERTYLayoutEngine.keys(
            in: size,
            layer: .letters,
            shiftState: .once,
            needsInputModeSwitchKey: false
        )
        let numberKeys = QWERTYLayoutEngine.keys(
            in: size,
            layer: .numbers,
            shiftState: .off,
            needsInputModeSwitchKey: false
        )

        #if canImport(UIKit)
        let lowerFont = UIFont.systemFont(ofSize: 24, weight: .regular)
        let upperFont = UIFont.systemFont(ofSize: 23, weight: .regular)
        let expectedLowerOffset = QWERTYKeyTypographyLayout.verticalOffset(
            isLowercaseLetter: true,
            capHeight: lowerFont.capHeight,
            xHeight: lowerFont.xHeight
        )
        XCTAssertLessThan(expectedLowerOffset, -1.5, "Minúsculas devem subir opticamente pela xHeight")

        // Verifica centralização óptica real da faixa de x-height dentro de uma tecla de 45pt
        let keyHeight: CGFloat = 45
        let lineTop = (keyHeight - lowerFont.lineHeight) / 2
        let shiftedBaseline = lineTop + lowerFont.ascender + expectedLowerOffset
        let xBandMidY = shiftedBaseline - (lowerFont.xHeight / 2)
        XCTAssertEqual(xBandMidY, keyHeight / 2, accuracy: 1.0)

        let letterSpecs = lowerKeys.filter { $0.style == .letter && $0.action != .space }
        XCTAssertEqual(letterSpecs.count, 26)
        for spec in letterSpecs {
            let metrics = QWERTYKeyTypographyLayout.styleMetrics(for: spec, shiftState: .off)
            XCTAssertTrue(metrics.isLowercaseLetter, "Tecla \(spec.label) deve ser tratada como minúscula")
            XCTAssertEqual(metrics.fontSize, 24)
            let offset = QWERTYKeyTypographyLayout.verticalOffset(
                isLowercaseLetter: metrics.isLowercaseLetter,
                capHeight: lowerFont.capHeight,
                xHeight: lowerFont.xHeight
            )
            XCTAssertEqual(offset, expectedLowerOffset, accuracy: 0.001, "Todas as 26 letras minúsculas devem compartilhar a mesma linha de base")
        }

        for spec in upperKeys where spec.style == .letter && spec.action != .space {
            let metrics = QWERTYKeyTypographyLayout.styleMetrics(for: spec, shiftState: .once)
            XCTAssertFalse(metrics.isLowercaseLetter)
            XCTAssertEqual(metrics.fontSize, 23)
            XCTAssertEqual(
                QWERTYKeyTypographyLayout.verticalOffset(
                    isLowercaseLetter: metrics.isLowercaseLetter,
                    capHeight: upperFont.capHeight,
                    xHeight: upperFont.xHeight
                ),
                0
            )
        }

        for spec in numberKeys where spec.style == .letter && spec.action != .space {
            let metrics = QWERTYKeyTypographyLayout.styleMetrics(for: spec, shiftState: .off)
            XCTAssertFalse(metrics.isLowercaseLetter)
            XCTAssertEqual(metrics.fontSize, 22.5)
            XCTAssertEqual(
                QWERTYKeyTypographyLayout.verticalOffset(
                    isLowercaseLetter: metrics.isLowercaseLetter,
                    capHeight: lowerFont.capHeight,
                    xHeight: lowerFont.xHeight
                ),
                0
            )
        }

        let modeKey = try! XCTUnwrap(lowerKeys.first { $0.id == "r4-mode" })
        let modeMetrics = QWERTYKeyTypographyLayout.styleMetrics(for: modeKey, shiftState: .off)
        XCTAssertEqual(modeMetrics.fontSize, 16)
        XCTAssertFalse(modeMetrics.isLowercaseLetter)
        #endif
    }

    @MainActor
    func testNotifyManualEditSkipsDocumentContextQueryWhenIdle() async throws {
        let suite = "zspeak.ios.tests.manualedit.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://zspeak.example.com", token: "tok"))
        store.micActivationMode = .alwaysReady

        let client = MockRemoteClient()
        var contextQueryCount = 0

        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { _ in },
            onOpenURL: { _ in },
            contextBeforeCursor: {
                contextQueryCount += 1
                return "Texto atual"
            }
        )

        // Em estado .idle ou .recording, digitar nunca dispara XPC síncrono com o app hospedeiro
        for _ in 0..<5 {
            controller.notifyManualEdit()
        }
        XCTAssertEqual(contextQueryCount, 0)

        controller.toggleDictation()
        try await Task.sleep(for: .milliseconds(50))
        controller.notifyManualEdit()
        XCTAssertEqual(contextQueryCount, 0)
    }
}

final class LiveInlineTextDifferTests: XCTestCase {
    func testFormatForInlineInsertAddsLeadingSpaceOnlyWhenAppropriate() {
        XCTAssertEqual(LiveInlineTextDiffer.formatForInlineInsert("  Olá  ", contextBeforeCursor: nil), "Olá")
        XCTAssertEqual(LiveInlineTextDiffer.formatForInlineInsert("Olá", contextBeforeCursor: ""), "Olá")
        XCTAssertEqual(LiveInlineTextDiffer.formatForInlineInsert("Olá", contextBeforeCursor: "Oi "), "Olá")
        XCTAssertEqual(LiveInlineTextDiffer.formatForInlineInsert("Olá", contextBeforeCursor: "Oi\n"), "Olá")
        XCTAssertEqual(LiveInlineTextDiffer.formatForInlineInsert("Olá", contextBeforeCursor: "("), "Olá")
        XCTAssertEqual(LiveInlineTextDiffer.formatForInlineInsert("Olá", contextBeforeCursor: "["), "Olá")
        XCTAssertEqual(LiveInlineTextDiffer.formatForInlineInsert("mundo", contextBeforeCursor: "Olá"), " mundo")
        XCTAssertEqual(LiveInlineTextDiffer.formatForInlineInsert(", tudo bem", contextBeforeCursor: "Olá"), ", tudo bem")
        XCTAssertEqual(LiveInlineTextDiffer.formatForInlineInsert(".", contextBeforeCursor: "Olá"), ".")
        XCTAssertEqual(LiveInlineTextDiffer.formatForInlineInsert("   ", contextBeforeCursor: "Olá"), "")
    }

    func testComputeEditUsesLongestCommonPrefixWithoutFlicker() {
        let appendEdit = LiveInlineTextDiffer.computeEdit(
            currentInserted: "Olá",
            target: "Olá mundo",
            contextBeforeCursor: "Olá"
        )
        XCTAssertEqual(appendEdit, InlineTextEdit(deleteCount: 0, insertText: " mundo"))

        let replaceTailEdit = LiveInlineTextDiffer.computeEdit(
            currentInserted: "Olá muto",
            target: "Olá mundo",
            contextBeforeCursor: "Oi Olá muto"
        )
        XCTAssertEqual(replaceTailEdit, InlineTextEdit(deleteCount: 2, insertText: "ndo"))

        let noOpEdit = LiveInlineTextDiffer.computeEdit(
            currentInserted: "Olá mundo",
            target: "Olá mundo",
            contextBeforeCursor: "Olá mundo"
        )
        XCTAssertEqual(noOpEdit, InlineTextEdit(deleteCount: 0, insertText: ""))
    }

    func testComputeEditProtectsUserTextWhenContextChanged() {
        let protectedEdit = LiveInlineTextDiffer.computeEdit(
            currentInserted: "Olá muto",
            target: "Olá mundo",
            contextBeforeCursor: "Texto manual do usuário"
        )
        XCTAssertEqual(protectedEdit, InlineTextEdit(deleteCount: 0, insertText: "Olá mundo"))
    }

    func testComputeCancelDeletionChecksSuffixSafety() {
        XCTAssertEqual(
            LiveInlineTextDiffer.computeCancelDeletion(currentInserted: " prévia", contextBeforeCursor: "Oi prévia"),
            7
        )
        XCTAssertEqual(
            LiveInlineTextDiffer.computeCancelDeletion(currentInserted: " prévia", contextBeforeCursor: "Cursor mudou"),
            0
        )
        XCTAssertEqual(
            LiveInlineTextDiffer.computeCancelDeletion(currentInserted: " prévia", contextBeforeCursor: nil),
            7
        )
        XCTAssertEqual(
            LiveInlineTextDiffer.computeCancelDeletion(currentInserted: "", contextBeforeCursor: "Oi"),
            0
        )
    }
}

@MainActor
final class HistoryAndSubmitBehaviorTests: XCTestCase {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "zspeak.history.tests.\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    func testStopAndInsertPastesTextAndSubmitsAfterInsertion() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://vps.zspeak.app", token: "tok"))
        store.micActivationMode = .alwaysReady

        let historyDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zspeak-submit-hist-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: historyDir) }
        let historyStore = TranscriptionHistoryStore(directory: historyDir)

        let client = MockRemoteClient()
        await client.state.setResult(
            RemoteResultResponse(
                ok: true,
                ready: true,
                requestId: "req-submit",
                text: "Olá mundo",
                durationSeconds: 1.4,
                processingMs: 65,
                sequence: 30,
                error: nil
            )
        )

        var events: [String] = []
        let controller = KeyboardSessionController(
            store: store,
            historyStore: historyStore,
            client: client,
            onInsertText: { events.append("insert:\($0)") },
            onSubmitInput: { events.append("submit") },
            onOpenURL: { _ in },
            submitDelayMs: 10
        )

        controller.toggleDictation()
        try await Task.sleep(for: .milliseconds(40))
        controller.stopAndInsert()
        try await waitUntil("texto inserido e retorno a .idle") {
            controller.state == .idle && events == ["insert:Olá mundo"]
        }

        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(events, ["insert:Olá mundo"])
        XCTAssertTrue(controller.hasHistoryItems)
        XCTAssertEqual(historyStore.page(offset: 0, limit: 10).items.first?.text, "Olá mundo")
    }

    func testTranscriptionHistoryStorePersistsDeduplicatesPaginatesAndSeeds() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zspeak-store-unit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = TranscriptionHistoryStore(directory: dir, maxItems: 100)
        XCTAssertFalse(store.hasItems)

        store.seedFromLastTextIfEmpty("Texto\ncom   quebras", latencyMs: 70)
        XCTAssertTrue(store.hasItems)
        let seedPage = store.page(offset: 0, limit: 10)
        XCTAssertEqual(seedPage.total, 1)
        XCTAssertEqual(seedPage.items.first?.singleLinePreview, "Texto com quebras")

        let dir2 = FileManager.default.temporaryDirectory
            .appendingPathComponent("zspeak-store-page-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir2) }
        let pagedStore = TranscriptionHistoryStore(directory: dir2, maxItems: 100)
        for i in 1...25 {
            pagedStore.append(
                id: "h-\(i)",
                text: "Entrada \(i)",
                timestampEpochSeconds: 1_700_000_000.0 + Double(i),
                durationSeconds: 1.2,
                processingMs: 40 + i,
                sourceApp: "Slack"
            )
        }
        // Mesma entrada por ID com latência melhor não duplica
        pagedStore.append(
            id: "h-25",
            text: "Entrada 25",
            timestampEpochSeconds: 1_700_000_025.0,
            durationSeconds: 1.2,
            processingMs: 99,
            sourceApp: "Slack"
        )

        let reloaded = TranscriptionHistoryStore(directory: dir2, maxItems: 100)
        let page1 = reloaded.page(offset: 0, limit: 20)
        XCTAssertEqual(page1.total, 25)
        XCTAssertTrue(page1.hasMore)
        XCTAssertEqual(page1.items.count, 20)
        XCTAssertEqual(page1.items.first?.id, "h-25")
        XCTAssertEqual(page1.items.first?.processingMs, 99)

        let page2 = reloaded.page(offset: 20, limit: 20)
        XCTAssertFalse(page2.hasMore)
        XCTAssertEqual(page2.items.count, 5)
        XCTAssertEqual(page2.items.last?.id, "h-1")
    }

    func testKeyboardHistoryDrawerPaginatesMergesAndInsertsFromDetail() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://vps.zspeak.app", token: "tok"))

        let historyDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zspeak-drawer-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: historyDir) }
        let historyStore = TranscriptionHistoryStore(directory: historyDir)
        historyStore.append(
            id: "shared-newest",
            text: "Mais recente local e remoto",
            timestampEpochSeconds: 1_700_000_100.0,
            durationSeconds: 1.5,
            processingMs: 55,
            sourceApp: "iPhone"
        )

        let client = MockRemoteClient()
        let remoteItems = (1...24).map { idx in
            RemoteHistoryItem(
                id: "remote-\(idx)",
                text: "Histórico remoto \(idx)",
                timestampEpochSeconds: 1_700_000_000.0 + Double(idx),
                durationSeconds: 2.0,
                processingMs: nil,
                sourceApp: "Antigravity",
                origin: "mobile"
            )
        } + [
            RemoteHistoryItem(
                id: "shared-newest-mac",
                text: "Mais recente local e remoto",
                timestampEpochSeconds: 1_700_000_102.0,
                durationSeconds: 1.5,
                processingMs: nil,
                sourceApp: "iPhone",
                origin: "mobile"
            ),
        ]
        await client.state.setRemoteHistory(remoteItems)

        var buffer = ""
        var submitCount = 0
        let controller = KeyboardSessionController(
            store: store,
            historyStore: historyStore,
            client: client,
            onInsertText: { buffer.append($0) },
            onSubmitInput: { submitCount += 1 },
            onOpenURL: { _ in },
            contextBeforeCursor: { buffer },
            submitDelayMs: 0
        )

        controller.openHistory()
        try await Task.sleep(for: .milliseconds(80))

        XCTAssertTrue(controller.isHistoryPresented)
        XCTAssertTrue(controller.hasMoreHistory)
        XCTAssertEqual(controller.historyItems.first?.text, "Mais recente local e remoto")
        // Deduplicado por texto + proximidade temporal: não aparece duplicado
        XCTAssertEqual(controller.historyItems.filter { $0.text == "Mais recente local e remoto" }.count, 1)

        // Simula scroll chegando próximo ao fim da página 1 -> carrega página 2
        if let triggerItem = controller.historyItems.last {
            controller.loadMoreHistoryIfNeeded(currentItem: triggerItem)
        }
        try await Task.sleep(for: .milliseconds(80))

        XCTAssertEqual(controller.historyItems.count, 25)
        XCTAssertFalse(controller.hasMoreHistory)
        XCTAssertEqual(controller.historyItems.last?.id, "remote-1")

        // Seleciona detalhe e cola sem submeter
        let target = controller.historyItems[1]
        controller.selectHistoryItem(target)
        XCTAssertEqual(controller.selectedHistoryItem?.id, target.id)

        controller.insertHistoryItem(target, submit: false)
        XCTAssertFalse(controller.isHistoryPresented)
        XCTAssertEqual(buffer, target.text)
        XCTAssertEqual(submitCount, 0)

        // Reabre, seleciona outro e cola com enviar (submit: true)
        controller.openHistory()
        try await Task.sleep(for: .milliseconds(60))
        controller.selectHistoryItem(controller.historyItems[0])
        controller.insertHistoryItem(controller.historyItems[0], submit: true)
        XCTAssertEqual(submitCount, 1)

        // Fechar teclado também fecha o drawer
        controller.openHistory()
        XCTAssertTrue(controller.isHistoryPresented)
        controller.handleKeyboardDisappear()
        XCTAssertFalse(controller.isHistoryPresented)
    }

    func testOnAppearClearsStaleMicErrorAndAutoRecordsWhenCompanionRecovers() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://vps.zspeak.app", token: "tok-rec"))
        store.micActivationMode = .alwaysReady
        store.autoRecordOnOpen = true
        store.updateCompanionHeartbeat(state: "offline", macReachable: true, modelName: "Parakeet Ultra")

        let client = MockRemoteClient()
        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { _ in },
            onOpenURL: { _ in }
        )

        // Simula erro anterior de microfone encerrado pelo iOS (ex.: ativação silenciosa em background sem trocar de app)
        controller.toggleMicSession()
        for _ in 0..<45 {
            if case .error = controller.state { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(controller.needsCompanionWakeInApp)
        guard case .error = controller.state else {
            return XCTFail("Esperado .error antes da recuperação, atual: \(controller.state)")
        }

        // Usuário abriu o app e voltou: companion agora publica heartbeat "ready"
        store.updateCompanionHeartbeat(state: "ready", macReachable: true, modelName: "Parakeet Ultra")
        controller.onAppear()

        XCTAssertFalse(controller.needsCompanionWakeInApp)
        XCTAssertTrue(controller.isCompanionConnected)
        guard case .recording = controller.state else {
            return XCTFail("Ao voltar com companion ativo, deve limpar erro e iniciar .recording direto; atual: \(controller.state)")
        }
    }

    func testSingleTapOpensRecordOnlyAfterQuickDarwinCheckFails() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://vps.zspeak.app", token: "tok-wake"))
        store.micActivationMode = .alwaysReady
        store.autoRecordOnOpen = false
        store.updateCompanionHeartbeat(state: "offline", macReachable: true, modelName: "Parakeet Ultra")

        let client = MockRemoteClient()
        var openedURLs: [URL] = []
        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { _ in },
            onOpenURL: { openedURLs.append($0) }
        )

        // 1 único toque em Falar: sonda Darwin rapidamente e, se o iOS matou o app, abre zspeak://record direto
        // (sem tela de erro nem necessidade de 2º toque nem cair na tela de ajustes zspeak://activate).
        controller.toggleDictation()
        for _ in 0..<40 {
            if !openedURLs.isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(openedURLs.count, 1)
        XCTAssertEqual(openedURLs.first?.scheme, "zspeak")
        XCTAssertEqual(openedURLs.first?.host, "record")
        guard case .waitingReturn(let reqID) = controller.state else {
            return XCTFail("Esperado .waitingReturn após 1º toque abrir zspeak://record; atual: \(controller.state)")
        }
        XCTAssertEqual(store.pendingRequestID, reqID)
        XCTAssertFalse(controller.needsCompanionWakeInApp)
    }
}

@MainActor
final class BatteryOptimizationTests: XCTestCase {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "zspeak.battery.tests.\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    func testPairingConfigStorePersistsBatterySleepPreferencesAndClearsSleepReasonOnHeartbeat() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        XCTAssertEqual(store.micSleepTimeout, .minutes1)
        XCTAssertFalse(store.sleepOnScreenLock)
        XCTAssertNil(store.companionSleepReason)

        XCTAssertEqual(
            MicSleepTimeoutOption.allCases.map(\.rawValue),
            [1, 5, 10, 15, 20, 30, 60, 0]
        )
        XCTAssertEqual(
            MicSleepTimeoutOption.allCases.map(\.shortLabel),
            ["1 min", "5 min", "10 min", "15 min", "20 min", "30 min", "1 hora", "Nunca"]
        )
        XCTAssertEqual(MicSleepTimeoutOption.minutes1.durationSeconds, 60)
        XCTAssertEqual(MicSleepTimeoutOption.minutes10.durationSeconds, 600)
        XCTAssertEqual(MicSleepTimeoutOption.minutes20.durationSeconds, 1200)
        XCTAssertEqual(MicSleepTimeoutOption.minutes60.durationSeconds, 3600)
        XCTAssertNil(MicSleepTimeoutOption.never.durationSeconds)

        store.micSleepTimeout = .minutes30
        store.sleepOnScreenLock = true
        store.companionSleepReason = .screenLocked

        let reloaded = PairingConfigStore(userDefaults: defaults)
        XCTAssertEqual(reloaded.micSleepTimeout, .minutes30)
        XCTAssertTrue(reloaded.sleepOnScreenLock)
        XCTAssertEqual(reloaded.companionSleepReason, .screenLocked)

        // Ao voltar para ready, o motivo anterior de dormência é limpo automaticamente.
        reloaded.updateCompanionHeartbeat(state: "ready", macReachable: true, modelName: "Parakeet Ultra")
        XCTAssertNil(reloaded.companionSleepReason)
    }

    func testBatterySleepPolicyComputesDeadlinesForIdleScreenLockAndLowPowerMode() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let idleOneMin = BatterySleepPolicy.nextSleepDeadline(
            lastActivityAt: now,
            screenLockedAt: nil,
            option: .minutes1,
            sleepOnScreenLock: true,
            isLowPowerMode: false
        )
        XCTAssertEqual(idleOneMin?.reason, .idleTimeout)
        XCTAssertEqual(idleOneMin?.deadline.timeIntervalSince(now) ?? 0, 60, accuracy: 0.01)

        let idleOnly = BatterySleepPolicy.nextSleepDeadline(
            lastActivityAt: now,
            screenLockedAt: nil,
            option: .minutes15,
            sleepOnScreenLock: true,
            isLowPowerMode: false
        )
        XCTAssertEqual(idleOnly?.reason, .idleTimeout)
        XCTAssertEqual(idleOnly?.deadline.timeIntervalSince(now) ?? 0, 900, accuracy: 0.01)

        // Bloqueio de tela (quando opt-in ativo) vence a janela de 15 min usando 15 s
        let lockWins = BatterySleepPolicy.nextSleepDeadline(
            lastActivityAt: now,
            screenLockedAt: now.addingTimeInterval(10),
            option: .minutes15,
            sleepOnScreenLock: true,
            isLowPowerMode: false
        )
        XCTAssertEqual(lockWins?.reason, .screenLocked)
        XCTAssertEqual(lockWins?.deadline.timeIntervalSince(now) ?? 0, 25, accuracy: 0.01)

        // Sem desligar ao travar, mantém apenas o prazo de inatividade
        let ignoreLock = BatterySleepPolicy.nextSleepDeadline(
            lastActivityAt: now,
            screenLockedAt: now.addingTimeInterval(10),
            option: .minutes15,
            sleepOnScreenLock: false,
            isLowPowerMode: false
        )
        XCTAssertEqual(ignoreLock?.reason, .idleTimeout)
        XCTAssertEqual(ignoreLock?.deadline.timeIntervalSince(now) ?? 0, 900, accuracy: 0.01)

        // Nunca => sem timer automático (mesmo com tela travada ou Modo Pouca Energia)
        let noSleep = BatterySleepPolicy.nextSleepDeadline(
            lastActivityAt: now,
            screenLockedAt: now,
            option: .never,
            sleepOnScreenLock: true,
            isLowPowerMode: true
        )
        XCTAssertNil(noSleep)

        // 20 min explícito é sempre respeitado, mesmo com Modo Pouca Energia ativo
        let twentyMinLowPower = BatterySleepPolicy.nextSleepDeadline(
            lastActivityAt: now,
            screenLockedAt: nil,
            option: .minutes20,
            sleepOnScreenLock: false,
            isLowPowerMode: true
        )
        XCTAssertEqual(twentyMinLowPower?.reason, .idleTimeout)
        XCTAssertEqual(twentyMinLowPower?.deadline.timeIntervalSince(now) ?? 0, 1200, accuracy: 0.01)

        let lowPowerLock = BatterySleepPolicy.nextSleepDeadline(
            lastActivityAt: now,
            screenLockedAt: now,
            option: .minutes15,
            sleepOnScreenLock: true,
            isLowPowerMode: true
        )
        XCTAssertEqual(lowPowerLock?.reason, .screenLocked)
        XCTAssertEqual(lowPowerLock?.deadline.timeIntervalSince(now) ?? 0, 5, accuracy: 0.01)

        XCTAssertEqual(BatterySleepPolicy.modelIdleUnloadSeconds, 90, accuracy: 0.01)
    }

    func testBackgroundAudioRecorderUsesLowPowerBufferAndNoIdleInputTap() {
        XCTAssertGreaterThanOrEqual(BackgroundAudioRecorder.preferredIOBufferDurationSeconds, 0.12)
        XCTAssertGreaterThanOrEqual(BackgroundAudioRecorder.standbyIOBufferDurationSeconds, 0.12)
        let recorder = BackgroundAudioRecorder()
        XCTAssertFalse(recorder.isInputTapInstalled)
        XCTAssertFalse(recorder.isLiveAudioRunning)
    }

    func testKeyboardShowsCalmBatterySleepStateAndWakesInOneTap() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://vps.zspeak.app", token: "tok-bat"))
        store.micActivationMode = .alwaysReady
        store.autoRecordOnOpen = false
        store.companionSleepReason = .idleTimeout
        store.updateCompanionHeartbeat(state: "offline", macReachable: true, modelName: "Parakeet Ultra")

        let client = MockRemoteClient()
        var openedURLs: [URL] = []
        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { _ in },
            onOpenURL: { openedURLs.append($0) }
        )

        controller.onAppear()
        XCTAssertEqual(controller.state, .idle)
        XCTAssertTrue(controller.isSleepingForBattery)
        XCTAssertTrue(controller.needsCompanionWakeInApp)
        XCTAssertFalse(controller.isCompanionConnected)

        // Um único toque em Falar abre zspeak://record (religa o background e já começa gravando) quando dormiu por bateria.
        controller.toggleDictation()
        for _ in 0..<40 {
            if !openedURLs.isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(openedURLs.count, 1)
        XCTAssertEqual(openedURLs.first?.scheme, "zspeak")
        XCTAssertEqual(openedURLs.first?.host, "record")
        guard case .waitingReturn(let reqID) = controller.state else {
            return XCTFail("Esperado .waitingReturn após abrir zspeak://record em 1 toque; atual: \(controller.state)")
        }
        XCTAssertEqual(store.pendingRequestID, reqID)

        // Quando o companheiro religa e publica "ready" (sem gravação pendente), limpa estado de dormência.
        store.pendingRequestID = nil
        store.updateCompanionHeartbeat(state: "ready", macReachable: true, modelName: "Parakeet Ultra")
        controller.onAppear()
        XCTAssertFalse(controller.isSleepingForBattery)
        XCTAssertFalse(controller.needsCompanionWakeInApp)
        XCTAssertTrue(controller.isCompanionConnected)
        XCTAssertEqual(controller.state, .idle)
    }

    func testKeyboardWakesAliveCompanionOnDemandWithoutPeriodicHeartbeatLoop() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://vps.zspeak.app", token: "tok-ondemand"))
        store.micActivationMode = .alwaysReady
        store.autoRecordOnOpen = false
        // Heartbeat envelhecido (60s atrás porque não existe mais timer periódico de 1,2s), sem sleepReason.
        store.updateCompanionHeartbeat(
            state: "ready",
            macReachable: true,
            modelName: "Parakeet Ultra",
            now: CFAbsoluteTimeGetCurrent() - 60.0
        )

        var pingCount = 0
        let companionObserver = SharedDarwinObserver(events: [.localCommand]) { _ in
            if store.localControlAction == "ping" {
                pingCount += 1
                store.clearLocalControl()
                store.updateCompanionHeartbeat(state: "ready", macReachable: true, modelName: "Parakeet Ultra")
                SharedDarwinBridge.post(.companionStateChanged)
            }
        }
        defer { _ = companionObserver }

        let client = MockRemoteClient()
        await client.state.setSimulatedDelayMs(800)
        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { _ in },
            onOpenURL: { _ in }
        )

        controller.onAppear()
        for _ in 0..<25 {
            if controller.isCompanionConnected && pingCount == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertEqual(pingCount, 1)
        XCTAssertTrue(controller.isCompanionConnected)
        XCTAssertFalse(controller.isSleepingForBattery)
        let remoteActions = await client.state.actions()
        XCTAssertTrue(remoteActions.isEmpty)
    }

    func testCompanionSessionManagerPersistsSelectedMicSleepTimeoutAcrossReloads() async throws {
        let (defaults, suite) = makeDefaults()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-timeout-mgr-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let store = PairingConfigStore(userDefaults: defaults)
        let historyStore = TranscriptionHistoryStore(directory: dir)
        let retryStore = PendingAudioRetryStore(directory: dir, configStore: store)
        let vocabStore = IOSVocabularyStore(baseDirectory: dir.appendingPathComponent("vocab"))

        let manager = CompanionSessionManager(
            store: store,
            retryStore: retryStore,
            historyStore: historyStore,
            vocabularyStore: vocabStore,
            enableRemotePollFallback: false,
            shouldScheduleOTANotification: false
        )
        XCTAssertEqual(manager.micSleepTimeout, .minutes1)

        manager.micSleepTimeout = .minutes15
        XCTAssertEqual(store.micSleepTimeout, .minutes15)

        // Recriar o manager com o mesmo store deve preservar os 15 min escolhidos (sem voltar para 1 min)
        let reloadedStore = PairingConfigStore(userDefaults: defaults)
        let reloadedManager = CompanionSessionManager(
            store: reloadedStore,
            retryStore: retryStore,
            historyStore: historyStore,
            vocabularyStore: vocabStore,
            enableRemotePollFallback: false,
            shouldScheduleOTANotification: false
        )
        XCTAssertEqual(reloadedManager.micSleepTimeout, .minutes15)

        reloadedManager.sleepOnScreenLock = true
        XCTAssertTrue(reloadedManager.sleepOnScreenLock)
        reloadedManager.micSleepTimeout = .never
        XCTAssertEqual(reloadedStore.micSleepTimeout, .never)
        XCTAssertFalse(reloadedManager.sleepOnScreenLock)
        XCTAssertFalse(reloadedStore.sleepOnScreenLock)
    }

    func testSharedUserDefaultsReusesSingletonInstance() {
        XCTAssertTrue(PairingConfigStore.sharedUserDefaults() === PairingConfigStore.sharedUserDefaults())
    }

    func testKeyboardRecoversAndInsertsFreshCompletedResultEvenWithoutPendingOrActiveID() async throws {
        let (defaults, suite) = makeDefaults()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-recover-paste-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .local
        store.localModelInstalled = true
        store.autoRecordOnOpen = false
        // Simula cenário em que o teclado foi encerrado antes de handleKeyboardDisappear e o companion
        // já concluiu a transcrição (limpando activeRecordingRequestID, sem pendingRequestID salvo).
        store.pendingRequestID = nil
        store.clearActiveRecording()
        store.completedResultRequestID = "req-orphan-1"
        store.completedResultText = "Texto recuperado automaticamente"
        store.completedResultLatencyMs = 140

        var inserted: [String] = []
        let controller = KeyboardSessionController(
            store: store,
            historyStore: TranscriptionHistoryStore(directory: dir),
            client: MockRemoteClient(),
            onInsertText: { inserted.append($0) },
            onOpenURL: { _ in }
        )

        controller.onAppear()
        for _ in 0..<40 {
            if !inserted.isEmpty { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        XCTAssertEqual(inserted, ["Texto recuperado automaticamente"])
        XCTAssertNil(store.completedResultText)
        XCTAssertNil(store.pendingRequestID)
        XCTAssertEqual(controller.state, .idle)
    }

    func testKeyboardConsumesCompletedResultEvenIfCompanionWentOfflineRightAfterStop() async throws {
        let (defaults, suite) = makeDefaults()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-offline-paste-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .local
        store.localModelInstalled = true
        store.autoRecordOnOpen = false
        store.updateCompanionHeartbeat(state: "ready", macReachable: true, modelName: "Parakeet Ultra")

        let companionObserver = SharedDarwinObserver(events: [.localCommand]) { _ in
            if store.localControlAction == "start", let reqID = store.localControlRequestID {
                store.clearLocalControl()
                store.companionAckRequestID = reqID
                store.updateCompanionHeartbeat(state: "recording", macReachable: true, modelName: "Parakeet Ultra")
                SharedDarwinBridge.post(.companionStateChanged)
            } else if store.localControlAction == "stop", let reqID = store.localControlRequestID {
                store.clearLocalControl()
                // Simula companion salvando o resultado e caindo para offline em seguida.
                store.completedResultRequestID = reqID
                store.completedResultText = "Cola mesmo se companion ficar offline"
                store.completedResultLatencyMs = 95
                store.updateCompanionHeartbeat(state: "offline", macReachable: true, modelName: "Parakeet Ultra")
                SharedDarwinBridge.post(.resultReady)
            }
        }
        defer { _ = companionObserver }

        var inserted: [String] = []
        let controller = KeyboardSessionController(
            store: store,
            historyStore: TranscriptionHistoryStore(directory: dir),
            client: MockRemoteClient(),
            onInsertText: { inserted.append($0) },
            onOpenURL: { _ in }
        )

        controller.onAppear()
        controller.toggleDictation()
        try await Task.sleep(for: .milliseconds(40))
        controller.stopAndInsert()

        for _ in 0..<50 {
            if !inserted.isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertEqual(inserted, ["Cola mesmo se companion ficar offline"])
        XCTAssertEqual(controller.state, .idle)
    }

    func testTranscriptionHistoryStoreDeduplicates500ItemsFastWithoutRegexSpike() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zspeak-history-500-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let baseTs = 1_750_000_000.0
        let existing: [TranscriptionHistoryItem] = (0..<500).map { idx in
            TranscriptionHistoryItem(
                id: "Item-\(idx)",
                text: "Transcrição número \(idx)\ncom   múltiplos espaços",
                timestampEpochSeconds: baseTs + Double(idx * 20),
                durationSeconds: 1.8,
                processingMs: 120,
                sourceApp: "iPhone"
            )
        }

        let start = CFAbsoluteTimeGetCurrent()
        let incoming: [TranscriptionHistoryItem] = [
            // Duplicata por ID case-insensitive com metadados mais ricos
            TranscriptionHistoryItem(
                id: "item-499",
                text: "Transcrição número 499 com múltiplos espaços",
                timestampEpochSeconds: baseTs + Double(499 * 20),
                durationSeconds: 2.1,
                processingMs: 85,
                sourceApp: "WhatsApp"
            ),
            // Duplicata por texto normalizado (whitespace/quebra de linha) dentro da janela de 15s
            TranscriptionHistoryItem(
                id: "dup-text-498",
                text: "  transcrição   número 498\tcom múltiplos espaços ",
                timestampEpochSeconds: baseTs + Double(498 * 20) + 5.0,
                durationSeconds: 2.0,
                processingMs: 90,
                sourceApp: "iPhone"
            ),
            // Novo item realmente único
            TranscriptionHistoryItem(
                id: "item-new-500",
                text: "Nova fala após 500 itens",
                timestampEpochSeconds: baseTs + Double(500 * 20),
                durationSeconds: 1.5,
                processingMs: 75,
                sourceApp: "iPhone"
            ),
        ]

        let merged = TranscriptionHistoryStore.mergeUniqueNewestFirst(existing: existing, incoming: incoming)
        let elapsed = CFAbsoluteTimeGetCurrent() - start

        XCTAssertLessThan(elapsed, 0.5, "Merge O(N) de 500 itens deve concluir em poucos milissegundos sem regex")
        XCTAssertEqual(merged.count, 501)
        XCTAssertEqual(merged.first?.id, "item-new-500")
        XCTAssertEqual(merged[1].id, "item-499")
        XCTAssertEqual(merged[1].processingMs, 85)
        XCTAssertEqual(merged[2].id, "dup-text-498")
        XCTAssertEqual(merged[2].processingMs, 90)
        XCTAssertEqual(existing[0].singleLinePreview, "Transcrição número 0 com múltiplos espaços")

        // Verifica também que append() mantém limite de 500 itens e roda rapidamente em disco.
        let historyStore = TranscriptionHistoryStore(directory: dir, maxItems: 500)
        historyStore.applyRemoteItems(
            existing.map { item in
                CloudTranscriptionDTO(
                    id: UUID().uuidString.lowercased(),
                    text: item.text,
                    recordedAt: ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: item.timestampEpochSeconds)),
                    modelName: "Parakeet Ultra",
                    durationSeconds: item.durationSeconds,
                    processingMs: item.processingMs,
                    targetAppName: item.sourceApp,
                    origin: "mobile",
                    updatedAt: ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: item.timestampEpochSeconds))
                )
            }
        )
        let appendStart = CFAbsoluteTimeGetCurrent()
        historyStore.append(
            id: "append-501",
            text: "Último ditado no topo",
            timestampEpochSeconds: baseTs + Double(505 * 20),
            processingMs: 64
        )
        let appendElapsed = CFAbsoluteTimeGetCurrent() - appendStart
        XCTAssertLessThan(appendElapsed, 0.5)
        let topPage = historyStore.page(offset: 0, limit: 5)
        XCTAssertEqual(topPage.total, 500)
        XCTAssertEqual(topPage.items.first?.text, "Último ditado no topo")
    }

    func testKeyboardStopAndInsertPastesBeforeClearingResultAndSkipsDuplicateHistoryWrite() async throws {
        let (defaults, suite) = makeDefaults()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zspeak-paste-first-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .local
        store.localModelInstalled = true
        store.autoRecordOnOpen = false
        store.updateCompanionHeartbeat(state: "ready", macReachable: true, modelName: "Parakeet Ultra")

        let historyStore = TranscriptionHistoryStore(directory: dir, maxItems: 500)
        historyStore.append(
            id: "existing-1",
            text: "Item prévio no histórico",
            timestampEpochSeconds: 1_750_000_000
        )
        let historyFile = dir.appendingPathComponent("transcription-history.json")
        let modDateBefore = (try? FileManager.default.attributesOfItem(atPath: historyFile.path)[.modificationDate]) as? Date

        let companionObserver = SharedDarwinObserver(events: [.localCommand]) { _ in
            if store.localControlAction == "start", let reqID = store.localControlRequestID {
                store.clearLocalControl()
                store.companionAckRequestID = reqID
                store.updateCompanionHeartbeat(state: "recording", macReachable: true, modelName: "Parakeet Ultra")
                SharedDarwinBridge.post(.companionStateChanged)
            } else if store.localControlAction == "stop", let reqID = store.localControlRequestID {
                store.clearLocalControl()
                store.completedResultLatencyMs = 82
                store.completedResultRequestID = reqID
                store.completedResultText = "Texto colado no check sem perder foco"
                store.updateCompanionHeartbeat(state: "ready", macReachable: true, modelName: "Parakeet Ultra")
                SharedDarwinBridge.post(.resultReady)
            }
        }
        defer { _ = companionObserver }

        var inserted: [String] = []
        var completedTextStillPresentDuringInsert = false
        let controller = KeyboardSessionController(
            store: store,
            historyStore: historyStore,
            client: MockRemoteClient(),
            onInsertText: { text in
                // Garante ordenação paste-first: o resultado só pode ser limpo após a inserção ser disparada.
                completedTextStillPresentDuringInsert = (store.completedResultText == "Texto colado no check sem perder foco")
                inserted.append(text)
            },
            onOpenURL: { _ in }
        )

        controller.onAppear()
        controller.toggleDictation()
        try await Task.sleep(for: .milliseconds(40))
        controller.stopAndInsert()

        for _ in 0..<50 {
            if !inserted.isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertEqual(inserted, ["Texto colado no check sem perder foco"])
        XCTAssertTrue(completedTextStillPresentDuringInsert)
        XCTAssertNil(store.completedResultText)
        XCTAssertNil(store.pendingRequestID)
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(controller.lastText, "Texto colado no check sem perder foco")
        // O consumo local do companion não deve reescrever o arquivo de histórico dentro da extensão de teclado.
        let modDateAfter = (try? FileManager.default.attributesOfItem(atPath: historyFile.path)[.modificationDate]) as? Date
        XCTAssertEqual(modDateBefore, modDateAfter)
    }
}

@MainActor
final class OTAInstallHandoffTests: XCTestCase {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "zspeak.otahandoff.tests.\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    func testOTAInstallHandoffReleasesSessionMarksPendingAndTerminatesAutomatically() async throws {
        let (defaults, suite) = makeDefaults()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-ota-test1-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let store = PairingConfigStore(userDefaults: defaults)
        let retryStore = PendingAudioRetryStore(directory: dir, configStore: store)
        var terminationCount = 0

        let manager = CompanionSessionManager(
            store: store,
            retryStore: retryStore,
            otaHandoffDelayMs: 40,
            shouldScheduleOTANotification: false,
            onTerminateForOTAInstall: {
                terminationCount += 1
            }
        )

        manager.beginMonitoringSystemOTAInstall(version: "1.0.94", build: 194)

        XCTAssertEqual(store.pendingOTAInstallVersion, "1.0.94")
        XCTAssertEqual(store.pendingOTAInstallBuild, 194)
        XCTAssertFalse(manager.isBackgroundSessionActive)

        for _ in 0..<25 {
            if terminationCount > 0 { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        XCTAssertEqual(terminationCount, 1)
    }

    func testCancelPendingOTAInstallAbortsAutomaticTermination() async throws {
        let (defaults, suite) = makeDefaults()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-ota-test2-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let store = PairingConfigStore(userDefaults: defaults)
        let retryStore = PendingAudioRetryStore(directory: dir, configStore: store)
        var terminationCount = 0

        let manager = CompanionSessionManager(
            store: store,
            retryStore: retryStore,
            otaHandoffDelayMs: 50,
            shouldScheduleOTANotification: false,
            onTerminateForOTAInstall: {
                terminationCount += 1
            }
        )

        manager.beginMonitoringSystemOTAInstall(version: "1.0.94", build: 194)
        manager.cancelPendingOTAInstall()

        // Aguarda além da janela de handoff (50ms) encerrando cedo se houver falha.
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(90))
        while terminationCount == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertEqual(terminationCount, 0)
        XCTAssertEqual(store.pendingOTAInstallBuild, 0)
        XCTAssertEqual(manager.otaInstallStage, .idle)
    }
}

// MARK: - Testes do Motor Local (Parakeet Ultra no iPhone)

private actor MockLocalEngineState {
    var installed = false
    var loaded = false
    var diskBytes: Int64 = 0
    var downloadError: Error?
    var transcribeResult = "olá z peak na porta oito mil e oitenta"
    var previewResults: [String] = []
    var unloadCount = 0
    var loadCount = 0
    var warmUpCount = 0
    var deleteCount = 0
    var transcribeCalls = 0
    var transcribeCompletedCalls = 0
    var downloadDelayMs: UInt64 = 0
    var loadDelayMs: UInt64 = 0
    var transcribeDelayMs: UInt64 = 0

    func setInstalled(_ v: Bool, loaded: Bool = false, bytes: Int64 = 632_000_000) {
        self.installed = v
        self.loaded = loaded
        self.diskBytes = v ? bytes : 0
    }

    func setDownloadError(_ error: Error?) { downloadError = error }
    func setTranscribeResult(_ text: String) { transcribeResult = text }
    func setDownloadDelayMs(_ ms: UInt64) { downloadDelayMs = ms }
    func setLoadDelayMs(_ ms: UInt64) { loadDelayMs = ms }
    func setTranscribeDelayMs(_ ms: UInt64) { transcribeDelayMs = ms }

    func markDownloaded() {
        installed = true
        loaded = true
        diskBytes = 632_000_000
    }

    func loadFromDisk() -> Bool {
        guard installed else { return false }
        loaded = true
        loadCount += 1
        return true
    }

    func recordWarmUp() {
        if loaded {
            warmUpCount += 1
        }
    }

    func unload() {
        if loaded {
            loaded = false
            unloadCount += 1
        }
    }

    func delete() {
        installed = false
        loaded = false
        diskBytes = 0
        deleteCount += 1
    }

    func nextTranscription() -> String {
        transcribeCalls += 1
        return transcribeResult
    }

    func recordTranscribeCompleted() {
        transcribeCompletedCalls += 1
    }
}

private final class MockLocalASREngine: LocalASREngineProtocol, @unchecked Sendable {
    let modelDisplayName = "Parakeet Ultra"
    let state = MockLocalEngineState()

    func isModelInstalled() async -> Bool { await state.installed }
    func isModelLoaded() async -> Bool { await state.loaded }
    func modelDiskSizeBytes() async -> Int64 { await state.diskBytes }

    func downloadAndLoad(onProgress: @escaping @Sendable (LocalModelProgress) -> Void) async throws {
        onProgress(LocalModelProgress(fractionCompleted: 0.05, phase: .listing))
        let delay = await state.downloadDelayMs
        if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
        if let err = await state.downloadError {
            throw err
        }
        onProgress(LocalModelProgress(fractionCompleted: 0.55, phase: .downloading(completedFiles: 2, totalFiles: 4)))
        onProgress(LocalModelProgress(fractionCompleted: 0.90, phase: .compiling(modelName: "Encoder")))
        await state.markDownloaded()
        onProgress(LocalModelProgress(fractionCompleted: 1.0, phase: .compiling(modelName: "Encoder")))
    }

    func loadFromDiskIfInstalled() async throws -> Bool {
        let delay = await state.loadDelayMs
        if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
        return await state.loadFromDisk()
    }

    func warmUpIfLoaded() async {
        await state.recordWarmUp()
    }

    func unloadFromMemory() async {
        await state.unload()
    }

    func deleteModelFromDisk() async throws {
        await state.delete()
    }

    func transcribeFinal(_ samples: [Float]) async throws -> String {
        let delay = await state.transcribeDelayMs
        if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
        let text = await state.nextTranscription()
        await state.recordTranscribeCompleted()
        return text
    }

    func makeLivePreviewTranscriber() async throws -> (@Sendable ([Float]) async throws -> String) {
        let st = state
        return { _ in
            await st.transcribeResult
        }
    }
}

final class LocalSpeechPipelineAndNormalizerTests: XCTestCase {
    func testPCM16RoundTripDecodeMatchesNormalizedRange() {
        let original: [Float] = [0.0, 0.5, -0.5, 1.0, -1.0]
        let encoded = PCM16AudioEncoder.encodePCM16LE(original)
        let decoded = PCM16AudioEncoder.decodePCM16LE(encoded)
        XCTAssertEqual(decoded.count, original.count)
        for (a, b) in zip(original, decoded) {
            XCTAssertEqual(a, b, accuracy: 0.001)
        }
    }

    func testTrimmerAndConditionerStripSilenceAndPreserveSpeech() {
        let silence = [Float](repeating: 0, count: 8_000)
        var speech = [Float](repeating: 0, count: 16_000)
        for i in speech.indices {
            speech[i] = 0.04 * sin(Float(i) * 0.1)
        }
        let combined = silence + speech + silence
        let prepared = LocalASRAudioPreparer.prepareFinal(combined)
        XCTAssertNotNil(prepared)
        XCTAssertGreaterThanOrEqual(prepared?.count ?? 0, 16_000)
        XCTAssertLessThan(prepared?.count ?? Int.max, combined.count + 16_000)

        XCTAssertNil(LocalASRAudioPreparer.prepareFinal(silence))
    }

    func testPTBRNormalizerConvertsNumbersAndProtectsTechnicalLiterals() {
        XCTAssertEqual(
            IOSPTBRTextNormalizer.normalize("subiu na porta oito mil e oitenta e cinquenta por cento ok"),
            "Subiu na porta 8080 e 50% ok"
        )
        XCTAssertEqual(
            IOSPTBRTextNormalizer.normalize("pi vale três vírgula quatorze e acesse https://zspeak.app/vinte"),
            "Pi vale 3,14 e acesse https://zspeak.app/vinte"
        )
    }
}

@MainActor
final class IOSVocabularyStoreTests: XCTestCase {
    func testSeedsDefaultsCrudAndLongestAliasProtection() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zspeak-vocab-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = IOSVocabularyStore(baseDirectory: dir)
        XCTAssertTrue(store.entries.contains { $0.term == "zspeak" })
        XCTAssertEqual(store.applyReplacements(to: "abra o z peak agora"), "abra o zspeak agora")
        XCTAssertEqual(
            store.applyReplacements(to: "veja https://example.com/z-peak/status"),
            "veja https://example.com/z-peak/status"
        )

        store.addEntry(term: "Antigravity", aliasesText: "anti gravity, antigravidade", prepend: true)
        XCTAssertEqual(store.entries.first?.term, "Antigravity")
        XCTAssertEqual(store.applyReplacements(to: "rode no antigravidade"), "rode no Antigravity")

        let addedID = store.entries.first!.id
        store.toggleEntry(id: addedID)
        XCTAssertEqual(store.applyReplacements(to: "rode no antigravidade"), "rode no antigravidade")

        store.updateEntry(id: addedID, term: "Antigravity Pro", aliasesText: "antigravidade", isEnabled: true)
        XCTAssertEqual(store.applyReplacements(to: "rode no antigravidade"), "rode no Antigravity Pro")

        store.deleteEntry(id: addedID)
        XCTAssertFalse(store.entries.contains { $0.id == addedID })

        if let zspeak = store.entries.first(where: { $0.term == "zspeak" }) {
            store.deleteEntry(id: zspeak.id)
        }
        XCTAssertFalse(store.entries.contains { $0.term == "zspeak" })
        // Reload não ressuscita termo deletado pelo usuário.
        let reloaded = IOSVocabularyStore(baseDirectory: dir)
        XCTAssertFalse(reloaded.entries.contains { $0.term == "zspeak" })
        // Restaurar padrões recupera apenas o que falta.
        let restoredCount = reloaded.restoreMissingDefaults()
        XCTAssertEqual(restoredCount, 1)
        XCTAssertTrue(reloaded.entries.contains { $0.term == "zspeak" })
    }

    func testHistoryAndVocabularyPersistenceAvoidsProtectionNone() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zspeak-protection-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let history = TranscriptionHistoryStore(directory: dir)
        history.append(id: "p-1", text: "Segredo local", timestampEpochSeconds: 1_700_000_000.0)
        let historyURL = dir.appendingPathComponent("transcription-history.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: historyURL.path))
        if let historyProtection = try FileManager.default.attributesOfItem(atPath: historyURL.path)[.protectionKey] as? FileProtectionType {
            XCTAssertNotEqual(historyProtection, .none)
            XCTAssertEqual(historyProtection, .completeUntilFirstUserAuthentication)
        }

        let vocabDir = dir.appendingPathComponent("vocab")
        let vocab = IOSVocabularyStore(baseDirectory: vocabDir)
        vocab.addEntry(term: "Protegido", aliasesText: "prot")
        // Novo store executa ioQueue.sync {} garantindo persistência concluída sem sleep.
        let flushed = IOSVocabularyStore(baseDirectory: vocabDir)
        XCTAssertTrue(flushed.entries.contains { $0.term == "Protegido" })
        let vocabURL = vocabDir.appendingPathComponent("vocabulary.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: vocabURL.path))
        if let vocabProtection = try FileManager.default.attributesOfItem(atPath: vocabURL.path)[.protectionKey] as? FileProtectionType {
            XCTAssertNotEqual(vocabProtection, .none)
            XCTAssertEqual(vocabProtection, .completeUntilFirstUserAuthentication)
        }
    }
}

final class LocalLiveTranscriptionSessionTests: XCTestCase {
    func testCommitsAt12SecondsUsingQuietestCutAndDrainsBeforeFinish() async {
        actor CaptureState {
            var calls = 0
            var updates: [LocalLiveTranscriptionUpdate] = []
            func nextCall() -> Int {
                calls += 1
                return calls
            }
            func addUpdate(_ u: LocalLiveTranscriptionUpdate) {
                updates.append(u)
            }
        }
        let capture = CaptureState()

        let session = LocalLiveTranscriptionSession(
            transcribePreview: { _ in
                let idx = await capture.nextCall()
                if idx == 1 { return "primeira janela" }
                if idx == 2 { return "bloco confirmado" }
                return "cauda atual"
            },
            onUpdate: { update in
                Task { await capture.addUpdate(update) }
            }
        )

        // Envia 1,5 s para disparar a primeira prévia.
        let activeChunk = [Float](repeating: 0.2, count: 24_000)
        await session.append(activeChunk)
        try? await waitUntil("primeira prévia publicada") {
            await capture.updates.contains { $0.text == "primeira janela" }
        }

        // Envia silêncio entre 8s..12s e mais áudio para cruzar a janela de 12s.
        let middleActive = [Float](repeating: 0.2, count: 108_000)
        let quietBand = [Float](repeating: 0.001, count: 32_000)
        let tail = [Float](repeating: 0.2, count: 40_000)
        await session.append(middleActive + quietBand + tail)
        try? await waitUntil("commit do bloco de 12s e cauda publicados") {
            await capture.updates.contains { $0.text == "bloco confirmado cauda atual" }
        }

        let finalPreview = await session.finish()
        XCTAssertEqual(finalPreview, "bloco confirmado cauda atual")
    }

    func testCommitCutIndexFindsQuietestRegionBetweenSearchBounds() {
        var samples = [Float](repeating: 0.5, count: 16 * 16_000)
        let quietCenter = 10 * 16_000
        for i in (quietCenter - 3_000)..<(quietCenter + 3_000) {
            samples[i] = 0.001
        }
        let cut = LocalLiveTranscriptionSession.commitCutIndex(
            samples: samples,
            searchStart: 8 * 16_000,
            windowSize: 3_840,
            searchEnd: 12 * 16_000
        )
        XCTAssertGreaterThan(cut, 9 * 16_000)
        XCTAssertLessThan(cut, 11 * 16_000)
    }
}

@MainActor
final class LocalCompanionAndKeyboardTests: XCTestCase {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "zspeak.local.tests.\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    func testPendingAudioAndOlderHistorySurviveNewRecordingsAndAccountChanges() throws {
        let (defaults, suite) = makeDefaults()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        let account = CloudAccountStore(userDefaults: defaults, tokenStorage: InMemoryCloudTokenStorage())
        let user = CloudUserProfile(id: "a", email: "a@example.com", name: "A", createdAt: "2026-11-30T10:00:00Z")
        account.saveAuthSession(token: "token-a", user: user)
        let config = PairingConfigStore(userDefaults: defaults)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        config.pendingRetryRequestID = "primeiro"
        try Data([1, 0]).write(to: dir.appendingPathComponent("pending-retry.pcm"))
        let retry = PendingAudioRetryStore(directory: dir, configStore: config, cloudAccountStore: account)
        retry.save(pcmData: Data([2, 0]), requestId: "segundo", durationSeconds: 1)
        XCTAssertEqual(retry.load(ifMatching: "primeiro"), Data([1, 0]))
        XCTAssertEqual(retry.load(ifMatching: "segundo"), Data([2, 0]))
        account.clearSession()
        XCTAssertFalse(retry.hasPendingAudio)
        retry.clear(ifMatching: "segundo")
        account.saveAuthSession(token: "token-a", user: user)
        retry.clear(ifMatching: "primeiro")
        XCTAssertEqual(retry.metadata?.requestId, "segundo")

        let history = TranscriptionHistoryStore(directory: dir, maxItems: 1)
        let id = UUID().uuidString.lowercased()
        history.append(id: id, text: "Pendente", timestampEpochSeconds: 1)
        history.append(text: "Segundo", timestampEpochSeconds: 2, preservingIDs: [id])
        XCTAssertEqual(history.page(offset: 0, limit: 10).items.map(\.text), ["Segundo", "Pendente"])
        history.append(text: "Terceiro", timestampEpochSeconds: 3)
        XCTAssertEqual(history.page(offset: 0, limit: 10).items.map(\.text), ["Terceiro"])
    }

    func testSilentCompletionAndDifferentDocumentRequireNoAutomaticInsertion() async throws {
        let (defaults, suite) = makeDefaults()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            if FileManager.default.fileExists(atPath: dir.path) { try? FileManager.default.removeItem(at: dir) }
        }
        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .local
        store.localModelInstalled = true
        store.autoRecordOnOpen = false
        store.lastText = "Anterior"
        store.updateCompanionHeartbeat(state: "ready", macReachable: true, modelName: "Parakeet Ultra")
        let retry = PendingAudioRetryStore(directory: dir, configStore: store)
        retry.save(pcmData: Data([1, 0]), requestId: "anterior", durationSeconds: 1)
        var inserted: [String] = []
        var document = UUID()
        let controller = KeyboardSessionController(
            store: store, retryStore: retry, historyStore: TranscriptionHistoryStore(directory: dir),
            client: MockRemoteClient(), onInsertText: { inserted.append($0) }, onOpenURL: { _ in },
            documentIdentifier: { document }
        )
        controller.toggleDictation()
        guard case .recording(let firstID) = controller.state else { return XCTFail("Gravação não iniciou") }
        controller.stopAndInsert()
        store.completeWithoutSpeech(requestId: firstID)
        for _ in 0..<20 {
            if controller.state == .idle { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(store.lastText, "Anterior")
        XCTAssertEqual(retry.metadata?.requestId, "anterior")
        controller.toggleDictation()
        guard case .recording(let secondID) = controller.state else { return XCTFail("Nova gravação não iniciou") }
        controller.stopAndInsert()
        document = UUID()
        store.completedResultRequestID = secondID
        store.completedResultText = "Rascunho"
        for _ in 0..<20 {
            if case .readyToInsert = controller.state { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(inserted.isEmpty)
        XCTAssertEqual(controller.state, .readyToInsert(text: "Rascunho", latencyMs: nil))
        controller.confirmInsertDraft()
        XCTAssertEqual(inserted, ["Rascunho"])
    }

    func testRemoteSampleLimitStopsAtBoundaryOnlyOnce() throws {
        XCTAssertEqual(BackgroundAudioRecorder.remoteSampleLimit, 9_600_000)
        let accumulator = SampleAccumulator()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 128))
        buffer.frameLength = 128
        buffer.floatChannelData?[0].initialize(repeating: 0.1, count: 128)
        let reached = expectation(description: "Limite de áudio")
        reached.assertForOverFulfill = true
        accumulator.beginCapture(sampleLimit: 97) { reached.fulfill() }
        accumulator.append(buffer: buffer)
        accumulator.append(buffer: buffer)
        XCTAssertEqual(accumulator.finishCapture().count, 97)
        wait(for: [reached], timeout: 0.1)
    }

    func testCloudBatchesUseEncodedBytesAndNeverSplitText() throws {
        let texts = (0..<7).map { i in CloudTranscriptionDTO(
            id: UUID().uuidString, text: String(repeating: "á/\"😃", count: 20) + String(i),
            recordedAt: "2026-11-30T09:00:00.000Z", modelName: "Ultra", updatedAt: "2026-11-30T09:00:00.000Z"
        ) }
        let request = CloudSyncPushRequest(transcriptions: texts)
        let batches = try request.batches(maxBytes: 1_000)
        XCTAssertGreaterThan(batches.count, 1)
        XCTAssertEqual(batches.flatMap(\.transcriptions), texts)
        for batch in batches { XCTAssertLessThanOrEqual(try JSONEncoder().encode(batch).count, 1_000) }
        XCTAssertThrowsError(try request.batches(maxBytes: 100))
    }

    func testHistoryDoesNotResurrectDeletedTextOrDeleteIndependentRepetition() {
        let deleted = TranscriptionHistoryItem(id: "A", text: "Mesma fala", timestampEpochSeconds: 10,
                                               updatedAtEpochSeconds: 20, deletedAtEpochSeconds: 20)
        let stale = TranscriptionHistoryItem(id: "A", text: "Mesma fala", timestampEpochSeconds: 10,
                                             processingMs: 100, updatedAtEpochSeconds: 19)
        let independent = TranscriptionHistoryItem(id: "B", text: "Mesma fala", timestampEpochSeconds: 11)
        let result = TranscriptionHistoryStore.mergeUniqueNewestFirst(existing: [deleted], incoming: [stale, independent])
        XCTAssertEqual(result, [independent, deleted])
        XCTAssertEqual(TranscriptionHistoryStore.mergeUniqueNewestFirst(existing: [stale], incoming: [deleted]), [deleted])
    }

    func testCompanionDownloadsRetriesAndUnloadsOnSleepAndMemoryWarning() async throws {
        let (defaults, suite) = makeDefaults()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-local-comp-\(UUID().uuidString)")
        let vocabDir = dir.appendingPathComponent("vocab")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let store = PairingConfigStore(userDefaults: defaults)
        XCTAssertEqual(store.transcriptionEngineMode, .local)
        let retryStore = PendingAudioRetryStore(directory: dir, configStore: store)
        let vocabStore = IOSVocabularyStore(baseDirectory: vocabDir)
        let engine = MockLocalASREngine()

        let manager = CompanionSessionManager(
            store: store,
            retryStore: retryStore,
            localEngine: engine,
            vocabularyStore: vocabStore,
            shouldScheduleOTANotification: false
        )

        XCTAssertNil(manager.pairingConfig)
        XCTAssertEqual(manager.engineMode, .local)
        XCTAssertEqual(manager.localModelStatus, .notDownloaded)

        manager.downloadLocalModel()
        for _ in 0..<40 {
            if manager.localModelStatus.isReady { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(manager.localModelStatus.isReady)
        XCTAssertTrue(store.localModelInstalled)
        XCTAssertTrue(store.localModelLoaded)
        XCTAssertTrue(manager.canActivateBackgroundSession)

        // Simula áudio salvo pendente e testa retry 100% local (sem pairingConfig).
        var speech = [Float](repeating: 0, count: 16_000)
        for i in speech.indices {
            speech[i] = 0.25 * sin(Float(i) * 0.08)
        }
        let pcm = PCM16AudioEncoder.encodePCM16LE(speech)
        retryStore.save(pcmData: pcm, requestId: "local-req-1", durationSeconds: 1.0)
        manager.retryPendingTranscription()

        for _ in 0..<40 {
            if store.completedResultRequestID == "local-req-1" { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(store.completedResultRequestID, "local-req-1")
        XCTAssertEqual(store.completedResultText, "Olá zspeak na porta 8080")
        XCTAssertFalse(retryStore.hasPendingAudio)

        // Descarrega da RAM ao entrar em economia de bateria.
        manager.deactivateBackgroundSession(reason: .idleTimeout)
        for _ in 0..<40 {
            if !store.localModelLoaded { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        let unloadCountAfterSleep = await engine.state.unloadCount
        XCTAssertEqual(unloadCountAfterSleep, 1)
        XCTAssertTrue(store.localModelInstalled)
        XCTAssertFalse(store.localModelLoaded)

        // Recarrega e verifica que MemoryWarning descarrega quando ocioso.
        await manager.loadLocalModelIntoMemory()
        XCTAssertTrue(store.localModelLoaded)
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        for _ in 0..<40 {
            if !store.localModelLoaded { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        let unloadCountAfterMemWarn = await engine.state.unloadCount
        XCTAssertEqual(unloadCountAfterMemWarn, 2)

        // Deep link de vocabulário e remoção do modelo.
        manager.handleIncomingURL(URL(string: "zspeak://vocabulary")!)
        XCTAssertTrue(manager.shouldPresentVocabularySheet)

        await manager.deleteLocalModel()
        XCTAssertEqual(manager.localModelStatus, .notDownloaded)
        XCTAssertFalse(store.localModelInstalled)
    }

    func testKeyboardInLocalModeWorksOfflineWithoutPairingAndPromptsDownloadWhenMissing() async throws {
        let (defaults, suite) = makeDefaults()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-local-kbd-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let store = PairingConfigStore(userDefaults: defaults)
        store.autoRecordOnOpen = false
        store.localModelInstalled = false
        let historyStore = TranscriptionHistoryStore(directory: dir)
        let client = MockRemoteClient()

        var insertedTexts: [String] = []
        var openedURLs: [URL] = []

        let controller = KeyboardSessionController(
            store: store,
            historyStore: historyStore,
            client: client,
            onInsertText: { insertedTexts.append($0) },
            onOpenURL: { openedURLs.append($0) }
        )

        // Nunca entra em .unpaired no modo local; solicita download se modelo ausente.
        controller.onAppear()
        XCTAssertEqual(controller.engineMode, .local)
        XCTAssertEqual(controller.routeBadge, "iPhone")
        XCTAssertEqual(controller.state, .idle)
        XCTAssertTrue(controller.needsModelDownload)

        controller.toggleDictation()
        XCTAssertEqual(openedURLs.last?.absoluteString, "zspeak://download-model")

        // Após baixar modelo, gravação, prévia ao vivo e inserção rodam 100% locais via App Group/Darwin.
        store.localModelInstalled = true
        store.updateCompanionHeartbeat(state: "ready", macReachable: true, modelName: "Parakeet Ultra")
        controller.onAppear()
        XCTAssertFalse(controller.needsModelDownload)

        let companionObserver = SharedDarwinObserver(events: [.localCommand]) { _ in
            if store.localControlAction == "start", let reqID = store.localControlRequestID {
                store.clearLocalControl()
                store.companionAckRequestID = reqID
                store.updateCompanionHeartbeat(state: "recording", macReachable: true, modelName: "Parakeet Ultra")
                SharedDarwinBridge.post(.companionStateChanged)
                store.livePreviewRequestID = reqID
                store.livePreviewText = "Prévia local"
                SharedDarwinBridge.post(.previewUpdated)
            } else if store.localControlAction == "stop", let reqID = store.localControlRequestID {
                store.clearLocalControl()
                store.completedResultRequestID = reqID
                store.completedResultText = "Texto 100% local no iPhone"
                store.completedResultLatencyMs = 88
                store.updateCompanionHeartbeat(state: "ready", macReachable: true, modelName: "Parakeet Ultra")
                SharedDarwinBridge.post(.resultReady)
            }
        }
        defer { _ = companionObserver }

        controller.toggleDictation()
        for _ in 0..<25 {
            if controller.livePreviewText == "Prévia local" { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(controller.livePreviewText, "Prévia local")

        controller.stopForReview()
        for _ in 0..<30 {
            if !insertedTexts.isEmpty { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        XCTAssertEqual(insertedTexts, ["Texto 100% local no iPhone"])
        XCTAssertEqual(controller.lastLatencyMs, 88)
        let remoteActions = await client.state.actions()
        XCTAssertTrue(remoteActions.isEmpty)
    }

    // MARK: - Conta Multi-Tenant & Sincronização na Nuvem

    func testCloudAccountStorePersistsUserAndTokenWithoutUserDefaultsLeak() throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let tokenStorage = InMemoryCloudTokenStorage()
        let accountStore = CloudAccountStore(userDefaults: defaults, tokenStorage: tokenStorage)
        let user = CloudUserProfile(
            id: UUID().uuidString.lowercased(),
            email: "michelzandonai@gmail.com",
            name: "Michel Zandonai",
            entitlements: ["zspeak-desktop", "zspeak-mobile"],
            createdAt: "2026-11-30T10:00:00Z"
        )

        accountStore.saveAuthSession(token: "secret-bearer-token", user: user)
        accountStore.lastSyncAt = "2026-11-30T10:05:00Z"
        accountStore.lastSyncedUserId = user.id

        XCTAssertEqual(accountStore.token, "secret-bearer-token")
        XCTAssertEqual(accountStore.currentUser, user)
        XCTAssertEqual(accountStore.lastSyncAt, "2026-11-30T10:05:00Z")
        // Token nunca vai para UserDefaults.
        let dict = defaults.persistentDomain(forName: suite) ?? [:]
        XCTAssertFalse(dict.values.contains { String(describing: $0).contains("secret-bearer-token") })

        accountStore.clearSession()
        XCTAssertNil(accountStore.token)
        XCTAssertNil(accountStore.currentUser)
        XCTAssertNil(accountStore.lastSyncAt)
        XCTAssertNil(accountStore.lastSyncedUserId)
    }

    func testIOSVocabularyStoreSyncDeltaTombstoneAndRekeying() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-ios-vocab-sync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = IOSVocabularyStore(baseDirectory: dir)
        store.resetForAccountSwitch(seedDefaults: false)

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let remoteID = UUID()
        let oldDate = formatter.string(from: Date().addingTimeInterval(-3600))
        let newerDate = formatter.string(from: Date().addingTimeInterval(120))

        // Pull traz um termo da nuvem.
        let changed = store.applyRemoteDelta([
            CloudVocabularyDTO(
                id: remoteID.uuidString.lowercased(),
                term: "LangGraph",
                aliases: ["lang graph"],
                weight: 12.0,
                context: "global",
                isEnabled: true,
                createdAt: oldDate,
                updatedAt: oldDate,
                deletedAt: nil
            )
        ], isInitialAccountPull: true)
        XCTAssertTrue(changed)
        XCTAssertEqual(store.entries.count, 1)
        XCTAssertEqual(store.applyReplacements(to: "usando lang graph hoje"), "usando LangGraph hoje")

        // Adiciona termo local e simula rekeying retornado pelo push.
        store.addEntry(term: "Antigravity", aliasesText: "anti gravity")
        guard let localID = store.entries.first(where: { $0.term == "Antigravity" })?.id else {
            return XCTFail("Entrada local não encontrada")
        }
        let canonicalID = UUID()
        store.applyRemoteDelta([], rekeyedIds: [localID.uuidString.lowercased(): canonicalID.uuidString.lowercased()])
        XCTAssertTrue(store.entries.contains { $0.id == canonicalID && $0.term == "Antigravity" })

        // Exclusão local gera tombstone para o sync e remove da lista ativa.
        store.deleteEntry(id: remoteID)
        XCTAssertFalse(store.entries.contains { $0.id == remoteID })
        let syncPayload = store.syncableRecords()
        XCTAssertTrue(syncPayload.contains { $0.id == remoteID.uuidString.lowercased() && $0.deletedAt != nil })

        // Tombstone remoto também remove item local.
        store.applyRemoteDelta([
            CloudVocabularyDTO(
                id: canonicalID.uuidString.lowercased(),
                term: "Antigravity",
                aliases: ["anti gravity"],
                weight: 10.0,
                context: "global",
                isEnabled: true,
                createdAt: oldDate,
                updatedAt: newerDate,
                deletedAt: newerDate
            )
        ])
        XCTAssertTrue(store.entries.isEmpty)
    }

    func testIOSVocabularyStoreInitialPullPreservesCustomAliasesOnDefaultSeedsAndExcludesToxicSeeds() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-ios-vocab-init-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        // Verifica que defaultSeeds não semeia mais termos tóxicos/legados em PT-BR.
        let seedTerms = Set(IOSVocabularyStore.defaultSeeds.map { $0.term.lowercased() })
        for toxic in ["wespeaker", "parakeet tdt", "prompt", "prompts", "wav", "ane", "rtfx", "wer", "cer", "pyannote"] {
            XCTAssertFalse(seedTerms.contains(toxic), "Termo tóxico/legado \(toxic) não deve estar em defaultSeeds")
        }

        let store = IOSVocabularyStore(baseDirectory: dir)
        var mutatedIDs: [UUID] = []
        store.onLocalRecordMutated = { mutatedIDs.append($0) }

        // Usuário adiciona alias customizado em um termo de defaultSeeds (`zspeak`) antes do primeiro login.
        store.addEntry(term: "zspeak", aliasesText: "meu apelido zspeak")
        // E também adiciona alias customizado em `Claude Code` que não veio no pull inicial remoto.
        store.addEntry(term: "Claude Code", aliasesText: "clodicode")

        let remoteZSpeakID = UUID()
        let nowISO = ISO8601DateFormatter().string(from: Date())
        mutatedIDs.removeAll()

        let changed = store.applyRemoteDelta([
            CloudVocabularyDTO(
                id: remoteZSpeakID.uuidString.lowercased(),
                term: "zspeak",
                aliases: ["Zpeak"],
                weight: 10.0,
                context: "global",
                isEnabled: true,
                createdAt: nowISO,
                updatedAt: nowISO,
                deletedAt: nil
            )
        ], isInitialAccountPull: true)

        XCTAssertTrue(changed)
        let zspeakEntry = store.entries.first { $0.term.caseInsensitiveCompare("zspeak") == .orderedSame }
        XCTAssertNotNil(zspeakEntry)
        XCTAssertEqual(zspeakEntry?.id, remoteZSpeakID)
        XCTAssertTrue(zspeakEntry?.aliases.contains("Zpeak") == true)
        XCTAssertTrue(
            zspeakEntry?.aliases.contains("meu apelido zspeak") == true,
            "Alias customizado local em termo de defaultSeeds deve ser preservado no merge inicial"
        )
        XCTAssertTrue(mutatedIDs.contains(remoteZSpeakID), "Merge com alias local extra deve marcar dirty para push")

        // Seed personalizado pelo usuário que não veio da nuvem também sobrevive ao initial pull.
        let claudeEntry = store.entries.first { $0.term.caseInsensitiveCompare("Claude Code") == .orderedSame }
        XCTAssertNotNil(claudeEntry)
        XCTAssertTrue(claudeEntry?.aliases.contains("clodicode") == true)
    }

    func testTranscriptionHistoryStoreSyncMergeTombstoneAndClearOnLogout() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-ios-hist-sync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = TranscriptionHistoryStore(directory: dir)
        let id1 = UUID().uuidString.lowercased()
        let id2 = UUID().uuidString.lowercased()

        store.append(id: id1, text: "Ditando no iPhone", timestampEpochSeconds: 1700000100, sourceApp: "WhatsApp")
        let syncable = store.syncableItems()
        XCTAssertEqual(syncable.count, 1)
        XCTAssertEqual(syncable.first?.id, id1)

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let futureTombstoneDate = formatter.string(from: Date().addingTimeInterval(120))
        store.applyRemoteItems([
            CloudTranscriptionDTO(
                id: id2,
                text: "Transcrito no MacBook",
                recordedAt: "2026-11-30T09:00:00.000Z",
                modelName: "Parakeet Ultra",
                durationSeconds: 2.5,
                processingMs: 90,
                targetAppName: "Xcode",
                origin: "local",
                deviceName: "MacBook Pro",
                devicePlatform: "macos",
                updatedAt: "2026-11-30T09:00:00.000Z",
                deletedAt: nil
            ),
            CloudTranscriptionDTO(
                id: id1,
                text: "Ditando no iPhone",
                recordedAt: "2023-11-14T22:15:00.000Z",
                modelName: "Parakeet Ultra",
                updatedAt: futureTombstoneDate,
                deletedAt: futureTombstoneDate
            )
        ])

        let page = store.page(offset: 0, limit: 20)
        XCTAssertEqual(page.items.map(\.text), ["Transcrito no MacBook"])

        store.clearAll()
        XCTAssertFalse(store.hasItems)
    }

    func testCompanionSessionManagerCloudLoginSyncAccountSwitchIsolationAndOTA() async throws {
        let (defaults, suite) = makeDefaults()
        let vocabDir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-mgr-vocab-\(UUID().uuidString)")
        let histDir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-mgr-hist-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: vocabDir)
            try? FileManager.default.removeItem(at: histDir)
        }

        let store = PairingConfigStore(userDefaults: defaults)
        let retryStore = PendingAudioRetryStore(directory: histDir, configStore: store)
        let historyStore = TranscriptionHistoryStore(directory: histDir)
        let vocabStore = IOSVocabularyStore(baseDirectory: vocabDir)
        let accountStore = CloudAccountStore(userDefaults: defaults, tokenStorage: InMemoryCloudTokenStorage())
        let mockCloud = MockCloudSyncClient()

        let userA = CloudUserProfile(
            id: UUID().uuidString.lowercased(),
            email: "michelzandonai@gmail.com",
            name: "Michel",
            entitlements: ["zspeak-desktop", "zspeak-mobile"],
            createdAt: "2026-11-30T10:00:00Z"
        )
        let userB = CloudUserProfile(
            id: UUID().uuidString.lowercased(),
            email: "outro@example.com",
            name: "Outro",
            entitlements: ["zspeak-desktop", "zspeak-mobile"],
            createdAt: "2026-11-30T10:00:00Z"
        )
        await mockCloud.seedAccount(
            email: userA.email,
            user: userA,
            token: "tok-a",
            vocab: [
                CloudVocabularyDTO(
                    id: UUID().uuidString.lowercased(),
                    term: "Fastlane",
                    aliases: ["fast lane"],
                    isEnabled: true,
                    updatedAt: "2026-11-30T10:00:00.000Z"
                )
            ],
            transcriptions: [
                CloudTranscriptionDTO(
                    id: UUID().uuidString.lowercased(),
                    text: "Historico da conta A",
                    recordedAt: "2026-11-30T10:01:00.000Z",
                    modelName: "Parakeet Ultra",
                    updatedAt: "2026-11-30T10:01:00.000Z"
                )
            ]
        )
        await mockCloud.seedAccount(
            email: userB.email,
            user: userB,
            token: "tok-b",
            vocab: [
                CloudVocabularyDTO(
                    id: UUID().uuidString.lowercased(),
                    term: "Terraform",
                    aliases: [],
                    isEnabled: true,
                    updatedAt: "2026-11-30T10:02:00.000Z"
                )
            ],
            transcriptions: []
        )
        await mockCloud.setOTARelease(RemoteOTAReleaseInfo(
            ok: true,
            version: "9.9.9",
            build: 999,
            publishedAt: "2026-11-30T12:00:00Z",
            notes: "Nova versao OTA",
            ios: RemoteOTAIOSInfo(
                version: "9.9.9",
                build: 999,
                manifestUrl: "https://zspeak.barberon.zandonais.com:8444/ota/t/manifest.plist",
                installUrl: "itms-services://?action=download-manifest&url=https://zspeak.barberon.zandonais.com:8444/ota/t/manifest.plist",
                pageUrl: "https://zspeak.barberon.zandonais.com:8444/ota/t/"
            ),
            android: nil
        ))

        let manager = CompanionSessionManager(
            store: store,
            retryStore: retryStore,
            historyStore: historyStore,
            cloudAccountStore: accountStore,
            cloudSyncClient: mockCloud,
            localEngine: MockLocalASREngine(),
            vocabularyStore: vocabStore,
            enableRemotePollFallback: false,
            shouldScheduleOTANotification: false,
            currentAppVersion: "1.0.96",
            currentAppBuild: 196,
            onTerminateForOTAInstall: {}
        )

        // Login na conta A baixa vocabulário e histórico de A + checa OTA mesmo sem Mac pareado.
        try await manager.cloudLogin(email: userA.email, password: "Password123")
        XCTAssertTrue(manager.isCloudAuthenticated)
        XCTAssertEqual(vocabStore.entries.map(\.term), ["Fastlane"])
        XCTAssertEqual(historyStore.page(offset: 0, limit: 10).items.map(\.text), ["Historico da conta A"])

        await manager.checkForUpdates(force: true)
        XCTAssertEqual(manager.availableUpdate?.ios?.version, "9.9.9")

        // Adiciona novo termo local e verifica sync push para conta A.
        vocabStore.addEntry(term: "Parakeet Ultra", aliasesText: "paraquit ultra")
        await manager.syncCloudNow(userInitiated: true)
        let pushedVocabA = await mockCloud.vocab(for: "tok-a")
        XCTAssertTrue(pushedVocabA.contains { $0.term == "Parakeet Ultra" })

        // Sair antes do envio deve isolar o conteúdo sem descartar a alteração pendente.
        let offlineID = UUID().uuidString.lowercased()
        historyStore.append(id: offlineID, text: "Alteração pendente de A")
        accountStore.markHistoryDirty(offlineID)
        vocabStore.addEntry(term: "LocalSomenteA", aliasesText: "só em a")
        await manager.cloudLogout()
        XCTAssertFalse(manager.isCloudAuthenticated)
        XCTAssertTrue(vocabStore.entries.isEmpty)
        XCTAssertFalse(historyStore.hasItems)

        try await manager.cloudLogin(email: userB.email, password: "Password123")
        XCTAssertEqual(vocabStore.entries.map(\.term), ["Terraform"])
        XCTAssertFalse(historyStore.hasItems)
        let pushedVocabB = await mockCloud.vocab(for: "tok-b")
        XCTAssertFalse(pushedVocabB.contains { $0.term == "Fastlane" || $0.term == "Parakeet Ultra" || $0.term == "LocalSomenteA" })
        await manager.cloudLogout()
        try await manager.cloudLogin(email: userA.email, password: "Password123")
        XCTAssertTrue(historyStore.page(offset: 0, limit: 10).items.contains { $0.id == offlineID })
        let restored = await mockCloud.lastPushedTranscriptions
        XCTAssertTrue(restored.contains { $0.id == offlineID })
        XCTAssertTrue(vocabStore.entries.contains { $0.term == "LocalSomenteA" })
        XCTAssertTrue(accountStore.dirtyHistoryIDs.isEmpty)
    }

    func testCloudSyncPaginationDirtyFlag401NoWipeChangePassword400AndInviteCode() async throws {
        let (defaults, suite) = makeDefaults()
        let vocabDir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-pag-vocab-\(UUID().uuidString)")
        let histDir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-pag-hist-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: vocabDir)
            try? FileManager.default.removeItem(at: histDir)
        }

        let store = PairingConfigStore(userDefaults: defaults, tokenStorage: InMemoryPairingTokenStorage())
        let retryStore = PendingAudioRetryStore(directory: histDir, configStore: store)
        let historyStore = TranscriptionHistoryStore(directory: histDir)
        let vocabStore = IOSVocabularyStore(baseDirectory: vocabDir)
        let accountStore = CloudAccountStore(userDefaults: defaults, tokenStorage: InMemoryCloudTokenStorage())
        let mockCloud = MockCloudSyncClient()
        await mockCloud.setRequiredInviteCode("ZSPEAK-2026")

        let manager = CompanionSessionManager(
            store: store,
            retryStore: retryStore,
            historyStore: historyStore,
            cloudAccountStore: accountStore,
            cloudSyncClient: mockCloud,
            localEngine: MockLocalASREngine(),
            vocabularyStore: vocabStore,
            enableRemotePollFallback: false,
            shouldScheduleOTANotification: false,
            currentAppVersion: "1.0.103",
            currentAppBuild: 203,
            onTerminateForOTAInstall: {}
        )

        // 1) Cadastro sem inviteCode deve falhar com registrationClosed; com inviteCode válido cria conta.
        do {
            try await manager.cloudRegister(name: "Michel", email: "invite@zspeak.app", password: "Password123", inviteCode: nil)
            XCTFail("Esperava CloudAPIError.registrationClosed sem inviteCode")
        } catch CloudAPIError.registrationClosed {
            // esperado
        }

        let remotePage1Id = UUID().uuidString.lowercased()
        let remotePage2Id = UUID().uuidString.lowercased()
        await mockCloud.setPagedPullResponses([
            CloudSyncPullResponse(
                ok: true,
                serverTime: "2026-12-09T04:00:00.000Z",
                nextCursor: "v1.ios-page-1",
                hasMore: true,
                vocabulary: [],
                transcriptions: [
                    CloudTranscriptionDTO(
                        id: remotePage1Id,
                        text: "Item remoto página 1",
                        recordedAt: "2026-12-09T03:50:00.000Z",
                        modelName: "Parakeet Ultra",
                        updatedAt: "2026-12-09T03:50:00.000Z"
                    )
                ],
                correctionPrompts: [],
                preferences: nil
            ),
            CloudSyncPullResponse(
                ok: true,
                serverTime: "2026-12-09T04:00:01.000Z",
                nextCursor: "v1.ios-page-2",
                hasMore: false,
                vocabulary: [],
                transcriptions: [
                    CloudTranscriptionDTO(
                        id: remotePage2Id,
                        text: "Item remoto página 2",
                        recordedAt: "2026-12-09T03:55:00.000Z",
                        modelName: "Parakeet Ultra",
                        updatedAt: "2026-12-09T03:55:00.000Z"
                    )
                ],
                correctionPrompts: [],
                preferences: nil
            ),
        ])

        try await manager.cloudRegister(
            name: "Michel",
            email: "invite@zspeak.app",
            password: "Password123",
            inviteCode: "ZSPEAK-2026"
        )
        let lastInvite = await mockCloud.lastInviteCode
        XCTAssertEqual(lastInvite, "ZSPEAK-2026")
        XCTAssertEqual(accountStore.lastSyncCursor, "v1.ios-page-2")
        let allAfterPaginatedPull = historyStore.page(offset: 0, limit: 10).items.map(\.text)
        XCTAssertTrue(allAfterPaginatedPull.contains("Item remoto página 1"))
        XCTAssertTrue(allAfterPaginatedPull.contains("Item remoto página 2"))

        // 2) Dirty-flag envia item local mesmo com timestamp antigo (clock skew offline).
        let offlineId = UUID().uuidString.lowercased()
        historyStore.append(
            id: offlineId,
            text: "Ditado offline com relógio atrasado",
            timestampEpochSeconds: 1_700_000_000
        )
        accountStore.markHistoryDirty(offlineId)
        await manager.syncCloudNow(userInitiated: true)
        let pushedTrans = await mockCloud.lastPushedTranscriptions
        XCTAssertTrue(pushedTrans.contains { $0.id == offlineId })
        XCTAssertTrue(accountStore.dirtyHistoryIDs.isEmpty)

        // 3) change-password 400 (senha atual errada) NÃO derruba sessão nem apaga dados!
        await mockCloud.setChangePasswordError(CloudAPIError.invalidCurrentPassword("Senha atual incorreta"))
        do {
            try await manager.cloudChangePassword(current: "Errada1", new: "NovaSenha123", revokeOthers: false)
            XCTFail("Esperava invalidCurrentPassword")
        } catch CloudAPIError.invalidCurrentPassword {
            XCTAssertTrue(manager.isCloudAuthenticated)
            XCTAssertFalse(manager.isCloudSessionExpired)
            XCTAssertTrue(historyStore.hasItems)
        }

        // 4) HTTP 401 no sync marca sessão expirada e PRESERVA 100% do vocabulário e histórico locais (ZERO wipe!).
        vocabStore.addEntry(term: "Antigravity", aliasesText: "anti-gravity")
        await mockCloud.setForceUnauthenticatedOnSync(true)
        await manager.syncCloudNow(userInitiated: true)
        XCTAssertTrue(manager.isCloudSessionExpired)
        XCTAssertFalse(manager.isCloudAuthenticated)
        XCTAssertNotNil(manager.cloudUser)
        XCTAssertTrue(vocabStore.entries.contains { $0.term == "Antigravity" })
        XCTAssertTrue(historyStore.hasItems)
        XCTAssertFalse(accountStore.dirtyVocabularyIDs.isEmpty)
    }

    func testKeyboardStartsInlineViaRemoteBridgeWithoutOpeningAppWhenReady() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults, tokenStorage: InMemoryPairingTokenStorage())
        store.transcriptionEngineMode = .remote
        store.save(PairingConfig(baseURL: "https://zspeak.barberon.zandonais.com:8444", token: "tok-inline"))
        store.autoRecordOnOpen = false

        let client = MockRemoteClient()
        var openedURLs: [URL] = []
        let controller = KeyboardSessionController(
            store: store,
            client: client,
            onInsertText: { _ in },
            onOpenURL: { openedURLs.append($0) }
        )

        controller.onAppear()
        try await Task.sleep(for: .milliseconds(40))
        controller.toggleDictation()
        for _ in 0..<25 {
            if case .recording = controller.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        guard case .recording = controller.state else {
            return XCTFail("Esperado .recording inline via bridge pronto; atual: \(controller.state)")
        }
        XCTAssertTrue(openedURLs.isEmpty, "Não deve redirecionar para o app/Configurações quando o bridge está pronto")
    }

    func testReturnFromAppWithRecreatedExtensionAndNewDocumentIdentifierAutoInsertsViaSafeBuffer() async throws {
        let (defaults, suite) = makeDefaults()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-return-buf-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .local
        store.localModelInstalled = true
        store.autoRecordOnOpen = false
        store.pendingRequestID = "req-from-app"
        store.publishCompletedResult(
            requestId: "req-from-app",
            text: "tudo bem",
            latencyMs: 185
        )

        var inserted: [String] = []
        var hostContextBeforeCursor: String? = nil
        let buffer = KeyboardTextInsertionBuffer(
            deliverText: { inserted.append($0) },
            contextBeforeCursor: { hostContextBeforeCursor },
            hasWindow: { true },
            fallbackDelaySeconds: 0.25
        )

        // Simula extensão recriada ao voltar do app zspeak: novo UUID de documento e proxy ainda conectando.
        let returnedDocumentID = UUID()
        let controller = KeyboardSessionController(
            store: store,
            historyStore: TranscriptionHistoryStore(directory: dir),
            client: MockRemoteClient(),
            onInsertText: { buffer.enqueueOrInsert($0) },
            onInsertTextDeferred: { text, onDelivered in
                buffer.enqueueOrInsert(text, onDelivered: onDelivered)
            },
            onOpenURL: { _ in },
            contextBeforeCursor: { hostContextBeforeCursor },
            documentIdentifier: { returnedDocumentID },
            isKeyboardVisible: { buffer.isKeyboardVisible }
        )

        // `viewWillAppear` roda antes de `viewDidAppear`/`textDidChange`.
        buffer.markViewWillAppear()
        controller.onAppear()

        for _ in 0..<30 {
            if !buffer.pendingTexts.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(controller.state, .idle, "Não deve travar em .readyToInsert ao voltar do app zspeak")
        XCTAssertEqual(buffer.pendingTexts, ["tudo bem"])
        XCTAssertTrue(inserted.isEmpty, "Deve aguardar o proxy do campo conectar antes de chamar insertText")
        XCTAssertEqual(store.completedResultText, "tudo bem", "Só deve limpar App Group depois de efetivamente entregar ao proxy")

        // App hospedeiro conecta o campo com texto existente antes do cursor.
        hostContextBeforeCursor = "Olá"
        buffer.markTextDidChange(flushDelaySeconds: 0.01)

        for _ in 0..<30 {
            if !inserted.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(inserted, [" tudo bem"], "Deve reformatar o espaço inicial com o contexto real ao conectar")
        XCTAssertTrue(buffer.pendingTexts.isEmpty)
        XCTAssertNil(store.completedResultText)
        XCTAssertNil(store.pendingRequestID)
    }

    func testBounceViewWillDisappearBeforeFlushPreservesCompletedResultAndInsertsOnNextAppear() async throws {
        let (defaults, suite) = makeDefaults()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-bounce-buf-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .local
        store.localModelInstalled = true
        store.autoRecordOnOpen = false
        store.pendingRequestID = "req-bounce"
        store.publishCompletedResult(requestId: "req-bounce", text: "Sobreviveu ao bounce", latencyMs: 130)

        var inserted: [String] = []
        let buffer = KeyboardTextInsertionBuffer(
            deliverText: { inserted.append($0) },
            hasWindow: { true },
            fallbackDelaySeconds: 0.12
        )
        let controller = KeyboardSessionController(
            store: store,
            historyStore: TranscriptionHistoryStore(directory: dir),
            client: MockRemoteClient(),
            onInsertText: { buffer.enqueueOrInsert($0) },
            onInsertTextDeferred: { text, onDelivered in
                buffer.enqueueOrInsert(text, onDelivered: onDelivered)
            },
            onOpenURL: { _ in },
            documentIdentifier: { UUID() },
            isKeyboardVisible: { buffer.isKeyboardVisible }
        )

        // 1ª abertura sofre bounce de `viewWillDisappear` antes do proxy conectar (com `view.window != nil` ainda ativo!).
        buffer.markViewWillAppear()
        controller.onAppear()
        for _ in 0..<25 {
            if !buffer.pendingTexts.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(buffer.pendingTexts, ["Sobreviveu ao bounce"])

        buffer.markViewWillDisappear()
        controller.handleKeyboardDisappear()
        // Mesmo que `textDidChange` chegue durante o desaparecimento com `hasWindow == true`, não pode reabrir nem perder o texto.
        buffer.markTextDidChange(flushDelaySeconds: 0)
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertTrue(inserted.isEmpty)
        XCTAssertEqual(store.completedResultText, "Sobreviveu ao bounce", "App Group precisa preservar o resultado quando viewWillDisappear cancela antes do flush")
        XCTAssertEqual(store.pendingRequestID, "req-bounce")

        // 2ª abertura estabiliza e cola automaticamente no foco.
        buffer.markViewWillAppear()
        controller.onAppear()
        buffer.markViewDidAppear(flushDelaySeconds: 0.01)

        for _ in 0..<40 {
            if !inserted.isEmpty { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(inserted, ["Sobreviveu ao bounce"])
        XCTAssertNil(store.completedResultText)
        XCTAssertNil(store.pendingRequestID)
    }

    func testInsertionBufferMaintainsFIFOWhenEnqueueingBeforeScheduledFlush() async throws {
        var delivered: [String] = []
        let buffer = KeyboardTextInsertionBuffer(
            deliverText: { delivered.append($0) },
            hasWindow: { true },
            fallbackDelaySeconds: 0.20
        )

        buffer.markViewWillAppear()
        buffer.enqueueOrInsert("Primeiro")
        buffer.markViewDidAppear(flushDelaySeconds: 0.04)
        // Enfileira segundo item enquanto o flush de 40 ms do primeiro ainda está agendado.
        buffer.enqueueOrInsert("Segundo")

        XCTAssertTrue(delivered.isEmpty, "Segundo item não pode furar a fila antes do primeiro")
        for _ in 0..<30 {
            if delivered.count == 2 { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(delivered, ["Primeiro", "Segundo"])
    }

    func testKeyboardAutoInsertsEvenWhenHostSkipsViewDidAppearAndRefreshesDocumentOnStop() async throws {
        let (defaults, suite) = makeDefaults()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-nodidappear-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .local
        store.localModelInstalled = true
        store.localModelLoaded = true
        store.autoRecordOnOpen = false
        store.updateCompanionHeartbeat(state: "ready", macReachable: true, modelName: "Parakeet Ultra")

        var inserted: [String] = []
        var activeDocumentID = UUID()
        let buffer = KeyboardTextInsertionBuffer(
            deliverText: { inserted.append($0) },
            contextBeforeCursor: { nil },
            hasWindow: { true },
            fallbackDelaySeconds: 0.03
        )

        let controller = KeyboardSessionController(
            store: store,
            historyStore: TranscriptionHistoryStore(directory: dir),
            client: MockRemoteClient(),
            onInsertText: { buffer.enqueueOrInsert($0) },
            onOpenURL: { _ in },
            documentIdentifier: { activeDocumentID },
            isKeyboardVisible: { buffer.isKeyboardVisible }
        )

        // Simula app iOS que chama apenas viewWillAppear e nunca dispara viewDidAppear.
        buffer.markViewWillAppear()
        controller.onAppear()
        controller.toggleDictation()
        guard case .recording(let reqID) = controller.state else {
            return XCTFail("Esperado .recording")
        }
        store.companionAckRequestID = reqID

        // Simula host renovando documentIdentifier quando o teclado expande de compacto para compositor.
        activeDocumentID = UUID()
        controller.stopAndInsert()
        store.publishCompletedResult(requestId: reqID, text: "Texto no foco", latencyMs: 120)
        SharedDarwinBridge.post(.resultReady)

        for _ in 0..<40 {
            if !inserted.isEmpty { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(inserted, ["Texto no foco"])
        XCTAssertEqual(controller.state, .idle)
    }

    func testHiddenKeyboardPreservesCompletedResultAndAutoInsertsWhenReappearing() async throws {
        let (defaults, suite) = makeDefaults()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-hidden-res-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .local
        store.localModelInstalled = true
        store.localModelLoaded = true
        store.autoRecordOnOpen = false
        store.updateCompanionHeartbeat(state: "ready", macReachable: true, modelName: "Parakeet Ultra")

        var inserted: [String] = []
        // `hasWindow` permanece `true` durante `viewWillDisappear`, como ocorre no UIKit real!
        let buffer = KeyboardTextInsertionBuffer(
            deliverText: { inserted.append($0) },
            hasWindow: { true },
            fallbackDelaySeconds: 0.02
        )
        let docID = UUID()
        let controller = KeyboardSessionController(
            store: store,
            historyStore: TranscriptionHistoryStore(directory: dir),
            client: MockRemoteClient(),
            onInsertText: { buffer.enqueueOrInsert($0) },
            onInsertTextDeferred: { text, onDelivered in
                buffer.enqueueOrInsert(text, onDelivered: onDelivered)
            },
            onOpenURL: { _ in },
            documentIdentifier: { docID },
            isKeyboardVisible: { buffer.isKeyboardVisible }
        )

        buffer.markViewWillAppear()
        buffer.markViewDidAppear(flushDelaySeconds: 0)
        controller.toggleDictation()
        guard case .recording(let reqID) = controller.state else {
            return XCTFail("Esperado .recording")
        }
        store.companionAckRequestID = reqID
        controller.stopAndInsert()

        // Teclado minimiza antes do resultado terminar.
        buffer.markViewWillDisappear()
        controller.handleKeyboardDisappear()

        store.publishCompletedResult(requestId: reqID, text: "Voltou e colou", latencyMs: 140)
        SharedDarwinBridge.post(.resultReady)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertTrue(inserted.isEmpty, "Não deve tentar colar enquanto o teclado está oculto")
        XCTAssertEqual(store.completedResultText, "Voltou e colou", "Deve preservar resultado no App Group até reaparecer")

        // Teclado volta ao foco no campo de texto.
        buffer.markViewWillAppear()
        controller.onAppear()
        buffer.markViewDidAppear(flushDelaySeconds: 0.01)

        for _ in 0..<40 {
            if !inserted.isEmpty { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(inserted, ["Voltou e colou"])
        XCTAssertEqual(controller.state, .idle)
    }

    func testResumeRecordingAfterMinimizeRebindsTargetAndAutoInsertsOnStop() async throws {
        let (defaults, suite) = makeDefaults()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-resume-rebind-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .local
        store.localModelInstalled = true
        store.localModelLoaded = true
        store.autoRecordOnOpen = false
        let activeID = "req-resumed-1"
        store.markActiveRecording(requestId: activeID)
        store.updateCompanionHeartbeat(state: "recording", macReachable: true, modelName: "Parakeet Ultra")

        var inserted: [String] = []
        let docID = UUID()
        let controller = KeyboardSessionController(
            store: store,
            historyStore: TranscriptionHistoryStore(directory: dir),
            client: MockRemoteClient(),
            onInsertText: { inserted.append($0) },
            onOpenURL: { _ in },
            documentIdentifier: { docID },
            isKeyboardVisible: { true }
        )

        controller.onAppear()
        XCTAssertEqual(controller.state, .recording(requestId: activeID))

        controller.stopAndInsert()
        store.publishCompletedResult(requestId: activeID, text: "Retomado e colado", latencyMs: 110)
        SharedDarwinBridge.post(.resultReady)

        for _ in 0..<40 {
            if !inserted.isEmpty { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(inserted, ["Retomado e colado"])
        XCTAssertEqual(controller.state, .idle)
    }

    func testLocalModeAppearPingsCompanionWhenModelUnloadedAndActivatePromptClearsInBackground() async throws {
        let (defaults, suite) = makeDefaults()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-local-warm-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .local
        store.localModelInstalled = true
        store.localModelLoaded = false
        store.autoRecordOnOpen = false
        store.updateCompanionHeartbeat(state: "ready", macReachable: true, modelName: "Parakeet Ultra")

        let controller = KeyboardSessionController(
            store: store,
            historyStore: TranscriptionHistoryStore(directory: dir),
            client: MockRemoteClient(),
            onInsertText: { _ in },
            onOpenURL: { _ in }
        )

        // Mesmo com heartbeat recente (<5s), se o modelo local ainda não está na RAM deve disparar ping para pré-aquecer.
        controller.onAppear()
        XCTAssertEqual(store.localControlAction, "ping")

        // Verifica também que zspeak://activate não exibe banner falso se a ativação falhar (ex.: sem permissão/modelo).
        let engine = MockLocalASREngine()
        await engine.state.setInstalled(true, loaded: false)
        let manager = CompanionSessionManager(
            store: store,
            retryStore: PendingAudioRetryStore(directory: dir, configStore: store),
            historyStore: TranscriptionHistoryStore(directory: dir),
            localEngine: engine,
            vocabularyStore: IOSVocabularyStore(baseDirectory: dir.appendingPathComponent("vocab")),
            enableRemotePollFallback: false,
            shouldScheduleOTANotification: false
        )
        manager.handleIncomingURL(URL(string: "zspeak://activate")!)
        try await Task.sleep(for: .milliseconds(80))
        if !manager.isBackgroundSessionActive {
            XCTAssertFalse(manager.isActivatedReturnPromptVisible, "Não deve exibir banner verde quando a sessão não ativou")
        }
        manager.notifyEnteredBackground()
        XCTAssertFalse(manager.isActivatedReturnPromptVisible)

        // Carregar o modelo na memória deve acionar `warmUpIfLoaded()` para aquecer o grafo Core ML.
        await manager.loadLocalModelIntoMemory()
        XCTAssertTrue(store.localModelLoaded)
        let warmCount = await engine.state.warmUpCount
        XCTAssertEqual(warmCount, 1, "loadLocalModelIntoMemory deve aquecer o grafo Core ML via warmUpIfLoaded()")
    }

    func testCancelDuringTranscriptionNeverPublishesOrPastesCancelledText() async throws {
        let (defaults, suite) = makeDefaults()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-cancel-trans-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .local
        store.localModelInstalled = true
        store.localModelLoaded = true
        store.autoRecordOnOpen = false

        let retryStore = PendingAudioRetryStore(directory: dir, configStore: store)
        let historyStore = TranscriptionHistoryStore(directory: dir)
        let engine = MockLocalASREngine()
        await engine.state.setInstalled(true, loaded: true)
        await engine.state.setTranscribeDelayMs(150)
        await engine.state.setTranscribeResult("Texto que foi cancelado")

        // Gera 1 segundo de fala senoidal válida para passar pelo AccidentalCaptureGuard.
        var samples = [Float](repeating: 0, count: 16_000)
        for i in samples.indices {
            samples[i] = 0.25 * sin(Float(i) * 0.08)
        }
        let pcm = PCM16AudioEncoder.encodePCM16LE(samples)
        let reqID = "req-cancel-trans-1"
        retryStore.save(pcmData: pcm, requestId: reqID, durationSeconds: 1.0)

        let manager = CompanionSessionManager(
            store: store,
            retryStore: retryStore,
            historyStore: historyStore,
            localEngine: engine,
            vocabularyStore: IOSVocabularyStore(baseDirectory: dir.appendingPathComponent("vocab")),
            enableRemotePollFallback: false,
            shouldScheduleOTANotification: false
        )

        var inserted: [String] = []
        let controller = KeyboardSessionController(
            store: store,
            retryStore: retryStore,
            historyStore: historyStore,
            client: MockRemoteClient(),
            onInsertText: { inserted.append($0) },
            onOpenURL: { _ in },
            isKeyboardVisible: { true }
        )

        // Inicia transcrição local via retry (evitando dependência de microfone TCC no xctest).
        manager.retryPendingTranscription()
        try await waitUntil(timeoutMs: 1_500, "manager entrar em .transcribing") {
            if case .transcribing = manager.phase { return true }
            return false
        }
        XCTAssertEqual(manager.phase, .transcribing(requestId: reqID))

        // Cancela no meio da transcrição e aguarda conclusão efetiva do mock.
        manager.cancelActiveRecording(requestId: reqID)
        try await waitUntil(timeoutMs: 2_000, "transcrição cancelada encerrar no mock") {
            await engine.state.transcribeCompletedCalls >= 1
        }
        await Task.yield()

        XCTAssertNil(store.completedResultText, "Transcrição cancelada não pode publicar resultado no App Group")
        XCTAssertNil(store.completedResultRequestID)
        XCTAssertFalse(historyStore.hasItems, "Transcrição cancelada não pode ser gravada no histórico")
        XCTAssertTrue(inserted.isEmpty, "Teclado não pode colar texto de transcrição cancelada")
        XCTAssertEqual(controller.state, .idle)
    }

    func testPublishCompletedResultSetsLatencyAndTextBeforeRequestID() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        var observedMissingTextWhenIDPresent = false
        let observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: defaults,
            queue: nil
        ) { _ in
            if defaults.string(forKey: "zspeak.remote.completedResultRequestID") == "req-atomic",
               defaults.string(forKey: "zspeak.remote.completedResultText") == nil {
                observedMissingTextWhenIDPresent = true
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        store.publishCompletedResult(requestId: "req-atomic", text: "Pronto", latencyMs: 95)

        XCTAssertFalse(observedMissingTextWhenIDPresent, "requestID nunca deve ficar visível antes do text")
        XCTAssertEqual(store.completedResultRequestID, "req-atomic")
        XCTAssertEqual(store.completedResultText, "Pronto")
        XCTAssertEqual(store.completedResultLatencyMs, 95)
        XCTAssertTrue(store.isCompletedResultFresh())
    }

    func testSingleTapStaysInlineWhenCompanionSendsStartingAckDuringSlowBluetoothAudioSetup() async throws {
        let (defaults, suite) = makeDefaults()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-starting-ack-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .local
        store.localModelInstalled = true
        store.autoRecordOnOpen = false
        // Heartbeat envelhecido (30s atrás), porém o companion segue vivo em background e demora 950 ms para abrir Bluetooth HFP.
        store.updateCompanionHeartbeat(
            state: "ready",
            macReachable: true,
            modelName: "Parakeet Ultra",
            now: CFAbsoluteTimeGetCurrent() - 30.0
        )

        let companionObserver = SharedDarwinObserver(events: [.localCommand]) { _ in
            if store.localControlAction == "start", let reqID = store.localControlRequestID {
                store.clearLocalControl()
                // Confirma imediatamente via "starting" (< 20 ms) antes do AVAudioEngine terminar.
                store.companionStartingRequestID = reqID
                store.updateCompanionHeartbeat(state: "starting", macReachable: true, modelName: "Parakeet Ultra")
                SharedDarwinBridge.post(.companionStateChanged)

                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(950))
                    store.companionStartingRequestID = nil
                    store.companionAckRequestID = reqID
                    store.updateCompanionHeartbeat(state: "recording", macReachable: true, modelName: "Parakeet Ultra")
                    SharedDarwinBridge.post(.companionStateChanged)
                }
            }
        }
        defer { _ = companionObserver }

        var openedURLs: [URL] = []
        let controller = KeyboardSessionController(
            store: store,
            historyStore: TranscriptionHistoryStore(directory: dir),
            client: MockRemoteClient(),
            onInsertText: { _ in },
            onOpenURL: { openedURLs.append($0) }
        )

        controller.toggleDictation()
        try await waitUntil(timeoutMs: 2_000, intervalMs: 20, "ACK de 'recording' após 'starting'") {
            if case .recording = controller.state { return true }
            return false
        }

        guard case .recording = controller.state else {
            return XCTFail("Com ACK imediato de 'starting', captura lenta (950 ms) deve permanecer inline sem timeout; atual: \(controller.state)")
        }
        XCTAssertTrue(openedURLs.isEmpty, "Não deve trocar de tela quando o app companheiro respondeu 'starting'")
        XCTAssertTrue(controller.isCompanionConnected)
    }

    func testSingleTapOpensRecordImmediatelyWhenCompanionRepliesOfflineWithoutWaitingProbeTimeout() async throws {
        let (defaults, suite) = makeDefaults()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-fast-offline-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .local
        store.localModelInstalled = true
        store.autoRecordOnOpen = false
        store.updateCompanionHeartbeat(
            state: "ready",
            macReachable: true,
            modelName: "Parakeet Ultra",
            now: CFAbsoluteTimeGetCurrent() - 25.0
        )

        let companionObserver = SharedDarwinObserver(events: [.localCommand]) { _ in
            if store.localControlAction == "start" {
                store.clearLocalControl()
                store.updateCompanionHeartbeat(state: "offline", macReachable: true, modelName: "Parakeet Ultra")
                SharedDarwinBridge.post(.companionStateChanged)
            }
        }
        defer { _ = companionObserver }

        var openedURLs: [URL] = []
        let controller = KeyboardSessionController(
            store: store,
            historyStore: TranscriptionHistoryStore(directory: dir),
            client: MockRemoteClient(),
            onInsertText: { _ in },
            onOpenURL: { openedURLs.append($0) }
        )

        let startedAt = CFAbsoluteTimeGetCurrent()
        controller.toggleDictation()
        for _ in 0..<25 {
            if !openedURLs.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - startedAt) * 1000.0

        XCTAssertEqual(openedURLs.count, 1)
        XCTAssertEqual(openedURLs.first?.host, "record")
        XCTAssertLessThan(elapsedMs, 250.0, "Resposta explícita 'offline' deve abrir zspeak://record quase instantaneamente sem esperar 600 ms")
        guard case .waitingReturn(let reqID) = controller.state else {
            return XCTFail("Esperado .waitingReturn; atual: \(controller.state)")
        }
        XCTAssertEqual(store.pendingRequestID, reqID)
    }

    func testAutoRecordOnOpenNeverSwitchesAppsInvoluntarilyWhenCompanionDied() async throws {
        let (defaults, suite) = makeDefaults()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-autorec-safe-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .local
        store.localModelInstalled = true
        store.autoRecordOnOpen = true
        // Heartbeat recente (1s atrás), mas processo companheiro morreu por Jetsam logo em seguida.
        store.updateCompanionHeartbeat(
            state: "ready",
            macReachable: true,
            modelName: "Parakeet Ultra",
            now: CFAbsoluteTimeGetCurrent() - 1.0
        )

        var openedURLs: [URL] = []
        let controller = KeyboardSessionController(
            store: store,
            historyStore: TranscriptionHistoryStore(directory: dir),
            client: MockRemoteClient(),
            onInsertText: { _ in },
            onOpenURL: { openedURLs.append($0) }
        )

        controller.onAppear()
        for _ in 0..<95 {
            if case .error = controller.state { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertTrue(openedURLs.isEmpty, "autoRecordOnOpen automático ao abrir o teclado nunca deve puxar o usuário para outro app sem toque explícito")
        XCTAssertTrue(controller.needsCompanionWakeInApp)
    }

    func testBackgroundModelIdleUnloadFreesRAMEvenWhenMicSleepTimeoutIsNever() async throws {
        let (defaults, suite) = makeDefaults()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-jetsam-unload-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .local
        store.micSleepTimeout = .never
        let engine = MockLocalASREngine()
        await engine.state.setInstalled(true, loaded: false)

        let manager = CompanionSessionManager(
            store: store,
            retryStore: PendingAudioRetryStore(directory: dir, configStore: store),
            historyStore: TranscriptionHistoryStore(directory: dir),
            localEngine: engine,
            vocabularyStore: IOSVocabularyStore(baseDirectory: dir.appendingPathComponent("vocab")),
            enableRemotePollFallback: false,
            modelIdleUnloadDelaySeconds: 0.08,
            shouldScheduleOTANotification: false
        )

        XCTAssertEqual(manager.micSleepTimeout, .never)
        await manager.loadLocalModelIntoMemory()
        XCTAssertTrue(store.localModelLoaded)

        // Simula ida ao background: mesmo com micSleepTimeout == .never, deve liberar a RAM do modelo após inatividade.
        manager.notifyEnteredBackground()
        for _ in 0..<30 {
            if !store.localModelLoaded { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        XCTAssertFalse(store.localModelLoaded, "Modelo (~603 MB) deve descarregar da RAM em background mesmo com micSleepTimeout = Nunca para evitar Jetsam")
        XCTAssertTrue(store.localModelInstalled, "Pesos devem permanecer instalados em disco para recarga rápida ao ditar")
        let unloadCount = await engine.state.unloadCount
        XCTAssertEqual(unloadCount, 1)
    }
}

// MARK: - Testes de Prévia e Colagem da Área de Transferência no Teclado iOS

@MainActor
private final class MockKeyboardClipboardReader: KeyboardClipboardReading {
    var changeCount: Int = 0
    var itemToReturn: KeyboardClipboardItem?
    var ocrResult: String?
    var ocrDelayMs: UInt64 = 0
    var useManualOCRGate = false
    var attachmentReady: Bool = true
    private(set) var readCalls: [(changeCount: Int, allowPayloadRead: Bool)] = []
    private(set) var ocrKinds: [KeyboardClipboardKind] = []
    private(set) var ocrCompletedCount = 0
    private var pendingOCRContinuation: CheckedContinuation<Void, Never>?

    var ocrCallsCount: Int { ocrKinds.count }

    func currentChangeCount() -> Int {
        changeCount
    }

    func readItem(changeCount: Int, allowPayloadRead: Bool) -> KeyboardClipboardItem? {
        readCalls.append((changeCount, allowPayloadRead))
        return itemToReturn
    }

    func releaseOCR() {
        pendingOCRContinuation?.resume()
        pendingOCRContinuation = nil
    }

    func recognizeTextFromCurrentAttachment(expectedKind: KeyboardClipboardKind) async -> String? {
        ocrKinds.append(expectedKind)
        if useManualOCRGate {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if Task.isCancelled {
                        continuation.resume()
                    } else {
                        pendingOCRContinuation = continuation
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.releaseOCR()
                }
            }
        } else if ocrDelayMs > 0 {
            try? await Task.sleep(for: .milliseconds(ocrDelayMs))
        }
        ocrCompletedCount += 1
        return ocrResult
    }

    func hasAttachmentReadyInPasteboard() -> Bool {
        attachmentReady
    }
}

final class KeyboardClipboardPreviewTests: XCTestCase {
    @MainActor
    private func makeController(
        reader: MockKeyboardClipboardReader,
        defaults existingDefaults: UserDefaults? = nil,
        contextBeforeCursor: @escaping @MainActor () -> String? = { nil },
        isKeyboardVisible: @escaping @MainActor () -> Bool = { true },
        inserted: @escaping @MainActor (String) -> Void
    ) -> (KeyboardSessionController, UserDefaults, String) {
        let suite = "zspeak.ios.tests.clipboard.\(UUID().uuidString)"
        let defaults = existingDefaults ?? UserDefaults(suiteName: suite)!
        let store = PairingConfigStore(userDefaults: defaults)
        store.transcriptionEngineMode = .local
        store.localModelInstalled = true
        let controller = KeyboardSessionController(
            store: store,
            client: MockRemoteClient(),
            clipboardReader: reader,
            onInsertText: inserted,
            onOpenURL: { _ in },
            contextBeforeCursor: contextBeforeCursor,
            isKeyboardVisible: isKeyboardVisible
        )
        return (controller, defaults, suite)
    }

    @MainActor
    func testTextClipboardReadsOncePerChangeCountInsertsVerbatimAndPersistsDismissAcrossReload() {
        let reader = MockKeyboardClipboardReader()
        let multiline = "  func hello() {\n    print(\"oi\")\n  }"
        reader.changeCount = 10
        reader.itemToReturn = KeyboardClipboardItem(
            changeCount: 10,
            kind: .text,
            title: "func hello() {",
            subtitle: "Texto • 3 linhas • 36 chars",
            previewText: multiline,
            insertableText: multiline,
            typeBadge: "TEXTO"
        )

        var pasted: [String] = []
        let (controller, defaults, suite) = makeController(reader: reader) { pasted.append($0) }
        defer { defaults.removePersistentDomain(forName: suite) }

        controller.onAppear()
        controller.refreshClipboardIfNeeded()
        controller.refreshClipboardIfNeeded()

        XCTAssertEqual(reader.readCalls.map(\.changeCount), [10], "Deve inspecionar a área de transferência uma única vez por changeCount")
        XCTAssertEqual(reader.readCalls.map(\.allowPayloadRead), [true])
        XCTAssertEqual(controller.clipboardItem?.kind, .text)
        XCTAssertFalse(controller.isClipboardPreviewExpanded)

        controller.toggleClipboardPreview()
        XCTAssertTrue(controller.isClipboardPreviewExpanded)

        XCTAssertTrue(controller.insertClipboardText())
        XCTAssertEqual(pasted, [multiline], "Colagem de texto deve preservar indentação e quebras de linha exatas")
        XCTAssertFalse(controller.isClipboardPreviewExpanded)
        XCTAssertEqual(controller.clipboardFeedbackMessage, "Colado ✓")
        XCTAssertNotNil(controller.clipboardItem, "Chip compacto segue disponível após colar até o usuário dispensar")

        // Dispensar bloqueia o mesmo changeCount inclusive após recriar a extension com o mesmo UserDefaults
        controller.dismissClipboardPreview()
        XCTAssertNil(controller.clipboardItem)
        controller.refreshClipboardIfNeeded()
        XCTAssertNil(controller.clipboardItem)

        let (reloadedController, _, _) = makeController(reader: reader, defaults: defaults) { pasted.append($0) }
        reloadedController.onAppear()
        XCTAssertNil(reloadedController.clipboardItem, "Item dispensado não deve reaparecer após recarga da extension")
        XCTAssertEqual(reader.readCalls.map(\.changeCount), [10])

        // Nova cópia (changeCount novo) volta a exibir prévia automaticamente
        reader.changeCount = 11
        reader.itemToReturn = KeyboardClipboardItem(
            changeCount: 11,
            kind: .url,
            title: "zspeak.app/docs",
            subtitle: "Link • HTTPS",
            previewText: "https://zspeak.app/docs",
            insertableText: "https://zspeak.app/docs",
            typeBadge: "LINK"
        )
        reloadedController.refreshClipboardIfNeeded()
        XCTAssertEqual(reader.readCalls.map(\.changeCount), [10, 11])
        XCTAssertEqual(reloadedController.clipboardItem?.kind, .url)
    }

    @MainActor
    func testImageClipboardRunsOCRAndGuidesNativeAttachmentPaste() async throws {
        let reader = MockKeyboardClipboardReader()
        reader.changeCount = 21
        reader.itemToReturn = KeyboardClipboardItem(
            changeCount: 21,
            kind: .image,
            title: "Foto copiada",
            subtitle: "Imagem • 1170 × 2532 px",
            previewText: "Pronta para colar no campo ou extrair texto (OCR).",
            insertableText: nil,
            thumbnailData: Data([0xFF, 0xD8, 0xFF]),
            typeBadge: "FOTO",
            canRunOCR: true,
            requiresFieldPasteForAttachment: true
        )
        reader.ocrResult = "Total R$ 149,90"

        var pasted: [String] = []
        let (controller, defaults, suite) = makeController(
            reader: reader,
            contextBeforeCursor: { "Valor:" }
        ) { pasted.append($0) }
        defer { defaults.removePersistentDomain(forName: suite) }

        controller.refreshClipboardIfNeeded()
        controller.toggleClipboardPreview()
        XCTAssertTrue(controller.isClipboardPreviewExpanded)

        // Confirma fluxo de colagem nativa de anexo
        controller.confirmAttachmentReadyForHostPaste()
        XCTAssertFalse(controller.isClipboardPreviewExpanded)
        XCTAssertEqual(controller.clipboardFeedbackMessage, "Foto pronta — toque no campo → Colar")

        // Se o anexo sumir da área de transferência, orienta e força releitura
        reader.attachmentReady = false
        controller.confirmAttachmentReadyForHostPaste()
        XCTAssertEqual(controller.clipboardFeedbackMessage, "Item não está mais na área de transferência")

        // Executa OCR local e cola texto formatado com espaço inicial após "Valor:"
        reader.attachmentReady = true
        controller.toggleClipboardPreview()
        controller.extractAndInsertClipboardImageText()
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertEqual(reader.ocrKinds, [.image])
        XCTAssertFalse(controller.isExtractingClipboardOCR)
        XCTAssertEqual(pasted, [" Total R$ 149,90"])
        XCTAssertEqual(controller.clipboardFeedbackMessage, "Texto extraído e colado ✓")

        // OCR vazio informa sem colar texto vazio
        reader.ocrResult = "   \n "
        controller.extractAndInsertClipboardImageText()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(pasted.count, 1)
        XCTAssertEqual(controller.clipboardFeedbackMessage, "Nenhum texto legível encontrado")
    }

    @MainActor
    func testPermissionDeniedPersistsAcrossReloadAndOCRCancelsOnChangeCountDismissAndHiddenKeyboard() async throws {
        let reader = MockKeyboardClipboardReader()
        reader.changeCount = 30
        reader.itemToReturn = KeyboardClipboardItem(
            changeCount: 30,
            kind: .image,
            title: "Foto copiada",
            subtitle: "Toque para liberar prévia",
            previewText: "Permita Colar de Outros Apps",
            typeBadge: "FOTO",
            canRunOCR: false,
            requiresFieldPasteForAttachment: true,
            permissionRestricted: true
        )

        var pasted: [String] = []
        var visible = true
        let (controller, defaults, suite) = makeController(
            reader: reader,
            isKeyboardVisible: { visible }
        ) { pasted.append($0) }
        defer { defaults.removePersistentDomain(forName: suite) }

        // Sem Acesso Total não inspeciona área de transferência
        controller.setOpenAccess(false)
        controller.refreshClipboardIfNeeded()
        XCTAssertTrue(reader.readCalls.isEmpty)
        XCTAssertNil(controller.clipboardItem)

        // Com Acesso Total carrega item restrito; recarregar a extension NÃO pode pedir payload novamente (allowPayloadRead == false)
        controller.setOpenAccess(true)
        controller.refreshClipboardIfNeeded()
        XCTAssertEqual(controller.clipboardItem?.permissionRestricted, true)
        XCTAssertEqual(reader.readCalls.last?.allowPayloadRead, true)

        let (reloaded, _, _) = makeController(
            reader: reader,
            defaults: defaults,
            isKeyboardVisible: { visible }
        ) { pasted.append($0) }
        reloaded.refreshClipboardIfNeeded()
        XCTAssertEqual(reader.readCalls.last?.allowPayloadRead, false, "Bloqueio iOS 16+ deve persistir para não repetir aviso")

        // Tocar explicitamente força leitura de payload
        reader.itemToReturn = KeyboardClipboardItem(
            changeCount: 30,
            kind: .image,
            title: "Foto copiada",
            subtitle: "Imagem • 800 × 600 px",
            previewText: "Pronta para colar",
            typeBadge: "FOTO",
            canRunOCR: true,
            requiresFieldPasteForAttachment: true,
            permissionRestricted: false
        )
        reader.useManualOCRGate = true
        reader.ocrResult = "Texto atrasado"

        reloaded.toggleClipboardPreview()
        XCTAssertEqual(reader.readCalls.last?.allowPayloadRead, true)
        XCTAssertEqual(reloaded.clipboardItem?.permissionRestricted, false)
        XCTAssertTrue(reloaded.isClipboardPreviewExpanded)

        // 1. Minimizar teclado durante OCR cancela e impede colagem atrasada
        reloaded.extractAndInsertClipboardImageText()
        XCTAssertTrue(reloaded.isExtractingClipboardOCR)
        try await waitUntil("OCR 1 iniciado") { reader.ocrCallsCount == 1 }
        reloaded.handleKeyboardDisappear()
        XCTAssertFalse(reloaded.isClipboardPreviewExpanded)
        XCTAssertFalse(reloaded.isExtractingClipboardOCR)
        reader.releaseOCR()
        try await waitUntil("OCR 1 encerrado") { reader.ocrCompletedCount == 1 }
        await Task.yield()
        XCTAssertTrue(pasted.isEmpty)

        // 2. Mudança de changeCount no meio do OCR descarta resultado antigo
        reloaded.extractAndInsertClipboardImageText()
        try await waitUntil("OCR 2 iniciado") { reader.ocrCallsCount == 2 }
        reader.changeCount = 31
        reader.itemToReturn = KeyboardClipboardItem(
            changeCount: 31,
            kind: .text,
            title: "Novo texto",
            subtitle: "Texto • 10 chars",
            previewText: "Novo texto",
            insertableText: "Novo texto",
            typeBadge: "TEXTO"
        )
        reloaded.refreshClipboardIfNeeded()
        reader.releaseOCR()
        try await waitUntil("OCR 2 encerrado") { reader.ocrCompletedCount == 2 }
        await Task.yield()
        XCTAssertTrue(pasted.isEmpty, "OCR de changeCount antigo nunca pode colar após nova cópia")

        // 3. Teclado oculto (isKeyboardVisible == false) no retorno do await impede colagem
        reader.changeCount = 32
        reader.itemToReturn = KeyboardClipboardItem(
            changeCount: 32,
            kind: .document,
            title: "scan.pdf",
            subtitle: "PDF • 1 pág.",
            previewText: "PDF sem texto",
            typeBadge: "PDF",
            canRunOCR: true,
            requiresFieldPasteForAttachment: true
        )
        reloaded.refreshClipboardIfNeeded()
        reloaded.extractAndInsertClipboardImageText()
        try await waitUntil("OCR 3 iniciado") { reader.ocrCallsCount == 3 }
        visible = false
        reader.releaseOCR()
        try await waitUntil("OCR 3 encerrado") { reader.ocrCompletedCount == 3 }
        await Task.yield()
        XCTAssertTrue(pasted.isEmpty, "OCR não pode colar quando teclado não está visível")
        XCTAssertEqual(reader.ocrKinds.last, .document)

        // 4. Dispensar no meio do OCR e abrir histórico fecham o card
        visible = true
        reloaded.toggleClipboardPreview()
        XCTAssertTrue(reloaded.isClipboardPreviewExpanded)
        reloaded.openHistory()
        XCTAssertTrue(reloaded.isHistoryPresented)
        XCTAssertFalse(reloaded.isClipboardPreviewExpanded)
        reloaded.closeHistory()

        reloaded.extractAndInsertClipboardImageText()
        try await waitUntil("OCR 4 iniciado") { reader.ocrCallsCount == 4 }
        reloaded.dismissClipboardPreview()
        reader.releaseOCR()
        try await waitUntil("OCR 4 encerrado") { reader.ocrCompletedCount == 4 }
        await Task.yield()
        XCTAssertTrue(pasted.isEmpty)
        XCTAssertNil(reloaded.clipboardItem)
    }

    #if canImport(UIKit)
    func testSystemClipboardReaderDownscalesLargeImageAndExtractsPDFAndFiles() throws {
        // 1. Imagem grande (1200x900) deve gerar miniatura <= 160px preservando dimensões originais
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        let bigImage = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 900), format: format).image { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 1200, height: 900))
        }
        let pngData = try XCTUnwrap(bigImage.pngData())
        let thumbResult = try XCTUnwrap(SystemKeyboardClipboardReader.makeImageThumbnailAndDimensions(from: pngData))
        XCTAssertEqual(thumbResult.width, 1200)
        XCTAssertEqual(thumbResult.height, 900)
        let decodedThumb = try XCTUnwrap(UIImage(data: thumbResult.thumbnailData))
        XCTAssertLessThanOrEqual(max(decodedThumb.size.width * decodedThumb.scale, decodedThumb.size.height * decodedThumb.scale), 160.5)

        // 2. PDF real de 2 páginas com texto selecionável gera miniatura da página 1 e texto colável
        let pdfRenderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 300, height: 420))
        let textPDFData = pdfRenderer.pdfData { ctx in
            ctx.beginPage()
            ("Contrato zspeak página 1" as NSString).draw(
                at: CGPoint(x: 20, y: 40),
                withAttributes: [.font: UIFont.systemFont(ofSize: 16)]
            )
            ctx.beginPage()
            ("Cláusula final página 2" as NSString).draw(
                at: CGPoint(x: 20, y: 40),
                withAttributes: [.font: UIFont.systemFont(ofSize: 16)]
            )
        }
        let pdfItem = try XCTUnwrap(
            SystemKeyboardClipboardReader.inspectPDFDocument(data: textPDFData, fileName: "contrato.pdf", changeCount: 41)
        )
        XCTAssertEqual(pdfItem.kind, .document)
        XCTAssertEqual(pdfItem.title, "contrato.pdf")
        XCTAssertEqual(pdfItem.typeBadge, "PDF")
        XCTAssertTrue(pdfItem.subtitle.contains("2 págs."))
        XCTAssertNotNil(pdfItem.thumbnailData)
        XCTAssertTrue(pdfItem.insertableText?.contains("Contrato zspeak") == true)
        XCTAssertTrue(pdfItem.insertableText?.contains("Cláusula final") == true)
        XCTAssertFalse(pdfItem.canRunOCR)
        XCTAssertTrue(pdfItem.requiresFieldPasteForAttachment)

        // 2b. Proteção Jetsam: PDF acima do limite degrada para anexo sem decodificar PDFKit
        let oversizedPDF = try XCTUnwrap(
            SystemKeyboardClipboardReader.inspectPDFDocument(
                data: textPDFData,
                fileName: "gigante.pdf",
                changeCount: 410,
                maxBytes: 128
            )
        )
        XCTAssertEqual(oversizedPDF.kind, .document)
        XCTAssertEqual(oversizedPDF.title, "gigante.pdf")
        XCTAssertNil(oversizedPDF.thumbnailData)
        XCTAssertNil(oversizedPDF.insertableText)
        XCTAssertFalse(oversizedPDF.canRunOCR)
        XCTAssertTrue(oversizedPDF.requiresFieldPasteForAttachment)

        // 3. PDF escaneado (sem camada de texto) oferece OCR da página 1 + colagem de anexo
        let blankPDFRenderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 300, height: 420))
        let blankPDFData = blankPDFRenderer.pdfData { ctx in
            ctx.beginPage()
            UIColor.darkGray.setFill()
            ctx.fill(CGRect(x: 30, y: 30, width: 100, height: 100))
        }
        XCTAssertFalse(blankPDFData.isEmpty, "PDF gerado sem texto deve conter bytes válidos")
        let scannedPDF = try XCTUnwrap(
            SystemKeyboardClipboardReader.inspectPDFDocument(data: blankPDFData, fileName: nil, changeCount: 42)
        )
        XCTAssertNil(scannedPDF.insertableText)
        XCTAssertTrue(scannedPDF.canRunOCR)
        XCTAssertNotNil(scannedPDF.thumbnailData)

        // 4. Classificação de texto e URL
        let urlItem = try XCTUnwrap(SystemKeyboardClipboardReader.inspectTextOrURL(string: "https://github.com/michel/zspeak", changeCount: 43))
        XCTAssertEqual(urlItem.kind, .url)
        XCTAssertEqual(urlItem.typeBadge, "LINK")
        XCTAssertEqual(urlItem.insertableText, "https://github.com/michel/zspeak")

        let textItem = try XCTUnwrap(SystemKeyboardClipboardReader.inspectTextOrURL(string: "Linha 1\nLinha 2", changeCount: 44))
        XCTAssertEqual(textItem.kind, .text)
        XCTAssertEqual(textItem.typeBadge, "TEXTO")
        XCTAssertTrue(textItem.subtitle.contains("2 linhas"))
        XCTAssertEqual(textItem.insertableText, "Linha 1\nLinha 2")

        // 5. Arquivos locais (.md extraível, .docx binário, imagem via fileURL para OCR e fallback sandboxed)
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-clip-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let mdURL = tmpDir.appendingPathComponent("notas.md")
        try "# Resumo\nTudo pronto".write(to: mdURL, atomically: true, encoding: .utf8)
        let mdItem = try XCTUnwrap(SystemKeyboardClipboardReader.inspectLocalFileURL(mdURL, changeCount: 45))
        XCTAssertEqual(mdItem.kind, .document)
        XCTAssertEqual(mdItem.typeBadge, "MD")
        XCTAssertEqual(mdItem.insertableText, "# Resumo\nTudo pronto")
        XCTAssertTrue(mdItem.requiresFieldPasteForAttachment)

        let docxURL = tmpDir.appendingPathComponent("proposta.docx")
        try Data([0x50, 0x4B, 0x03, 0x04]).write(to: docxURL)
        let docxItem = try XCTUnwrap(SystemKeyboardClipboardReader.inspectLocalFileURL(docxURL, changeCount: 46))
        XCTAssertEqual(docxItem.kind, .document)
        XCTAssertEqual(docxItem.typeBadge, "DOCX")
        XCTAssertNil(docxItem.insertableText)
        XCTAssertTrue(docxItem.requiresFieldPasteForAttachment)

        let imgURL = tmpDir.appendingPathComponent("captura.png")
        try pngData.write(to: imgURL)
        let imgFileItem = try XCTUnwrap(SystemKeyboardClipboardReader.inspectLocalFileURL(imgURL, changeCount: 461))
        XCTAssertEqual(imgFileItem.kind, .image)
        XCTAssertTrue(imgFileItem.canRunOCR)
        let ocrCGImage = try XCTUnwrap(SystemKeyboardClipboardReader.makeBoundedCGImage(fromImageFileURL: imgURL, maxPixelSize: 640))
        XCTAssertLessThanOrEqual(max(ocrCGImage.width, ocrCGImage.height), 640)

        let unreadableImageURL = tmpDir.appendingPathComponent("ausente.png")
        XCTAssertNil(
            SystemKeyboardClipboardReader.inspectLocalFileURL(unreadableImageURL, changeCount: 47, hasInlineImageFallback: true),
            "Imagem inacessível por fileURL deve cair para o leitor de payload inline do UIPasteboard"
        )
    }
    #endif
}

private actor MockCloudSyncClient: CloudSyncClientProtocol {
    struct AccountData {
        let user: CloudUserProfile
        var vocab: [CloudVocabularyDTO]
        var transcriptions: [CloudTranscriptionDTO]
    }

    private var accountsByEmail: [String: (token: String, data: AccountData)] = [:]
    private var emailByToken: [String: String] = [:]
    private var otaRelease: RemoteOTAReleaseInfo?
    private var requiredInviteCode: String?
    private var pagedPullQueue: [CloudSyncPullResponse] = []
    private var changePasswordError: Error?
    private var forceUnauthenticatedOnSync = false
    private(set) var lastInviteCode: String?
    private(set) var lastPushedTranscriptions: [CloudTranscriptionDTO] = []

    func setRequiredInviteCode(_ code: String?) { requiredInviteCode = code }
    func setPagedPullResponses(_ pages: [CloudSyncPullResponse]) { pagedPullQueue = pages }
    func setChangePasswordError(_ err: Error?) { changePasswordError = err }
    func setForceUnauthenticatedOnSync(_ value: Bool) { forceUnauthenticatedOnSync = value }

    func seedAccount(
        email: String,
        user: CloudUserProfile,
        token: String,
        vocab: [CloudVocabularyDTO],
        transcriptions: [CloudTranscriptionDTO]
    ) {
        let key = email.lowercased()
        accountsByEmail[key] = (token, AccountData(user: user, vocab: vocab, transcriptions: transcriptions))
        emailByToken[token] = key
    }

    func setOTARelease(_ release: RemoteOTAReleaseInfo?) {
        otaRelease = release
    }

    func vocab(for token: String) -> [CloudVocabularyDTO] {
        guard let email = emailByToken[token] else { return [] }
        return accountsByEmail[email]?.data.vocab ?? []
    }

    func register(
        baseURL: String,
        name: String,
        email: String,
        password: String,
        inviteCode: String?,
        deviceName: String,
        appVersion: String
    ) async throws -> CloudAuthResponse {
        lastInviteCode = inviteCode
        if let requiredInviteCode, inviteCode != requiredInviteCode {
            throw CloudAPIError.registrationClosed("Código de convite inválido ou ausente.")
        }
        let user = CloudUserProfile(id: UUID().uuidString.lowercased(), email: email.lowercased(), name: name, createdAt: "2026-11-30T10:00:00Z")
        let token = "tok-\(UUID().uuidString)"
        seedAccount(email: email, user: user, token: token, vocab: [], transcriptions: [])
        return CloudAuthResponse(ok: true, token: token, expiresAt: "2027-02-01T00:00:00Z", user: user, session: nil)
    }

    func login(
        baseURL: String,
        email: String,
        password: String,
        deviceName: String,
        appVersion: String
    ) async throws -> CloudAuthResponse {
        guard let entry = accountsByEmail[email.lowercased()] else {
            throw CloudAPIError.serverError("E-mail ou senha inválidos")
        }
        return CloudAuthResponse(ok: true, token: entry.token, expiresAt: "2027-02-01T00:00:00Z", user: entry.data.user, session: nil)
    }

    func logout(baseURL: String, token: String) async throws {}

    func me(baseURL: String, token: String) async throws -> CloudMeResponse {
        guard let email = emailByToken[token], let entry = accountsByEmail[email] else {
            throw CloudAPIError.unauthenticated
        }
        return CloudMeResponse(ok: true, user: entry.data.user, session: nil)
    }

    func changePassword(
        baseURL: String,
        token: String,
        currentPassword: String,
        newPassword: String,
        revokeOtherSessions: Bool
    ) async throws {
        if let changePasswordError {
            throw changePasswordError
        }
    }

    func listSessions(baseURL: String, token: String) async throws -> [CloudSessionInfo] {
        []
    }

    func revokeSession(baseURL: String, token: String, sessionId: String) async throws {}

    func pullSync(
        baseURL: String,
        token: String,
        since: String?,
        cursor: String?,
        limit: Int?
    ) async throws -> CloudSyncPullResponse {
        if forceUnauthenticatedOnSync {
            throw CloudAPIError.unauthenticated
        }
        guard let email = emailByToken[token], let entry = accountsByEmail[email] else {
            throw CloudAPIError.unauthenticated
        }
        if !pagedPullQueue.isEmpty {
            return pagedPullQueue.removeFirst()
        }
        return CloudSyncPullResponse(
            ok: true,
            serverTime: "2026-11-30T12:00:00.000Z",
            nextCursor: "v1.default",
            hasMore: false,
            vocabulary: entry.data.vocab,
            transcriptions: entry.data.transcriptions,
            correctionPrompts: [],
            preferences: nil
        )
    }

    func pushSync(baseURL: String, token: String, payload: CloudSyncPushRequest) async throws -> CloudSyncPushResponse {
        if forceUnauthenticatedOnSync {
            throw CloudAPIError.unauthenticated
        }
        guard let email = emailByToken[token], var entry = accountsByEmail[email] else {
            throw CloudAPIError.unauthenticated
        }
        lastPushedTranscriptions = payload.transcriptions
        for v in payload.vocabulary {
            if let idx = entry.data.vocab.firstIndex(where: { $0.id == v.id }) {
                entry.data.vocab[idx] = v
            } else {
                entry.data.vocab.append(v)
            }
        }
        for t in payload.transcriptions {
            if let idx = entry.data.transcriptions.firstIndex(where: { $0.id == t.id }) {
                entry.data.transcriptions[idx] = t
            } else {
                entry.data.transcriptions.append(t)
            }
        }
        accountsByEmail[email] = entry
        return CloudSyncPushResponse(
            ok: true,
            serverTime: "2026-11-30T12:00:01.000Z",
            applied: CloudSyncPushApplied(
                vocabulary: payload.vocabulary.count,
                transcriptions: payload.transcriptions.count,
                correctionPrompts: payload.correctionPrompts.count,
                preferences: payload.preferences != nil,
                skippedCrossTenant: 0
            ),
            rekeyedVocabularyIds: nil
        )
    }

    func fetchLatestOTA(baseURL: String, token: String) async throws -> RemoteOTAReleaseInfo? {
        guard emailByToken[token] != nil else { throw CloudAPIError.unauthenticated }
        return otaRelease
    }
}
