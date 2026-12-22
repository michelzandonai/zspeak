import Foundation
import Testing
@testable import zspeak

/// Após uma atualização, o macOS pede a senha antes de entregar itens do Keychain.
/// A abertura do app não pode ficar parada esperando essa resposta.
@Suite("Abertura do app com Keychain aguardando senha")
@MainActor
struct StartupKeychainTests {
    @Test("Acesso remoto não lê o Keychain na abertura e só escuta após a resposta")
    func remoteBridgeDefersKeychain() async throws {
        let isolated = TestUserDefaults(prefix: "startup-keychain-remote")
        defer { isolated.cleanup() }
        let storage = PromptingTokenStorage(token: "token-salvo", deviceTokens: ["iphone": "token-iphone"])
        let server = RemoteBridgeServer(
            userDefaults: isolated.defaults,
            tokenStorage: storage,
            defersCredentialLoading: true
        )
        #expect(storage.readCount == 0)
        #expect(!server.credentialsLoaded)

        let start = Task { try await server.startAndWaitUntilReady(port: 0) }
        try await waitUntil { storage.readCount > 0 }
        #expect(!server.isRunning)
        #expect(server.authToken.isEmpty)

        storage.answerPrompt()
        #expect(try await start.value > 0)
        #expect(server.authToken == "token-salvo")
        #expect(server.deviceToken(for: "iphone") == "token-iphone")
        #expect(!storage.wasReadOnMainThread)
        server.stop()
    }

    @Test("Leituras simultâneas compartilham um único pedido de senha")
    func remoteBridgeSharesRead() async throws {
        let isolated = TestUserDefaults(prefix: "startup-keychain-shared")
        defer { isolated.cleanup() }
        let storage = PromptingTokenStorage(token: "token-salvo")
        storage.answerPrompt()
        let server = RemoteBridgeServer(
            userDefaults: isolated.defaults,
            tokenStorage: storage,
            defersCredentialLoading: true
        )
        async let first: Void = server.loadCredentials()
        async let second: Void = server.loadCredentials()
        _ = await (first, second)
        #expect(server.credentialsLoaded)
        #expect(storage.readCount == 1)
    }

    @Test("Parear antes da leitura não apaga os dispositivos já pareados")
    func pairingBeforeLoadKeepsDevices() {
        let isolated = TestUserDefaults(prefix: "startup-keychain-pair")
        defer { isolated.cleanup() }
        let storage = InMemoryRemoteBridgeTokenStorage(
            initialToken: "token-salvo",
            initialDeviceTokens: ["iphone": "token-iphone"]
        )
        let server = RemoteBridgeServer(
            userDefaults: isolated.defaults,
            tokenStorage: storage,
            defersCredentialLoading: true
        )
        // Aparelho já pareado: o QR reaproveita o token, sem derrubar o celular.
        #expect(RemotePage.ensureDeviceToken(for: "iphone", on: server) == "token-iphone")
        server.issueDeviceToken(for: "pixel")
        #expect(storage.readDeviceTokens()["iphone"] == "token-iphone")
        #expect(storage.readDeviceTokens()["pixel"] != nil)
        #expect(server.authToken == "token-salvo")
    }

    @Test("Negar a senha preserva os pareamentos e permite tentar de novo")
    func deniedPromptKeepsTokens() async {
        let isolated = TestUserDefaults(prefix: "startup-keychain-denied")
        defer { isolated.cleanup() }
        let storage = PromptingTokenStorage(token: "token-salvo", deviceTokens: ["iphone": "token-iphone"])
        storage.answerPrompt()
        storage.denied = true
        let server = RemoteBridgeServer(
            userDefaults: isolated.defaults,
            tokenStorage: storage,
            defersCredentialLoading: true
        )
        await server.loadCredentials()
        #expect(!server.credentialsLoaded)
        #expect(server.tokenPersistenceError != nil)
        #expect(server.issueDeviceToken(for: "pixel").isEmpty)
        #expect(storage.readDeviceTokens() == ["iphone": "token-iphone"])
        await #expect(throws: (any Error).self) { try await server.startAndWaitUntilReady(port: 0) }

        storage.denied = false
        await server.loadCredentials()
        #expect(server.authToken == "token-salvo")
        #expect(server.deviceToken(for: "iphone") == "token-iphone")
        #expect(server.tokenPersistenceError == nil)
    }

    @Test("Conta em nuvem abre sem ler o Keychain na main thread e mantém a sessão")
    func cloudSyncDefersKeychain() async throws {
        let isolated = TestUserDefaults(prefix: "startup-keychain-cloud")
        defer { isolated.cleanup() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let storage = PromptingTokenStorage(token: "token-nuvem")
        let account = MacCloudAccountStore(
            userDefaults: isolated.defaults,
            tokenStorage: storage,
            defersTokenRead: true
        )
        // Endereço local fechado: a sincronização falha sem sair da máquina.
        account.baseURL = "http://127.0.0.1:9"
        account.currentUser = MacCloudUserProfile(
            id: "u1", email: "teste@zspeak.dev", name: "Teste", entitlements: [], createdAt: "2026-12-22T10:00:00Z"
        )
        let manager = CloudSyncManager(
            accountStore: account,
            userDefaults: isolated.defaults,
            appSupportDirectory: dir,
            periodicPullInterval: 0,
            observeSystemEvents: false
        )
        manager.attach(
            appState: AppState(skipBundlePermissionCheck: true),
            vocabularyStore: VocabularyStore(baseDirectory: dir),
            transcriptionStore: TranscriptionStore(baseDirectory: dir, userDefaults: isolated.defaults),
            promptStore: CorrectionPromptStore(baseDirectory: dir)
        )
        #expect(!manager.isAuthenticated)
        #expect(!manager.isSessionExpired, "Aguardar a senha não é sessão expirada")

        storage.answerPrompt()
        try await waitUntilOnMain { manager.isAuthenticated }
        #expect(!manager.isSessionExpired)
        #expect(!storage.wasReadOnMainThread)
        #expect(storage.readCount == 1)
        await manager.logout()
    }
}

/// Simula o diálogo do macOS: a leitura só retorna depois de `answerPrompt()`.
/// O limite evita travar a suíte se a leitura voltar para a main thread.
private final class PromptingTokenStorage: RemoteBridgeTokenStorageProtocol, MacCloudTokenStorageProtocol, @unchecked Sendable {
    private let condition = NSCondition()
    private var answered = false
    private var reads = 0
    private var readOnMain = false
    private var token: String?
    private var devices: [String: String]
    private var isDenied = false

    init(token: String?, deviceTokens: [String: String] = [:]) {
        self.token = token
        self.devices = deviceTokens
    }

    var denied: Bool {
        get { condition.withLock { isDenied } }
        set { condition.withLock { isDenied = newValue } }
    }

    func loadStoredTokens() throws -> RemoteBridgeStoredTokens {
        if denied { throw RemoteBridgeKeychainError(status: errSecAuthFailed) }
        return RemoteBridgeStoredTokens(token: readToken(), deviceTokens: readDeviceTokens())
    }

    var readCount: Int { condition.withLock { reads } }
    var wasReadOnMainThread: Bool { condition.withLock { readOnMain } }

    func answerPrompt() {
        condition.withLock {
            answered = true
            condition.broadcast()
        }
    }

    func readToken() -> String? {
        condition.withLock {
            reads += 1
            readOnMain = readOnMain || Thread.isMainThread
            let deadline = Date().addingTimeInterval(4)
            while !answered, condition.wait(until: deadline) {}
            return token
        }
    }

    @discardableResult
    func saveToken(_ token: String) -> Bool {
        condition.withLock { self.token = token }
        return true
    }

    func saveToken(_ token: String) {
        condition.withLock { self.token = token }
    }

    func clearToken() { condition.withLock { token = nil } }
    func readDeviceTokens() -> [String: String] { condition.withLock { devices } }

    @discardableResult
    func saveDeviceTokens(_ tokens: [String: String]) -> Bool {
        condition.withLock { devices = tokens }
        return true
    }
}
