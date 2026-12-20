import AppKit
import ApplicationServices
import Foundation
import Testing
@testable import zspeak

@Suite("Onda 1 macOS - MU-1 / MU-4 / MU-5 / MU-6 / SC-4 / SC-7")
@MainActor
struct Onda1MacUXTests {

    // MARK: - Helpers

    private func makeTmpDir(prefix: String = "zspeak-onda1-mac-ux") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func posixMode(of url: URL) throws -> Int {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let perms = try #require(attrs[.posixPermissions] as? NSNumber)
        return perms.intValue & 0o777
    }

    // MARK: - MU-1: AXUIElement type safety + timeout + suspensão de polling com event tap

    @Test("MU-1: SelectedTextReader rejeita CFTypeRef inesperado e define timeout de 0.15s")
    func testSelectedTextReaderAXTypeSafetyAndTimeout() {
        #expect(SelectedTextReader.axMessagingTimeout == 0.15)
        #expect(TextInserter.axMessagingTimeout == 0.15)
        #expect(SelectedTextReader.axElement(from: nil) == nil)
        #expect(SelectedTextReader.axElement(from: "não-é-AXUIElement" as CFString) == nil)
        #expect(SelectedTextReader.axElement(from: NSNumber(value: 42)) == nil)

        let systemElement = AXUIElementCreateSystemWide()
        #expect(SelectedTextReader.axElement(from: systemElement) != nil)
    }

    @Test("MU-1: SelectionTranslationCoordinator suspende polling de 350ms quando event tap está ativo")
    func testAmbientPollingSuspendedWhenEventTapActive() async throws {
        #expect(SelectionTranslationCoordinator.shouldPollAmbientSelection(isEnabled: false, isEventTapActive: false) == false)
        #expect(SelectionTranslationCoordinator.shouldPollAmbientSelection(isEnabled: true, isEventTapActive: true) == false)
        #expect(SelectionTranslationCoordinator.shouldPollAmbientSelection(isEnabled: true, isEventTapActive: false) == true)

        let reader = Onda1FakeSelectionReader(selection: nil)
        let llm = Onda1FakeLLM()
        var tapSucceeds = true

        let coordinator = SelectionTranslationCoordinator(
            llmManager: llm,
            selectionReader: reader,
            ambientLookupEnabled: true,
            eventTapInstaller: { tapSucceeds }
        )
        defer { coordinator.setAmbientLookupEnabled(false) }

        #expect(coordinator.isAmbientEventTapActive == true)
        #expect(coordinator.isAmbientSelectionPollingActive == false)

        tapSucceeds = false
        coordinator.refreshAmbientLookupEventTap()
        #expect(coordinator.isAmbientEventTapActive == false)
        #expect(coordinator.isAmbientSelectionPollingActive == true)

        tapSucceeds = true
        coordinator.refreshAmbientLookupEventTap()
        #expect(coordinator.isAmbientEventTapActive == true)
        #expect(coordinator.isAmbientSelectionPollingActive == false)
    }

    // MARK: - MU-4: ClipboardSnapshot com teto de bytes e bloqueio de UTIs pesados/promises

    @Test("MU-4: ClipboardSnapshot ignora UTIs pesados/promises sem materializar provider lazy")
    func testClipboardSnapshotSkipsHeavyUTIsAndPromisesWithoutMaterializing() {
        let heavyTypes: [NSPasteboard.PasteboardType] = [
            .png,
            .tiff,
            .pdf,
            NSPasteboard.PasteboardType("public.mpeg-4"),
            NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-content"),
            NSPasteboard.PasteboardType("NSFilesPromisePboardType"),
            NSPasteboard.PasteboardType("com.apple.flat-rtfd"),
        ]

        for heavyType in heavyTypes {
            #expect(ClipboardSnapshot.shouldSkipType(heavyType) == true, "Esperado skip para \(heavyType.rawValue)")
        }
        #expect(ClipboardSnapshot.shouldSkipType(.string) == false)
        #expect(ClipboardSnapshot.shouldSkipType(.html) == false)

        let pasteboard = NSPasteboard.withUniqueName()
        pasteboard.clearContents()

        let provider = CountingPasteboardProvider(payloads: [
            .png: Data(repeating: 0xAA, count: 64),
            .pdf: Data(repeating: 0xBB, count: 64),
            NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-content"): Data(repeating: 0xCC, count: 64),
        ])
        let item = NSPasteboardItem()
        item.setDataProvider(
            provider,
            forTypes: [
                .png,
                .pdf,
                NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-content"),
            ]
        )
        pasteboard.writeObjects([item])

        let snapshot = ClipboardSnapshot.capture(from: pasteboard)
        #expect(snapshot.isEmpty == true)
        #expect(snapshot.wasSkipped == true)
        #expect(provider.requestedTypes.isEmpty)

        // restoreIncludingEmpty NÃO deve apagar o conteúdo original quando a captura foi skipped
        let originalChangeCount = pasteboard.changeCount
        #expect(snapshot.restoreIncludingEmpty(to: pasteboard, ifChangeCountIs: originalChangeCount) == false)
        #expect(pasteboard.types?.contains(.png) == true)
    }

    @Test("MU-4: ClipboardSnapshot respeita tetos por tipo, total e quantidade de itens")
    func testClipboardSnapshotEnforcesByteAndItemCaps() {
        let pasteboard = NSPasteboard.withUniqueName()
        pasteboard.clearContents()

        // Teto por tipo
        pasteboard.setString(String(repeating: "x", count: 32), forType: .string)
        let overPerType = ClipboardSnapshot.capture(from: pasteboard, maxBytesPerType: 16, maxTotalBytes: 1024)
        #expect(overPerType.isEmpty == true)
        #expect(overPerType.wasSkipped == true)

        // Teto total somando múltiplos types
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setData(Data(repeating: 1, count: 12), forType: .string)
        item.setData(Data(repeating: 2, count: 12), forType: .html)
        pasteboard.writeObjects([item])
        let overTotal = ClipboardSnapshot.capture(from: pasteboard, maxBytesPerType: 16, maxTotalBytes: 20)
        #expect(overTotal.isEmpty == true)
        #expect(overTotal.wasSkipped == true)

        // Teto de quantidade de itens
        pasteboard.clearContents()
        let manyItems = (0..<5).map { idx -> NSPasteboardItem in
            let entry = NSPasteboardItem()
            entry.setString("item-\(idx)", forType: .string)
            return entry
        }
        pasteboard.writeObjects(manyItems)
        let overCount = ClipboardSnapshot.capture(from: pasteboard, maxItemCount: 3)
        #expect(overCount.isEmpty == true)
        #expect(overCount.wasSkipped == true)

        // Dentro dos limites funciona normalmente
        let withinLimits = ClipboardSnapshot.capture(from: pasteboard, maxBytesPerType: 64, maxTotalBytes: 256, maxItemCount: 10)
        #expect(withinLimits.isEmpty == false)
        #expect(withinLimits.wasSkipped == false)
    }

    // MARK: - MU-5: Erros observáveis em saveJSON() e flags de seed/migração somente após escrita atômica

    @Test("MU-5: VocabularyStore, CorrectionPromptStore e BenchmarkStore expõem erro e não gravam flags em falha")
    func testStoresDoNotWriteSeedFlagsOnSaveFailure() throws {
        // 1. VocabularyStore: cria diretório chamado vocabulary.json para forçar falha de write atômico
        let vocabDir = try makeTmpDir(prefix: "zspeak-vocab-fail")
        defer { try? FileManager.default.removeItem(at: vocabDir) }
        try FileManager.default.createDirectory(
            at: vocabDir.appendingPathComponent("vocabulary.json"),
            withIntermediateDirectories: true
        )

        let vocabStore = VocabularyStore(baseDirectory: vocabDir)
        #expect(vocabStore.lastSaveError != nil)
        #expect(!FileManager.default.fileExists(atPath: vocabDir.appendingPathComponent(".vocab_defaults_seeded").path))
        #expect(!FileManager.default.fileExists(atPath: vocabDir.appendingPathComponent(".vocab_ptbr_hygiene_v8").path))

        // 2. CorrectionPromptStore: idem para correction-prompts.json
        let promptDir = try makeTmpDir(prefix: "zspeak-prompt-fail")
        defer { try? FileManager.default.removeItem(at: promptDir) }
        try FileManager.default.createDirectory(
            at: promptDir.appendingPathComponent("correction-prompts.json"),
            withIntermediateDirectories: true
        )

        let promptStore = CorrectionPromptStore(baseDirectory: promptDir)
        #expect(promptStore.lastSaveError != nil)
        #expect(!FileManager.default.fileExists(atPath: promptDir.appendingPathComponent(".correction_prompts_defaults_seeded").path))
        #expect(!FileManager.default.fileExists(atPath: promptDir.appendingPathComponent(".correction_prompts_defaults_seeded_v2").path))
    }

    @Test("MU-5: BenchmarkStore publica lastSaveError após falha assíncrona em fixtures.json")
    func testBenchmarkStorePublishesSaveErrorAsync() async throws {
        let benchDir = try makeTmpDir(prefix: "zspeak-bench-async")
        defer { try? FileManager.default.removeItem(at: benchDir) }

        let benchStore = BenchmarkStore(baseDirectory: benchDir)
        try FileManager.default.createDirectory(
            at: benchDir.appendingPathComponent("fixtures.json"),
            withIntermediateDirectories: true
        )
        benchStore.addFixture(name: "Falha", expectedText: "Texto", audioFileName: "x.wav", duration: 1.0)
        benchStore.waitForPendingSaves()

        try await waitUntilOnMain(timeout: .seconds(5)) {
            benchStore.lastSaveError != nil
        }
        #expect(benchStore.lastSaveError != nil)
    }

    // MARK: - MU-6: ESC global não consome toast .info e tradução não limpa AppState.errorMessage

    @Test("MU-6: ESC global ignora toasts .info/.warning e permite tradução, modal e .error")
    func testEscapeOverlayPolicyIgnoresInfoAndWarningToasts() {
        #expect(
            HotkeyManager.shouldConsumeEscapeForOverlay(
                isSelectionTranslationVisible: false,
                transientNoticeKind: .info
            ) == false
        )
        #expect(
            HotkeyManager.shouldConsumeEscapeForOverlay(
                isSelectionTranslationVisible: false,
                transientNoticeKind: .warning
            ) == false
        )
        #expect(
            HotkeyManager.shouldConsumeEscapeForOverlay(
                isSelectionTranslationVisible: false,
                transientNoticeKind: nil
            ) == false
        )
        #expect(
            HotkeyManager.shouldConsumeEscapeForOverlay(
                isSelectionTranslationVisible: false,
                transientNoticeKind: .error
            ) == true
        )
        #expect(
            HotkeyManager.shouldConsumeEscapeForOverlay(
                isSelectionTranslationVisible: true,
                transientNoticeKind: nil
            ) == true
        )
        #expect(
            HotkeyManager.shouldConsumeEscapeForOverlay(
                isSelectionTranslationVisible: false,
                transientNoticeKind: .info,
                isModalVisible: true
            ) == true
        )
    }

    @Test("MU-6: iniciar ou dispensar tradução não limpa AppState.errorMessage de ditado")
    func testSelectionTranslationDismissDoesNotClearAppStateError() async throws {
        let appState = AppState(skipBundlePermissionCheck: true)
        appState.errorMessage = "Erro ativo de ditado"

        var observedErrors: [String?] = []
        let coordinator = SelectionTranslationCoordinator(
            llmManager: Onda1FakeLLM(),
            selectionReader: Onda1FakeSelectionReader(selection: nil),
            ambientLookupEnabled: false
        )
        coordinator.onErrorMessageChange = { observedErrors.append($0) }
        coordinator.errorMessage = "Erro de tradução"
        coordinator.dismiss()
        #expect(observedErrors == ["Erro de tradução"])

        // Também valida no próprio AppState (sem precisar passar pelo ZSpeakApp.init)
        appState.selectionTranslationCoordinator.dismiss()
        #expect(appState.errorMessage == "Erro ativo de ditado")
        appState.translateSelection()
        #expect(appState.errorMessage == "Erro ativo de ditado")
        appState.dismissSelectionTranslation()
        #expect(appState.errorMessage == "Erro ativo de ditado")
    }

    // MARK: - SC-4: HTTPS obrigatório fora de loopback, sessionId validado e override de defaultBaseURL

    @Test("SC-4: CloudSyncClient exige https remoto, permite http apenas em loopback e valida sessionId")
    func testCloudSyncClientURLAndSessionIDValidation() async throws {
        // HTTPS válido
        #expect(MacCloudSyncClient.isAllowedBaseURL("https://cloud.example.com:8444") == true)
        // HTTP loopback permitido
        #expect(MacCloudSyncClient.isAllowedBaseURL("http://localhost:3000") == true)
        #expect(MacCloudSyncClient.isAllowedBaseURL("http://127.0.0.1:8080") == true)
        #expect(MacCloudSyncClient.isAllowedBaseURL("http://[::1]:8080") == true)
        // HTTP remoto ou esquemas inválidos bloqueados
        #expect(MacCloudSyncClient.isAllowedBaseURL("http://cloud.example.com") == false)
        #expect(MacCloudSyncClient.isAllowedBaseURL("http://192.168.1.10:8080") == false)
        #expect(MacCloudSyncClient.isAllowedBaseURL("http://localhost.evil.com") == false)
        #expect(MacCloudSyncClient.isAllowedBaseURL("http://127.0.0.1.evil.com") == false)
        #expect(MacCloudSyncClient.isAllowedBaseURL("ftp://cloud.example.com") == false)
        #expect(MacCloudSyncClient.isAllowedBaseURL("") == false)

        // sessionId malicioso/inválido rejeitado
        for badID in ["", "   ", ".", "..", "a/b", "../logout", "abc?x=1", "abc#frag", "abc%2fdef", "a\\b", "a b"] {
            #expect(throws: MacCloudAPIError.invalidURL) {
                _ = try MacCloudSyncClient.validatedSessionIDPathComponent(badID)
            }
        }
        #expect(try MacCloudSyncClient.validatedSessionIDPathComponent("sess_123-abc.def") == "sess_123-abc.def")

        // Chamada real ao client falha com .invalidURL sem disparar rede
        let client = MacCloudSyncClient(deviceName: "TestMac", appVersion: "1.0.108")
        await #expect(throws: MacCloudAPIError.invalidURL) {
            _ = try await client.authConfig(baseURL: "http://evil.example.com")
        }
        await #expect(throws: MacCloudAPIError.invalidURL) {
            try await client.revokeSession(baseURL: "https://cloud.example.com", token: "tok", sessionId: "../logout")
        }
    }

    @Test("SC-4: MacCloudAccountStore aceita override de defaultBaseURL via env/Info.plist e rejeita http remoto")
    func testAccountStoreDefaultBaseURLOverride() {
        let fromEnv = MacCloudAccountStore.resolveDefaultBaseURL(
            environment: [MacCloudAccountStore.baseURLEnvironmentKey: "https://env.example.com/"],
            infoDictionary: [MacCloudAccountStore.baseURLInfoPlistKey: "https://plist.example.com/"]
        )
        #expect(fromEnv == "https://env.example.com")

        let fromPlist = MacCloudAccountStore.resolveDefaultBaseURL(
            environment: [:],
            infoDictionary: [MacCloudAccountStore.baseURLInfoPlistKey: "https://plist.example.com/"]
        )
        #expect(fromPlist == "https://plist.example.com")

        // Override inseguro via http remoto é ignorado e cai para fallback seguro
        let insecureIgnored = MacCloudAccountStore.resolveDefaultBaseURL(
            environment: [MacCloudAccountStore.baseURLEnvironmentKey: "http://insecure.example.com"],
            infoDictionary: [MacCloudAccountStore.baseURLInfoPlistKey: "https://plist.example.com"]
        )
        #expect(insecureIgnored == "https://plist.example.com")

        let fallback = MacCloudAccountStore.resolveDefaultBaseURL(environment: [:], infoDictionary: [:])
        #expect(fallback.hasPrefix("https://"))
    }

    // MARK: - SC-7: Permissões 0o700/0o600 na criação + limpeza de backups antigos

    @Test("SC-7: pending-* e .pre-cloud-sync.bak ficam em pasta 0o700 com arquivo 0o600 e backups antigos são limpos")
    func testCloudSyncPrivatePermissionsAndBackupCleanup() async throws {
        let dir = try makeTmpDir(prefix: "zspeak-sc7")
        defer { try? FileManager.default.removeItem(at: dir) }

        let isolated = TestUserDefaults(prefix: "com.zspeak.test.sc7")
        defer { isolated.cleanup() }

        let vocabStore = VocabularyStore(baseDirectory: dir)
        let transStore = TranscriptionStore(baseDirectory: dir, userDefaults: isolated.defaults)
        let promptStore = CorrectionPromptStore(baseDirectory: dir)
        let accountStore = MacCloudAccountStore(userDefaults: isolated.defaults, tokenStorage: InMemoryMacCloudTokenStorage())
        let mockClient = Onda1SyncClientMock()

        let user = MacCloudUserProfile(
            id: UUID().uuidString.lowercased(),
            email: "sc7@zspeak.dev",
            name: "SC7",
            entitlements: ["zspeak-desktop"],
            createdAt: "2026-12-01T10:00:00Z"
        )
        await mockClient.seed(user: user, token: "tok-sc7")

        let manager = CloudSyncManager(
            accountStore: accountStore,
            client: mockClient,
            userDefaults: isolated.defaults,
            appSupportDirectory: dir,
            periodicPullInterval: 0,
            observeSystemEvents: false
        )
        manager.attach(
            appState: AppState(skipBundlePermissionCheck: true),
            vocabularyStore: vocabStore,
            transcriptionStore: transStore,
            promptStore: promptStore
        )

        // Cria backup legado em 0o644 para validar migração segura para a pasta 0o700
        let legacyBackup = dir.appendingPathComponent("history.json.pre-cloud-sync.bak")
        try Data("{\"legacy\":true}".utf8).write(to: legacyBackup)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: legacyBackup.path)

        try await manager.login(email: user.email, password: "Password123")

        let privateDir = CloudSyncManager.privateSyncDirectory(in: dir)
        #expect(try posixMode(of: privateDir) == 0o700)
        #expect(!FileManager.default.fileExists(atPath: legacyBackup.path))

        let migratedBackup = privateDir.appendingPathComponent("history.json.pre-cloud-sync.bak")
        #expect(FileManager.default.fileExists(atPath: migratedBackup.path))
        #expect(try posixMode(of: migratedBackup) == 0o600)

        // Registro localOnly gera pending-*.json no logout dentro da pasta 0o700 com modo 0o600
        _ = transStore.addRecord(
            text: "Nota privada",
            modelName: "Teste",
            duration: 1.0,
            targetAppName: nil,
            samples: nil,
            localOnly: true
        )
        await manager.logout()

        let pendingFile = try manager.pendingURL(for: user.id)
        #expect(FileManager.default.fileExists(atPath: pendingFile.path))
        #expect(pendingFile.deletingLastPathComponent() == privateDir)
        #expect(try posixMode(of: privateDir) == 0o700)
        #expect(try posixMode(of: pendingFile) == 0o600)

        // Testa rotina de limpeza de backups antigos
        let recentBackup = privateDir.appendingPathComponent("vocabulary.json.pre-cloud-sync.bak")
        try CloudSyncManager.writePrivateFile(Data("old".utf8), to: migratedBackup)
        try CloudSyncManager.writePrivateFile(Data("new".utf8), to: recentBackup)
        let now = Date()
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-(45 * 24 * 60 * 60))],
            ofItemAtPath: migratedBackup.path
        )
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-(2 * 24 * 60 * 60))],
            ofItemAtPath: recentBackup.path
        )

        let removed = manager.cleanupOldPreCloudBackups(
            olderThan: 30 * 24 * 60 * 60,
            referenceDate: now
        )
        #expect(removed == 1)
        #expect(!FileManager.default.fileExists(atPath: migratedBackup.path))
        #expect(FileManager.default.fileExists(atPath: recentBackup.path))
        #expect(FileManager.default.fileExists(atPath: pendingFile.path))
    }
}

// MARK: - Test Doubles

private final class CountingPasteboardProvider: NSObject, NSPasteboardItemDataProvider {
    let payloads: [NSPasteboard.PasteboardType: Data]
    private(set) var requestedTypes: [NSPasteboard.PasteboardType] = []

    init(payloads: [NSPasteboard.PasteboardType: Data]) {
        self.payloads = payloads
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        requestedTypes.append(type)
        if let data = payloads[type] {
            item.setData(data, forType: type)
        }
    }
}

@MainActor
private struct Onda1FakeSelectionReader: SelectedTextReading {
    let selection: SelectedTextSelection?

    func readSelectedText(
        preferSavedFocusedApp: Bool,
        allowClipboardFallback: Bool
    ) async throws -> SelectedTextSelection {
        guard let selection else { throw SelectedTextReadError.noSelection }
        return selection
    }
}

private actor Onda1FakeLLM: LLMCorrecting {
    var modelState: LLMCorrectionManager.ModelState = .ready
    var selectedModel: LLMModelOption = .defaultModel

    func setKeepAlive(_ alive: Bool) {}
    func selectModel(id: String) -> LLMCorrectionManager.ModelState { modelState }
    func downloadModel() async throws {}
    func downloadProgressSnapshot() -> LLMDownloadProgressSnapshot? { nil }
    func cancelDownloadAndCleanup() throws {}
    func loadModel() async throws {}
    func deleteModel() throws {}
    func deleteModel(id: String) throws {}
    func modelSizeOnDisk() -> Int64? { nil }
    func cachedModelsOnDisk() -> [LLMCorrectionManager.CachedModelInfo] { [] }
    func correct(text: String, systemPrompt: String, maxTokens: Int, onPartial: (@Sendable (String) -> Void)?) async throws -> String { text }
    func translate(text: String, targetLanguage: String, maxTokens: Int, onPartial: (@Sendable (String) -> Void)?) async throws -> String { text }
    func translateTerm(term: String, context: String?, targetLanguage: String, maxTokens: Int, onPartial: (@Sendable (String) -> Void)?) async throws -> String { term }
}

private actor Onda1SyncClientMock: MacCloudSyncClientProtocol {
    private var user: MacCloudUserProfile?
    private var token: String?

    func seed(user: MacCloudUserProfile, token: String) {
        self.user = user
        self.token = token
    }

    func register(baseURL: String, name: String, email: String, password: String, inviteCode: String?) async throws -> MacCloudAuthResponse {
        throw MacCloudAPIError.invalidURL
    }

    func login(baseURL: String, email: String, password: String) async throws -> MacCloudAuthResponse {
        guard let user, let token else { throw MacCloudAPIError.unauthenticated }
        return MacCloudAuthResponse(ok: true, token: token, expiresAt: "2027-02-01T00:00:00Z", user: user, session: nil)
    }

    func logout(baseURL: String, token: String) async throws {}
    func me(baseURL: String, token: String) async throws -> MacCloudMeResponse {
        guard let user else { throw MacCloudAPIError.unauthenticated }
        return MacCloudMeResponse(ok: true, user: user, session: nil)
    }
    func changePassword(baseURL: String, token: String, currentPassword: String, newPassword: String, revokeOtherSessions: Bool) async throws {}
    func listSessions(baseURL: String, token: String) async throws -> [MacCloudSessionInfo] { [] }
    func revokeSession(baseURL: String, token: String, sessionId: String) async throws {}

    func pullSync(baseURL: String, token: String, since: String?, cursor: String?, limit: Int?) async throws -> MacCloudSyncPullResponse {
        MacCloudSyncPullResponse(
            ok: true,
            serverTime: "2026-12-01T12:00:00.000Z",
            nextCursor: "v1.ok",
            hasMore: false,
            vocabulary: [],
            transcriptions: [],
            correctionPrompts: [],
            preferences: nil
        )
    }

    func pushSync(baseURL: String, token: String, payload: MacCloudSyncPushRequest) async throws -> MacCloudSyncPushResponse {
        MacCloudSyncPushResponse(
            ok: true,
            serverTime: "2026-12-01T12:00:01.000Z",
            applied: MacCloudSyncPushApplied(
                vocabulary: payload.vocabulary.count,
                transcriptions: payload.transcriptions.count,
                correctionPrompts: payload.correctionPrompts.count,
                preferences: payload.preferences != nil,
                skippedCrossTenant: 0
            ),
            rekeyedVocabularyIds: nil
        )
    }
}
