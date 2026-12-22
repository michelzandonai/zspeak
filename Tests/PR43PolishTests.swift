import AppKit
import ApplicationServices
import Foundation
import SwiftUI
import Testing
@testable import zspeak

@Suite("PR43Polish")
struct PR43PolishTests {

    // MARK: - RemotePage: pareamento individual revogável por dispositivo

    @Test("makePairingDeviceID sanitiza rótulos, limita a 64 chars e evita colisões")
    @MainActor
    func pairingDeviceIDSanitizationAndUniqueness() {
        let defaultID = RemotePage.makePairingDeviceID(label: "   ", suffix: "ABCDEF12-3456")
        #expect(defaultID == "dev-abcdef12")
        #expect(RemoteHeaderSanitizer.sanitize(defaultID, maxLength: 64) == defaultID)

        let labeledID = RemotePage.makePairingDeviceID(label: "iPhone do João (Trabalho)!", suffix: "12345678-aaaa")
        #expect(labeledID == "iphone-do-joao-trabalho-12345678")
        #expect(labeledID.count <= 64)
        #expect(RemoteHeaderSanitizer.sanitize(labeledID, maxLength: 64) == labeledID)

        let emojiOnly = RemotePage.makePairingDeviceID(label: "📱🔥✨", suffix: "99aa88bb")
        #expect(emojiOnly == "dev-99aa88bb")

        let hugeLabel = String(repeating: "dispositivo-muito-longo-", count: 6)
        let truncated = RemotePage.makePairingDeviceID(label: hugeLabel, suffix: "deadbeef")
        #expect(truncated.count <= 64)
        #expect(truncated.hasSuffix("-deadbeef"))
        #expect(RemoteHeaderSanitizer.sanitize(truncated, maxLength: 64) == truncated)

        let collided = RemotePage.makePairingDeviceID(
            label: "Pixel 8",
            existingIDs: ["pixel-8-11223344", "pixel-8-11223344-2"],
            suffix: "11223344"
        )
        #expect(collided == "pixel-8-11223344-3")
        #expect(collided.count <= 64)
    }

    @Test("resolvedPairingURL no modo por dispositivo nunca emite token por efeito colateral e respeita revogação")
    @MainActor
    func resolvedPairingURLPerDeviceAndRevocation() throws {
        let isolated = TestUserDefaults(prefix: "pr43-remote-pair")
        defer { isolated.cleanup() }
        let storage = InMemoryRemoteBridgeTokenStorage()
        let server = RemoteBridgeServer(userDefaults: isolated.defaults, tokenStorage: storage)
        let baseURL = "https://zspeak.example.com"

        // Sem dispositivo ativo: não retorna URL nem grava nada no storage
        #expect(
            RemotePage.resolvedPairingURL(
                mode: .perDevice,
                baseURL: baseURL,
                activeDeviceID: nil,
                masked: false,
                server: server
            ) == nil
        )
        #expect(
            RemotePage.resolvedPairingURL(
                mode: .perDevice,
                baseURL: baseURL,
                activeDeviceID: "inexistente",
                masked: false,
                server: server
            ) == nil
        )
        #expect(storage.readDeviceTokens().isEmpty)

        // Emite dois dispositivos individuais distintos
        let devA = RemotePage.issueNewDevicePairing(label: "iPhone Pessoal", on: server)
        let devB = RemotePage.issueNewDevicePairing(label: "Pixel Trabalho", excluding: [devA], on: server)
        #expect(devA != devB)

        let tokenA = try #require(server.deviceToken(for: devA))
        let tokenB = try #require(server.deviceToken(for: devB))
        #expect(tokenA != tokenB)
        #expect(tokenA != server.authToken)
        #expect(tokenB != server.authToken)

        // URL individual completa e mascarada
        let fullA = try #require(
            RemotePage.resolvedPairingURL(
                mode: .perDevice,
                baseURL: baseURL,
                activeDeviceID: devA,
                masked: false,
                server: server
            )
        )
        let maskedA = try #require(
            RemotePage.resolvedPairingURL(
                mode: .perDevice,
                baseURL: baseURL,
                activeDeviceID: devA,
                masked: true,
                server: server
            )
        )
        #expect(fullA.contains("token=\(tokenA)"))
        #expect(!fullA.contains(server.authToken))
        #expect(maskedA.contains("token=••••••••"))
        #expect(!maskedA.contains(tokenA))

        // Modo legado mantém compatibilidade com o token compartilhado
        let legacyFull = try #require(
            RemotePage.resolvedPairingURL(
                mode: .legacyShared,
                baseURL: baseURL,
                activeDeviceID: devA,
                masked: false,
                server: server
            )
        )
        let legacyMasked = try #require(
            RemotePage.resolvedPairingURL(
                mode: .legacyShared,
                baseURL: baseURL,
                activeDeviceID: devA,
                masked: true,
                server: server
            )
        )
        #expect(legacyFull.contains("token=\(server.authToken)"))
        #expect(legacyMasked.contains("token=••••••••"))
        #expect(!legacyMasked.contains(server.authToken))

        // Remover devA revoga apenas devA e não ressuscita token ao consultar resolvedPairingURL
        server.removeDevice(id: devA)
        #expect(server.deviceToken(for: devA) == nil)
        #expect(
            RemotePage.resolvedPairingURL(
                mode: .perDevice,
                baseURL: baseURL,
                activeDeviceID: devA,
                masked: false,
                server: server
            ) == nil
        )
        #expect(server.deviceToken(for: devA) == nil)

        // devB continua ativo e com o mesmo token
        #expect(server.deviceToken(for: devB) == tokenB)
        let fullB = try #require(
            RemotePage.resolvedPairingURL(
                mode: .perDevice,
                baseURL: baseURL,
                activeDeviceID: devB,
                masked: false,
                server: server
            )
        )
        #expect(fullB.contains("token=\(tokenB)"))
    }

    @Test("ensureDeviceToken e deviceTokenKind migram dispositivo legado e reutilizam token já emitido")
    @MainActor
    func ensureDeviceTokenIsIdempotentAndUpdatesKind() {
        let isolated = TestUserDefaults(prefix: "pr43-remote-migrate")
        defer { isolated.cleanup() }
        let storage = InMemoryRemoteBridgeTokenStorage()
        let server = RemoteBridgeServer(userDefaults: isolated.defaults, tokenStorage: storage)

        #expect(RemotePage.deviceTokenKind(for: "legacy-phone", on: server) == .legacyShared)
        #expect(RemotePage.deviceTokenKind(for: "legacy-phone", on: server).chipText == "Token legado")

        let issued = RemotePage.ensureDeviceToken(for: "legacy-phone", on: server)
        #expect(!issued.isEmpty)
        #expect(issued != server.authToken)
        #expect(RemotePage.deviceTokenKind(for: "legacy-phone", on: server) == .dedicated)
        #expect(RemotePage.deviceTokenKind(for: "legacy-phone", on: server).chipText == "Token individual")

        // Chamada repetida preserva o mesmo token sem invalidar o aparelho
        let reused = RemotePage.ensureDeviceToken(for: "legacy-phone", on: server)
        #expect(reused == issued)

        // Regenerar token legado (default revokeDeviceTokens: false) preserva token individual
        server.regenerateToken()
        #expect(server.deviceToken(for: "legacy-phone") == issued)

        // Revogação direta marca status como .revoked e novo ensureDeviceToken reemite token distinto
        server.revokeDeviceToken(for: "legacy-phone")
        #expect(RemotePage.deviceTokenKind(for: "legacy-phone", on: server) == .revoked)
        #expect(RemotePage.deviceTokenKind(for: "legacy-phone", on: server).chipText == "Revogado")

        let reissued = RemotePage.ensureDeviceToken(for: "legacy-phone", on: server)
        #expect(reissued != issued)
        #expect(RemotePage.deviceTokenKind(for: "legacy-phone", on: server) == .dedicated)
    }

    @Test("pairedDevice identifica vínculo ativo na lista de dispositivos conectados")
    @MainActor
    func pairedDeviceMatchesConnectedList() {
        let now = Date()
        let devices = [
            RemoteDeviceInfo(
                id: "iphone-a1b2c3d4",
                name: "iPhone 16",
                platform: "iOS",
                firstSeenAt: now,
                lastSeenAt: now,
                lastTranscriptionAt: nil,
                transcriptionCount: 3,
                lastProcessingMs: 42
            ),
        ]

        #expect(RemotePage.pairedDevice(for: nil, in: devices) == nil)
        #expect(RemotePage.pairedDevice(for: "", in: devices) == nil)
        #expect(RemotePage.pairedDevice(for: "outro-id", in: devices) == nil)
        #expect(RemotePage.pairedDevice(for: "iphone-a1b2c3d4", in: devices)?.name == "iPhone 16")
    }

    @Test("RemotePage renderiza com pareamento por dispositivo sem gravar tokens ociosos")
    @MainActor
    func remotePageRendersPerDeviceFlowWithoutSideEffects() throws {
        let isolated = TestUserDefaults(prefix: "pr43-remote-render")
        defer { isolated.cleanup() }
        let storage = InMemoryRemoteBridgeTokenStorage()
        let server = RemoteBridgeServer(userDefaults: isolated.defaults, tokenStorage: storage)

        let view = RemotePage()
            .environment(server)
            .frame(width: 720, height: 760)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        let image = try #require(renderer.nsImage)
        #expect(image.size.width > 0 && image.size.height > 0)
        // Renderizar a tela sem clicar em "Gerar QR" não deve criar tokens órfãos no Keychain/storage
        #expect(storage.readDeviceTokens().isEmpty)
    }

    // MARK: - Regressões das correções de warnings Swift

    @Test("SelectedTextReader.axElement usa unsafeDowncast com validação de CFTypeID")
    @MainActor
    func axElementDowncastSafety() {
        let systemWide: CFTypeRef = AXUIElementCreateSystemWide()
        let converted = SelectedTextReader.axElement(from: systemWide)
        #expect(converted != nil)

        #expect(SelectedTextReader.axElement(from: nil) == nil)
        #expect(SelectedTextReader.axElement(from: "nao-e-ax" as CFString) == nil)

        var range = CFRange(location: 2, length: 5)
        if let axVal = AXValueCreate(.cfRange, &range) {
            #expect(SelectedTextReader.axElement(from: axVal) == nil)
        }
    }

    @Test("RemoteChunkedBodyDecoder processa trailers válidos, múltiplos e limites após limpeza de let/var")
    func chunkedDecoderTrailersBehavior() {
        // Múltiplas linhas de trailer terminando com CRLF vazio
        let multiTrailer = Data("3\r\nabc\r\n0\r\nX-One: 1\r\nX-Two: 2\r\n\r\n".utf8)
        var decoder = RemoteChunkedBodyDecoder(maxBodyBytes: 1024, maxTrailerBytes: 64)
        let res = decoder.feed(multiTrailer[...])
        #expect(res == .complete(Data("abc".utf8)))

        // Trailer excedendo maxTrailerBytes retorna 400
        let hugeTrailer = Data("0\r\nX-Big: \(String(repeating: "a", count: 40))\r\n\r\n".utf8)
        var tightDecoder = RemoteChunkedBodyDecoder(maxBodyBytes: 1024, maxTrailerBytes: 16)
        if case .invalid(let status, _) = tightDecoder.feed(hugeTrailer[...]) {
            #expect(status == 400)
        } else {
            Issue.record("Esperado 400 quando trailer excede maxTrailerBytes")
        }

        // Trailer malformado (CR seguido de byte diferente de LF) retorna 400
        let malformedTrailer = Data("0\r\nX-Bad: 1\rX\r\n\r\n".utf8)
        var badDecoder = RemoteChunkedBodyDecoder(maxBodyBytes: 1024, maxTrailerBytes: 64)
        if case .invalid(let status, _) = badDecoder.feed(malformedTrailer[...]) {
            #expect(status == 400)
        } else {
            Issue.record("Esperado 400 para trailer malformado")
        }
    }

    @Test("TranscriptionStore mantém sinalização de requiresRecovery quando saveJSON falha")
    @MainActor
    func transcriptionStoreSaveFailureSignalsRecovery() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zspeak-pr43-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let isolated = TestUserDefaults(prefix: "pr43-store")
        defer { isolated.cleanup() }

        let store = TranscriptionStore(baseDirectory: dir, userDefaults: isolated.defaults)
        #expect(!store.requiresRecovery)

        // Bloqueia gravação de history.json criando um diretório no lugar do arquivo
        let historyFile = dir.appendingPathComponent("history.json")
        try FileManager.default.createDirectory(at: historyFile, withIntermediateDirectories: true)

        _ = store.addRecord(
            text: "Teste falha de escrita",
            modelName: "Parakeet",
            duration: 1.0,
            targetAppName: "Xcode",
            samples: nil
        )
        await store.waitForPendingSavesAsync()

        // Aguarda hop para @MainActor do Task { @MainActor [weak self] in self?.requiresRecovery = true }
        for _ in 0..<50 where !store.requiresRecovery {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.requiresRecovery)
    }
}
