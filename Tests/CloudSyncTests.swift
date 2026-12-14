import Foundation
import Testing
@testable import zspeak

@Suite("CloudSync")
@MainActor
struct CloudSyncTests {
    private func makeTmpDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-mac-cloud-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeIsolatedDefaults() -> (UserDefaults, TestUserDefaults) {
        let isolated = TestUserDefaults(prefix: "com.zspeak.test.cloud")
        return (isolated.defaults, isolated)
    }

    private func cleanupIsolatedDefaults(_ defaults: UserDefaults, suite isolated: TestUserDefaults) {
        _ = defaults
        isolated.cleanup()
    }

    @Test("MacCloudAccountStore isola token no Keychain sem vazar para UserDefaults")
    func testAccountStoreIsolatesTokenFromUserDefaults() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { cleanupIsolatedDefaults(defaults, suite: suite) }

        let tokenStorage = InMemoryMacCloudTokenStorage()
        let store = MacCloudAccountStore(userDefaults: defaults, tokenStorage: tokenStorage)
        let profile = MacCloudUserProfile(
            id: UUID().uuidString.lowercased(),
            email: "michelzandonai@gmail.com",
            name: "Michel Zandonai",
            entitlements: ["zspeak-desktop", "zspeak-mobile"],
            createdAt: "2026-11-30T10:00:00Z"
        )

        store.saveAuthSession(token: "mac-secret-token", user: profile)
        store.lastSyncAt = "2026-11-30T10:10:00Z"
        store.syncCursor = "v1.cursor-abc"
        store.lastSyncedUserId = profile.id

        #expect(store.token == "mac-secret-token")
        #expect(store.currentUser == profile)
        #expect(store.syncCursor == "v1.cursor-abc")
        let domain = defaults.persistentDomain(forName: suite.suiteName) ?? [:]
        #expect(domain.values.contains { String(describing: $0).contains("mac-secret-token") } == false)

        store.clearTokenOnly()
        #expect(store.token == nil)
        #expect(store.currentUser == profile)
        #expect(store.syncCursor == "v1.cursor-abc")

        store.clearSession()
        #expect(store.token == nil)
        #expect(store.currentUser == nil)
        #expect(store.lastSyncAt == nil)
        #expect(store.syncCursor == nil)
    }

    @Test("MacCloudAccountStore padrão sob testes usa storage em memória sem tocar Keychain real")
    func testAccountStoreDefaultUnderUnitTestsAvoidsRealKeychain() {
        let store = MacCloudAccountStore()
        #expect(store.usesKeychainTokenStorage == false)
    }

    @Test("VocabularyStore atualiza updatedAt em save() inline, aplica tombstones e faz rekey")
    func testVocabularyStoreSyncAndInlineSaveTimestamp() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = VocabularyStore(baseDirectory: dir)
        store.resetForAccountSwitch()

        var mutationCount = 0
        store.onLocalMutation = { mutationCount += 1 }

        store.addEntry(term: "LangGraph", aliases: ["lang graph"], weight: 12.0)
        #expect(mutationCount == 1)

        guard let added = store.entries.first else {
            Issue.record("Entrada esperada")
            return
        }
        let initialUpdatedAt = added.updatedAt

        // Simula edição inline feita pelo Binding da UI e chamada de store.save()
        Thread.sleep(forTimeInterval: 0.02)
        store.entries[0].aliases = ["lang graph", "lengraf"]
        store.save()
        #expect(mutationCount == 2)
        #expect(store.entries[0].updatedAt > initialUpdatedAt)

        // Simula rekeying retornado pelo push
        let canonicalID = UUID()
        store.applyRemoteDelta([], rekeyedIds: [added.id.uuidString.lowercased(): canonicalID.uuidString.lowercased()])
        #expect(store.entries.first?.id == canonicalID)

        // Exclusão gera tombstone para sync e remove da lista ativa
        store.deleteEntry(store.entries[0])
        #expect(store.entries.isEmpty)
        #expect(mutationCount == 3)
        let syncPayload = store.syncableRecords()
        #expect(syncPayload.contains { $0.id == canonicalID.uuidString.lowercased() && $0.deletedAt != nil })
    }

    @Test("TranscriptionStore preserva audioFileName local ao aplicar atualização remota")
    func testTranscriptionStorePreservesLocalAudioFileOnRemoteUpdate() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = TranscriptionStore(baseDirectory: dir)
        let id = store.addRecord(
            text: "Texto original",
            modelName: "Parakeet Ultra",
            duration: 1.5,
            targetAppName: "Xcode",
            samples: [0.1, -0.1, 0.2]
        )

        guard let original = store.records.first, let originalAudio = original.audioFileName else {
            Issue.record("Registro com WAV esperado")
            return
        }

        let future = CloudISO8601.string(from: Date().addingTimeInterval(60))
        let changed = store.applyRemoteRecords([
            MacCloudTranscriptionDTO(
                id: id.uuidString.lowercased(),
                sourceRecordId: nil,
                text: "Texto atualizado",
                recordedAt: CloudISO8601.string(from: original.timestamp),
                modelName: "Parakeet Ultra",
                durationSeconds: 1.5,
                processingMs: 120,
                targetAppName: "Xcode",
                origin: "local",
                deviceName: "MacBook Pro",
                devicePlatform: "macos",
                speakerNames: ["SPEAKER_00": "Michel"],
                updatedAt: future,
                deletedAt: nil
            )
        ])

        #expect(changed == true)
        #expect(store.records.first?.text == "Texto atualizado")
        #expect(store.records.first?.audioFileName == originalAudio)
        #expect(store.records.first?.speakerNames == ["SPEAKER_00": "Michel"])
        #expect(store.audioURL(for: store.records[0]) != nil)
    }

    @Test("CloudSyncManager isola contas na troca de usuário, preserva WAVs no logout e sincroniza preferências")
    func testCloudSyncManagerMultiTenantIsolationAndPreferences() async throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = makeIsolatedDefaults()
        defer { cleanupIsolatedDefaults(defaults, suite: suite) }

        let vocabStore = VocabularyStore(baseDirectory: dir)
        let transStore = TranscriptionStore(baseDirectory: dir, userDefaults: defaults)
        let promptStore = CorrectionPromptStore(baseDirectory: dir)
        let appState = AppState(skipBundlePermissionCheck: true)
        let accountStore = MacCloudAccountStore(userDefaults: defaults, tokenStorage: InMemoryMacCloudTokenStorage())
        let mockClient = MockMacCloudSyncClient()

        let userA = MacCloudUserProfile(
            id: UUID().uuidString.lowercased(),
            email: "michelzandonai@gmail.com",
            name: "Michel",
            entitlements: ["zspeak-desktop"],
            createdAt: "2026-11-30T10:00:00Z"
        )
        let userB = MacCloudUserProfile(
            id: UUID().uuidString.lowercased(),
            email: "other@example.com",
            name: "Other",
            entitlements: ["zspeak-desktop"],
            createdAt: "2026-11-30T10:00:00Z"
        )
        let vocabAID = UUID().uuidString.lowercased()
        let promptAID = UUID().uuidString.lowercased()
        let transAID = UUID().uuidString.lowercased()

        await mockClient.seedAccount(
            email: userA.email,
            user: userA,
            token: "tok-mac-a",
            vocab: [
                MacCloudVocabularyDTO(
                    id: vocabAID,
                    term: "Parakeet Ultra",
                    aliases: ["paraquit ultra"],
                    weight: 12.0,
                    context: "global",
                    isEnabled: true,
                    createdAt: "2026-11-30T10:00:00.000Z",
                    updatedAt: "2026-11-30T10:00:00.000Z",
                    deletedAt: nil
                )
            ],
            transcriptions: [
                MacCloudTranscriptionDTO(
                    id: transAID,
                    sourceRecordId: nil,
                    text: "Ditado do iPhone da conta A",
                    recordedAt: "2026-11-30T10:05:00.000Z",
                    modelName: "Parakeet Ultra",
                    durationSeconds: 2.0,
                    processingMs: 85,
                    targetAppName: "iPhone",
                    origin: "mobile",
                    deviceName: "iPhone 18 Pro Max",
                    devicePlatform: "ios",
                    speakerNames: nil,
                    updatedAt: "2026-11-30T10:05:00.000Z",
                    deletedAt: nil
                )
            ],
            prompts: [
                MacCloudPromptDTO(
                    id: promptAID,
                    name: "Correção Conta A",
                    systemPrompt: "Prompt exclusivo A",
                    isActive: true,
                    updatedAt: "2026-11-30T10:00:00.000Z",
                    deletedAt: nil
                )
            ],
            preferences: MacCloudPreferencesDTO(
                values: ["pasteMode": .string("clipboard"), "playRecordingSounds": .bool(true)],
                updatedAt: "2026-11-30T10:00:00.000Z"
            )
        )
        await mockClient.seedAccount(
            email: userB.email,
            user: userB,
            token: "tok-mac-b",
            vocab: [],
            transcriptions: [],
            prompts: [],
            preferences: nil
        )

        let manager = CloudSyncManager(
            accountStore: accountStore,
            client: mockClient,
            userDefaults: defaults,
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

        try await manager.login(email: userA.email, password: "Password123")
        #expect(manager.isAuthenticated)
        #expect(vocabStore.entries.contains { $0.term == "Parakeet Ultra" })
        #expect(transStore.records.contains { $0.text == "Ditado do iPhone da conta A" })
        #expect(promptStore.prompts.contains { $0.name == "Correção Conta A" })
        #expect(defaults.string(forKey: "pasteMode") == "clipboard")
        #expect(defaults.bool(forKey: "playRecordingSounds") == true)

        // Grava um registro local com WAV antes do logout para comprovar preservação do WAV em disco
        let localID = transStore.addRecord(
            text: "Áudio local antes do logout",
            modelName: "Parakeet Ultra",
            duration: 1.0,
            targetAppName: "Xcode",
            samples: [0.1, -0.1, 0.2]
        )
        let privateID = transStore.addRecord(text: "Somente nesta conta e neste Mac", modelName: "Teste",
            duration: 1, targetAppName: nil, samples: [0.1], localOnly: true)
        let localRecord = try #require(transStore.records.first { $0.id == localID })
        let wavURL = try #require(transStore.audioURL(for: localRecord))
        #expect(FileManager.default.fileExists(atPath: wavURL.path))

        // Logout limpa stores e garante que login da conta B não receba nada de A, preservando WAV em disco
        await manager.logout()
        #expect(!manager.isAuthenticated)
        #expect(vocabStore.entries.isEmpty)
        #expect(transStore.records.isEmpty)
        #expect(promptStore.prompts.isEmpty)
        #expect(FileManager.default.fileExists(atPath: wavURL.path))

        try await manager.login(email: userB.email, password: "Password123")
        #expect(vocabStore.entries.isEmpty)
        #expect(transStore.records.isEmpty)
        let pushedB = await mockClient.vocab(for: "tok-mac-b")
        #expect(pushedB.isEmpty)

        await manager.logout()
        try await manager.login(email: userA.email, password: "Password123")
        #expect(manager.lastSyncSucceeded)
        let restored = try #require(transStore.recordsByID[localID])
        #expect(transStore.audioURL(for: restored) == wavURL)
        #expect(transStore.recordsByID[privateID]?.localOnly == true)
        #expect(!transStore.syncableRecords().contains { $0.id == privateID.uuidString.lowercased() })
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(!files.contains { $0.hasPrefix("pending-") })
    }

    @Test("Em 401 (sessão expirada), nunca apaga histórico, vocabulário, prompts ou WAVs locais")
    func testUnauthorized401PreservesAllLocalDataAndWAVs() async throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = makeIsolatedDefaults()
        defer { cleanupIsolatedDefaults(defaults, suite: suite) }

        let vocabStore = VocabularyStore(baseDirectory: dir)
        vocabStore.resetForAccountSwitch()
        let transStore = TranscriptionStore(baseDirectory: dir, userDefaults: defaults)
        let promptStore = CorrectionPromptStore(baseDirectory: dir)
        let appState = AppState(skipBundlePermissionCheck: true)
        let accountStore = MacCloudAccountStore(userDefaults: defaults, tokenStorage: InMemoryMacCloudTokenStorage())
        let mockClient = MockMacCloudSyncClient()

        let userA = MacCloudUserProfile(
            id: UUID().uuidString.lowercased(),
            email: "michel@zspeak.dev",
            name: "Michel",
            entitlements: ["zspeak-desktop"],
            createdAt: "2026-11-30T10:00:00Z"
        )
        await mockClient.seedAccount(
            email: userA.email,
            user: userA,
            token: "tok-valid",
            vocab: [],
            transcriptions: [],
            prompts: [],
            preferences: nil
        )

        let manager = CloudSyncManager(
            accountStore: accountStore,
            client: mockClient,
            userDefaults: defaults,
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

        try await manager.login(email: userA.email, password: "Password123")

        // Cria dados offline (transcrição com WAV + vocabulário)
        vocabStore.addEntry(term: "zspeak", aliases: ["z peak"])
        let offlineID = transStore.addRecord(
            text: "Ditado offline precioso",
            modelName: "Parakeet Ultra",
            duration: 2.0,
            targetAppName: "Antigravity",
            samples: [0.2, -0.2, 0.15]
        )
        let savedRecord = try #require(transStore.records.first { $0.id == offlineID })
        let wavURL = try #require(transStore.audioURL(for: savedRecord))
        #expect(FileManager.default.fileExists(atPath: wavURL.path))

        // Simula sessão expirada no servidor (401)
        await mockClient.setNextPullError(.unauthenticated)
        let synced = await manager.syncNow(userInitiated: true)
        #expect(synced == false)
        #expect(manager.isSessionExpired == true)
        #expect(manager.isAuthenticated == false)
        #expect(manager.errorMessage != nil)

        // CRÍTICO: nenhum dado local nem WAV pode ter sido apagado
        #expect(transStore.records.contains { $0.id == offlineID })
        #expect(vocabStore.entries.contains { $0.term == "zspeak" })
        #expect(!promptStore.prompts.isEmpty)
        #expect(FileManager.default.fileExists(atPath: wavURL.path))

        // Ao refazer login na mesma conta, os dados offline preservados sobem para a nuvem
        await mockClient.setNextPullError(nil)
        try await manager.login(email: userA.email, password: "Password123")
        #expect(manager.isAuthenticated == true)
        #expect(manager.isSessionExpired == false)
        let cloudTrans = await mockClient.transcriptions(for: "tok-valid")
        #expect(cloudTrans.contains { $0.id == offlineID.uuidString.lowercased() })
    }

    @Test("pendingResync dispara novo ciclo imediatamente para mutações ocorridas durante syncNow()")
    func testPendingResyncCapturesMutationDuringInFlightSync() async throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = makeIsolatedDefaults()
        defer { cleanupIsolatedDefaults(defaults, suite: suite) }

        let vocabStore = VocabularyStore(baseDirectory: dir)
        vocabStore.resetForAccountSwitch()
        let transStore = TranscriptionStore(baseDirectory: dir, userDefaults: defaults)
        let promptStore = CorrectionPromptStore(baseDirectory: dir)
        promptStore.resetForAccountSwitch()
        let appState = AppState(skipBundlePermissionCheck: true)
        let accountStore = MacCloudAccountStore(userDefaults: defaults, tokenStorage: InMemoryMacCloudTokenStorage())
        let mockClient = MockMacCloudSyncClient()

        let user = MacCloudUserProfile(
            id: UUID().uuidString.lowercased(),
            email: "sync@zspeak.dev",
            name: "Sync",
            entitlements: ["zspeak-desktop"],
            createdAt: "2026-11-30T10:00:00Z"
        )
        await mockClient.seedAccount(
            email: user.email,
            user: user,
            token: "tok-resync",
            vocab: [],
            transcriptions: [],
            prompts: [],
            preferences: nil
        )

        let manager = CloudSyncManager(
            accountStore: accountStore,
            client: mockClient,
            userDefaults: defaults,
            appSupportDirectory: dir,
            periodicPullInterval: 0,
            debounceIntervalSeconds: 0.10,
            observeSystemEvents: false
        )
        manager.attach(
            appState: appState,
            vocabularyStore: vocabStore,
            transcriptionStore: transStore,
            promptStore: promptStore
        )

        try await manager.login(email: user.email, password: "Password123")
        await mockClient.resetCounters()

        // Cria 1º registro e configura um pequeno atraso no push para injetar uma mutação DURANTE o syncNow()
        let firstID = transStore.addRecord(
            text: "Primeiro ditado",
            modelName: "Parakeet Ultra",
            duration: 1.0,
            targetAppName: "Terminal",
            samples: nil
        )
        await mockClient.setPushDelayMs(200)

        let syncTask = Task { @MainActor in
            await manager.syncNow(userInitiated: true)
        }
        let startDeadline = ContinuousClock.now.advanced(by: .seconds(1))
        while !manager.isSyncing && ContinuousClock.now < startDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(manager.isSyncing == true)

        // Mutação ocorre ENQUANTO o 1º sync ainda está no meio do push
        let secondID = transStore.addRecord(
            text: "Ditado durante sync em andamento",
            modelName: "Parakeet Ultra",
            duration: 1.0,
            targetAppName: "Terminal",
            samples: nil
        )
        #expect(manager.pendingResync == true)

        let ok = await syncTask.value
        #expect(ok == true)
        #expect(manager.pendingResync == false)

        let pushedTrans = await mockClient.transcriptions(for: "tok-resync")
        #expect(pushedTrans.contains { $0.id == firstID.uuidString.lowercased() })
        #expect(pushedTrans.contains { $0.id == secondID.uuidString.lowercased() })
        #expect(await mockClient.getPullCallCount() >= 2)

        await mockClient.setPushDelayMs(0)
        await mockClient.rejectNextPush()
        let priorCursor = accountStore.syncCursor
        let beforeRejection = await mockClient.getPushCallCount()
        let otherID = transStore.addRecord(text: "Envio automático", modelName: "Teste",
                                          duration: 1, targetAppName: nil, samples: nil)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await mockClient.getPushCallCount() == beforeRejection && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        while manager.isSyncing && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await mockClient.getPushCallCount() == beforeRejection + 1)
        #expect(!manager.lastSyncSucceeded)
        #expect(accountStore.syncCursor == priorCursor)
        #expect(await manager.syncNow(userInitiated: true))
        let retried = await mockClient.transcriptions(for: "tok-resync")
        #expect(retried.contains { $0.id == otherID.uuidString.lowercased() })
    }

    @Test("Preferências usam dirty-flag: sobem no 1º registro, não fazem push no boot e sobem só quando alteradas")
    func testPreferencesDirtyFlagAndInviteCodeOnRegister() async throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = makeIsolatedDefaults()
        defer { cleanupIsolatedDefaults(defaults, suite: suite) }

        defaults.set("clipboard", forKey: "pasteMode")
        defaults.set(true, forKey: "playRecordingSounds")

        let vocabStore = VocabularyStore(baseDirectory: dir)
        vocabStore.resetForAccountSwitch()
        let transStore = TranscriptionStore(baseDirectory: dir, userDefaults: defaults)
        let promptStore = CorrectionPromptStore(baseDirectory: dir)
        promptStore.resetForAccountSwitch()
        let appState = AppState(skipBundlePermissionCheck: true)
        let accountStore = MacCloudAccountStore(userDefaults: defaults, tokenStorage: InMemoryMacCloudTokenStorage())
        let mockClient = MockMacCloudSyncClient()

        let manager = CloudSyncManager(
            accountStore: accountStore,
            client: mockClient,
            userDefaults: defaults,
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

        // 1º registro com inviteCode deve enviar preferências iniciais
        try await manager.register(
            name: "Novo Usuário",
            email: "novo@zspeak.dev",
            password: "Password123",
            inviteCode: "CONV-2026"
        )
        #expect(await mockClient.getLastInviteCode() == "CONV-2026")
        #expect(await mockClient.getPushCallCount() == 1)
        let initialPushedPrefs = await mockClient.getLastPushedPreferences()
        #expect(initialPushedPrefs?.values["pasteMode"] == .string("clipboard"))

        // Sync subsequente sem alterações (como no boot) NÃO deve chamar pushSync
        await mockClient.resetCounters()
        let bootSyncOK = await manager.syncNow(userInitiated: false)
        #expect(bootSyncOK == true)
        #expect(await mockClient.getPushCallCount() == 0)

        // Alterar preferência marca dirty e dispara push apenas com a alteração
        defaults.set(false, forKey: "playRecordingSounds")
        manager.markPreferencesDirty()
        let dirtySyncOK = await manager.syncNow(userInitiated: true)
        #expect(dirtySyncOK == true)
        #expect(await mockClient.getPushCallCount() == 1)
        let updatedPrefs = await mockClient.getLastPushedPreferences()
        #expect(updatedPrefs?.values["playRecordingSounds"] == .bool(false))

        // Novo sync sem mudança volta a não fazer push
        await mockClient.resetCounters()
        _ = await manager.syncNow(userInitiated: false)
        #expect(await mockClient.getPushCallCount() == 0)
    }

    @Test("Preferência editada offline não é sobrescrita por pull remoto mais antigo e sobe no push; remoto mais novo vence LWW")
    func testOfflinePreferenceEditPreservedDuringPullAndPushed() async throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = makeIsolatedDefaults()
        defer { cleanupIsolatedDefaults(defaults, suite: suite) }

        defaults.set("instant", forKey: "pasteMode")
        defaults.set(true, forKey: "playRecordingSounds")

        let vocabStore = VocabularyStore(baseDirectory: dir)
        vocabStore.resetForAccountSwitch()
        let transStore = TranscriptionStore(baseDirectory: dir, userDefaults: defaults)
        let promptStore = CorrectionPromptStore(baseDirectory: dir)
        promptStore.resetForAccountSwitch()
        let appState = AppState(skipBundlePermissionCheck: true)
        let accountStore = MacCloudAccountStore(userDefaults: defaults, tokenStorage: InMemoryMacCloudTokenStorage())
        let mockClient = MockMacCloudSyncClient()

        let user = MacCloudUserProfile(
            id: UUID().uuidString.lowercased(),
            email: "offline-prefs@zspeak.dev",
            name: "Offline Prefs",
            entitlements: ["zspeak-desktop"],
            createdAt: "2026-11-30T10:00:00Z"
        )
        let t0 = Date(timeIntervalSince1970: 1_796_000_000)
        await mockClient.seedAccount(
            email: user.email,
            user: user,
            token: "tok-offline-prefs",
            vocab: [],
            transcriptions: [],
            prompts: [],
            preferences: MacCloudPreferencesDTO(
                values: ["pasteMode": .string("instant"), "playRecordingSounds": .bool(true)],
                updatedAt: CloudISO8601.string(from: t0)
            )
        )

        let manager = CloudSyncManager(
            accountStore: accountStore,
            client: mockClient,
            userDefaults: defaults,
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

        // Login inicial puxa preferências base (t0)
        try await manager.login(email: user.email, password: "Password123")
        #expect(defaults.string(forKey: "pasteMode") == "instant")
        #expect(defaults.bool(forKey: "playRecordingSounds") == true)

        // Cenário 1: Outro aparelho atualizou `showOverlayLatency` em t0+60s, mas Mac editou `pasteMode` offline em t0+120s (mais novo)
        await mockClient.setAccountPreferences(
            email: user.email,
            preferences: MacCloudPreferencesDTO(
                values: [
                    "pasteMode": .string("instant"),
                    "playRecordingSounds": .bool(true),
                    "showOverlayLatency": .bool(true),
                ],
                updatedAt: CloudISO8601.string(from: t0.addingTimeInterval(60))
            )
        )
        defaults.set("clipboard", forKey: "pasteMode")
        manager.markPreferencesDirty(at: t0.addingTimeInterval(120))

        await mockClient.resetCounters()
        let synced1 = await manager.syncNow(userInitiated: true)
        #expect(synced1 == true)
        // Edição offline local (`clipboard`) preservada e enviada no push, mesclando chave não conflitante (`showOverlayLatency`)
        #expect(defaults.string(forKey: "pasteMode") == "clipboard")
        #expect(defaults.bool(forKey: "showOverlayLatency") == true)
        #expect(await mockClient.getPushCallCount() == 1)
        let pushed1 = await mockClient.getLastPushedPreferences()
        #expect(pushed1?.values["pasteMode"] == .string("clipboard"))
        #expect(pushed1?.values["showOverlayLatency"] == .bool(true))

        // Cenário 2: Edição local offline (t0+180s) mais ANTIGA que alteração remota (t0+300s) -> remoto vence LWW sem push
        await mockClient.setAccountPreferences(
            email: user.email,
            preferences: MacCloudPreferencesDTO(
                values: ["pasteMode": .string("instant"), "playRecordingSounds": .bool(false)],
                updatedAt: CloudISO8601.string(from: t0.addingTimeInterval(300))
            )
        )
        defaults.set("clipboard", forKey: "pasteMode")
        defaults.set(true, forKey: "playRecordingSounds")
        manager.markPreferencesDirty(at: t0.addingTimeInterval(180))

        await mockClient.resetCounters()
        let synced2 = await manager.syncNow(userInitiated: true)
        #expect(synced2 == true)
        #expect(defaults.string(forKey: "pasteMode") == "instant")
        #expect(defaults.bool(forKey: "playRecordingSounds") == false)
        #expect(await mockClient.getPushCallCount() == 0)
    }

    @Test("Pull paginado percorre todas as páginas até hasMore == false e persiste nextCursor")
    func testPaginatedPullAndClockSkewResilientDirtyPush() async throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = makeIsolatedDefaults()
        defer { cleanupIsolatedDefaults(defaults, suite: suite) }

        let vocabStore = VocabularyStore(baseDirectory: dir)
        vocabStore.resetForAccountSwitch()
        let transStore = TranscriptionStore(baseDirectory: dir, userDefaults: defaults)
        let promptStore = CorrectionPromptStore(baseDirectory: dir)
        promptStore.resetForAccountSwitch()
        let appState = AppState(skipBundlePermissionCheck: true)
        let accountStore = MacCloudAccountStore(userDefaults: defaults, tokenStorage: InMemoryMacCloudTokenStorage())
        let mockClient = MockMacCloudSyncClient()

        let user = MacCloudUserProfile(
            id: UUID().uuidString.lowercased(),
            email: "paged@zspeak.dev",
            name: "Paged",
            entitlements: ["zspeak-desktop"],
            createdAt: "2026-11-30T10:00:00Z"
        )
        await mockClient.seedAccount(
            email: user.email,
            user: user,
            token: "tok-paged",
            vocab: [],
            transcriptions: [],
            prompts: [],
            preferences: nil
        )

        let id1 = UUID().uuidString.lowercased()
        let id2 = UUID().uuidString.lowercased()
        let id3 = UUID().uuidString.lowercased()
        func makeDTO(_ id: String, _ text: String) -> MacCloudTranscriptionDTO {
            MacCloudTranscriptionDTO(
                id: id,
                sourceRecordId: nil,
                text: text,
                recordedAt: "2026-12-01T10:00:00.000Z",
                modelName: "Parakeet Ultra",
                durationSeconds: 1.5,
                processingMs: 70,
                targetAppName: "iPhone",
                origin: "mobile",
                deviceName: "iPhone",
                devicePlatform: "ios",
                speakerNames: nil,
                updatedAt: "2026-12-01T10:00:00.000Z",
                deletedAt: nil
            )
        }

        // Servidor simula relógio no futuro (2035) para validar clock-skew + 3 páginas via nextCursor/hasMore
        await mockClient.setPaginatedPullPages([
            MacCloudSyncPullResponse(
                ok: true,
                serverTime: "2035-01-01T12:00:00.000Z",
                nextCursor: "v1.page-1",
                hasMore: true,
                vocabulary: [],
                transcriptions: [makeDTO(id1, "Página 1")],
                correctionPrompts: [],
                preferences: nil
            ),
            MacCloudSyncPullResponse(
                ok: true,
                serverTime: "2035-01-01T12:00:01.000Z",
                nextCursor: "v1.page-2",
                hasMore: true,
                vocabulary: [],
                transcriptions: [makeDTO(id2, "Página 2")],
                correctionPrompts: [],
                preferences: nil
            ),
            MacCloudSyncPullResponse(
                ok: true,
                serverTime: "2035-01-01T12:00:02.000Z",
                nextCursor: "v1.page-3",
                hasMore: false,
                vocabulary: [],
                transcriptions: [makeDTO(id3, "Página 3")],
                correctionPrompts: [],
                preferences: nil
            ),
        ])

        let manager = CloudSyncManager(
            accountStore: accountStore,
            client: mockClient,
            userDefaults: defaults,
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

        try await manager.login(email: user.email, password: "Password123")
        #expect(transStore.records.count == 3)
        #expect(Set(transStore.records.map(\.text)) == ["Página 1", "Página 2", "Página 3"])
        #expect(await mockClient.getRecordedPullCursors() == [nil, "v1.page-1", "v1.page-2"])
        #expect(accountStore.syncCursor == "v1.page-3")
        #expect(accountStore.lastSyncAt == "2035-01-01T12:00:02.000Z")

        // Cria ditado local cujo relógio (hoje) está anos ATRÁS de `lastSyncAt` (2035) — dirty-flag DEVE enviá-lo!
        await mockClient.setPaginatedPullPages(nil)
        await mockClient.resetCounters()
        let skewID = transStore.addRecord(
            text: "Ditado com relógio atrasado",
            modelName: "Parakeet Ultra",
            duration: 1.0,
            targetAppName: "Xcode",
            samples: nil
        )

        let synced = await manager.syncNow(userInitiated: true)
        #expect(synced == true)
        #expect(await mockClient.getRecordedPullCursors() == ["v1.page-3"])
        let pushedTrans = await mockClient.transcriptions(for: "tok-paged")
        #expect(pushedTrans.contains { $0.id == skewID.uuidString.lowercased() })
    }

    @Test("CloudSyncClient diferencia 400/422 em change-password de 401 (sessão expirada)")
    func testChangePasswordErrorStatusDifferentiation() async throws {
        defer { StubCloudURLProtocol.handler = nil }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubCloudURLProtocol.self]
        let session = URLSession(configuration: config)
        let client = MacCloudSyncClient(session: session, deviceName: "TestMac", appVersion: "1.0.103")

        // 400 INVALID_CURRENT_PASSWORD -> .invalidCredentials (não .unauthenticated)
        StubCloudURLProtocol.handler = { _ in
            let body = Data(#"{"error":"Senha atual incorreta","code":"INVALID_CURRENT_PASSWORD"}"#.utf8)
            let resp = HTTPURLResponse(url: URL(string: "https://cloud.example.com/api/auth/change-password")!, statusCode: 400, httpVersion: nil, headerFields: nil)!
            return (resp, body)
        }
        await #expect(throws: MacCloudAPIError.invalidCredentials("Senha atual incorreta")) {
            try await client.changePassword(
                baseURL: "https://cloud.example.com",
                token: "tok",
                currentPassword: "wrong",
                newPassword: "NewPassword1",
                revokeOtherSessions: false
            )
        }

        // 422 nova senha fraca -> .serverError (não .unauthenticated)
        StubCloudURLProtocol.handler = { _ in
            let body = Data(#"{"error":"Senha precisa ter letra e número"}"#.utf8)
            let resp = HTTPURLResponse(url: URL(string: "https://cloud.example.com/api/auth/change-password")!, statusCode: 422, httpVersion: nil, headerFields: nil)!
            return (resp, body)
        }
        await #expect(throws: MacCloudAPIError.serverError("Senha precisa ter letra e número")) {
            try await client.changePassword(
                baseURL: "https://cloud.example.com",
                token: "tok",
                currentPassword: "old",
                newPassword: "weak",
                revokeOtherSessions: false
            )
        }

        // 401 sessão expirada -> .unauthenticated
        StubCloudURLProtocol.handler = { _ in
            let body = Data(#"{"error":"Autenticação necessária"}"#.utf8)
            let resp = HTTPURLResponse(url: URL(string: "https://cloud.example.com/api/auth/change-password")!, statusCode: 401, httpVersion: nil, headerFields: nil)!
            return (resp, body)
        }
        await #expect(throws: MacCloudAPIError.unauthenticated) {
            try await client.changePassword(
                baseURL: "https://cloud.example.com",
                token: "expired-tok",
                currentPassword: "old",
                newPassword: "NewPassword1",
                revokeOtherSessions: false
            )
        }

        // 403 INVALID_INVITE_CODE no register -> .invalidInviteCode
        StubCloudURLProtocol.handler = { _ in
            let body = Data(#"{"error":"Convite inválido","code":"INVALID_INVITE_CODE"}"#.utf8)
            let resp = HTTPURLResponse(url: URL(string: "https://cloud.example.com/api/auth/register")!, statusCode: 403, httpVersion: nil, headerFields: nil)!
            return (resp, body)
        }
        await #expect(throws: MacCloudAPIError.invalidInviteCode("Convite inválido")) {
            _ = try await client.register(
                baseURL: "https://cloud.example.com",
                name: "Teste",
                email: "t@example.com",
                password: "Password123",
                inviteCode: "BAD"
            )
        }

        StubCloudURLProtocol.handler = nil
    }
}

private final class StubCloudURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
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

private actor MockMacCloudSyncClient: MacCloudSyncClientProtocol {
    struct AccountState {
        let user: MacCloudUserProfile
        var vocab: [MacCloudVocabularyDTO]
        var transcriptions: [MacCloudTranscriptionDTO]
        var prompts: [MacCloudPromptDTO]
        var preferences: MacCloudPreferencesDTO?
    }

    private var accountsByEmail: [String: (token: String, state: AccountState)] = [:]
    private var emailByToken: [String: String] = [:]
    private var nextPullError: MacCloudAPIError?
    private var pushDelayMs: Int = 0
    private var rejectPush = false
    func rejectNextPush() { rejectPush = true }
    private var paginatedPullPages: [MacCloudSyncPullResponse]?
    private var paginatedPullIndex: Int = 0
    private var recordedPullCursors: [String?] = []
    private var pullCallCount: Int = 0
    private var pushCallCount: Int = 0
    private var lastInviteCode: String?
    private var lastPushedPreferences: MacCloudPreferencesDTO?

    func seedAccount(
        email: String,
        user: MacCloudUserProfile,
        token: String,
        vocab: [MacCloudVocabularyDTO],
        transcriptions: [MacCloudTranscriptionDTO],
        prompts: [MacCloudPromptDTO],
        preferences: MacCloudPreferencesDTO?
    ) {
        let key = email.lowercased()
        accountsByEmail[key] = (
            token,
            AccountState(user: user, vocab: vocab, transcriptions: transcriptions, prompts: prompts, preferences: preferences)
        )
        emailByToken[token] = key
    }

    func setNextPullError(_ error: MacCloudAPIError?) {
        nextPullError = error
    }

    func setAccountPreferences(email: String, preferences: MacCloudPreferencesDTO?) {
        let key = email.lowercased()
        guard var entry = accountsByEmail[key] else { return }
        entry.state.preferences = preferences
        accountsByEmail[key] = entry
    }

    func setPushDelayMs(_ ms: Int) {
        pushDelayMs = ms
    }

    func setPaginatedPullPages(_ pages: [MacCloudSyncPullResponse]?) {
        paginatedPullPages = pages
        paginatedPullIndex = 0
    }

    func resetCounters() {
        pullCallCount = 0
        pushCallCount = 0
        recordedPullCursors = []
        lastPushedPreferences = nil
    }

    func getPullCallCount() -> Int { pullCallCount }
    func getPushCallCount() -> Int { pushCallCount }
    func getLastInviteCode() -> String? { lastInviteCode }
    func getLastPushedPreferences() -> MacCloudPreferencesDTO? { lastPushedPreferences }
    func getRecordedPullCursors() -> [String?] { recordedPullCursors }

    func vocab(for token: String) -> [MacCloudVocabularyDTO] {
        guard let email = emailByToken[token] else { return [] }
        return accountsByEmail[email]?.state.vocab ?? []
    }

    func transcriptions(for token: String) -> [MacCloudTranscriptionDTO] {
        guard let email = emailByToken[token] else { return [] }
        return accountsByEmail[email]?.state.transcriptions ?? []
    }

    func register(
        baseURL: String,
        name: String,
        email: String,
        password: String,
        inviteCode: String?
    ) async throws -> MacCloudAuthResponse {
        lastInviteCode = inviteCode
        let user = MacCloudUserProfile(id: UUID().uuidString.lowercased(), email: email.lowercased(), name: name, entitlements: ["zspeak-desktop"], createdAt: "2026-11-30T10:00:00Z")
        let token = "tok-\(UUID().uuidString)"
        seedAccount(email: email, user: user, token: token, vocab: [], transcriptions: [], prompts: [], preferences: nil)
        return MacCloudAuthResponse(ok: true, token: token, expiresAt: "2027-02-01T00:00:00Z", user: user, session: nil)
    }

    func login(baseURL: String, email: String, password: String) async throws -> MacCloudAuthResponse {
        guard let item = accountsByEmail[email.lowercased()] else {
            throw MacCloudAPIError.invalidCredentials("E-mail ou senha inválidos")
        }
        return MacCloudAuthResponse(ok: true, token: item.token, expiresAt: "2027-02-01T00:00:00Z", user: item.state.user, session: nil)
    }

    func logout(baseURL: String, token: String) async throws {}

    func me(baseURL: String, token: String) async throws -> MacCloudMeResponse {
        guard let email = emailByToken[token], let item = accountsByEmail[email] else {
            throw MacCloudAPIError.unauthenticated
        }
        return MacCloudMeResponse(ok: true, user: item.state.user, session: nil)
    }

    func changePassword(baseURL: String, token: String, currentPassword: String, newPassword: String, revokeOtherSessions: Bool) async throws {}
    func listSessions(baseURL: String, token: String) async throws -> [MacCloudSessionInfo] { [] }
    func revokeSession(baseURL: String, token: String, sessionId: String) async throws {}

    func pullSync(
        baseURL: String,
        token: String,
        since: String?,
        cursor: String?,
        limit: Int?
    ) async throws -> MacCloudSyncPullResponse {
        pullCallCount += 1
        recordedPullCursors.append(cursor ?? since)
        if let err = nextPullError {
            throw err
        }
        guard let email = emailByToken[token], let item = accountsByEmail[email] else {
            throw MacCloudAPIError.unauthenticated
        }
        if let pages = paginatedPullPages, paginatedPullIndex < pages.count {
            let page = pages[paginatedPullIndex]
            paginatedPullIndex += 1
            return page
        }
        return MacCloudSyncPullResponse(
            ok: true,
            serverTime: "2026-11-30T12:00:00.000Z",
            nextCursor: "v1.sync-\(pullCallCount)",
            hasMore: false,
            vocabulary: item.state.vocab,
            transcriptions: item.state.transcriptions,
            correctionPrompts: item.state.prompts,
            preferences: item.state.preferences
        )
    }

    func pushSync(baseURL: String, token: String, payload: MacCloudSyncPushRequest) async throws -> MacCloudSyncPushResponse {
        if pushDelayMs > 0 {
            try? await Task.sleep(for: .milliseconds(pushDelayMs))
        }
        pushCallCount += 1
        if rejectPush {
            rejectPush = false
            return MacCloudSyncPushResponse(
                ok: true, serverTime: "2026-11-30T12:00:01.000Z",
                applied: MacCloudSyncPushApplied(vocabulary: 0, transcriptions: 0, correctionPrompts: 0,
                                                 preferences: false, skippedCrossTenant: 1),
                rekeyedVocabularyIds: nil
            )
        }
        lastPushedPreferences = payload.preferences
        guard let email = emailByToken[token], var item = accountsByEmail[email] else {
            throw MacCloudAPIError.unauthenticated
        }
        for v in payload.vocabulary {
            if let idx = item.state.vocab.firstIndex(where: { $0.id == v.id }) {
                item.state.vocab[idx] = v
            } else {
                item.state.vocab.append(v)
            }
        }
        for t in payload.transcriptions {
            if let idx = item.state.transcriptions.firstIndex(where: { $0.id == t.id }) {
                item.state.transcriptions[idx] = t
            } else {
                item.state.transcriptions.append(t)
            }
        }
        if let prefs = payload.preferences {
            item.state.preferences = prefs
        }
        accountsByEmail[email] = item
        return MacCloudSyncPushResponse(
            ok: true,
            serverTime: "2026-11-30T12:00:01.000Z",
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

@Suite("Envio de alterações do Mac")
struct MacPushBatchTests {
    @Test("Limite em bytes, caracteres escapados, ordem, preferências e aceite parcial")
    func batchBytes() throws {
        let prompts = (0..<12).map { i in
            MacCloudPromptDTO(id: String(i), name: "teste", systemPrompt: String(repeating: "ç\"🦀", count: 32),
                              isActive: true, updatedAt: "2026-01-01T00:00:00Z", deletedAt: nil)
        }
        let prefs = MacCloudPreferencesDTO(values: ["test": .int(1)], updatedAt: "2026-01-01T00:00:01Z")
        let request = MacCloudSyncPushRequest(correctionPrompts: prompts, preferences: prefs)
        let batches = try request.batches(maxBytes: 1024)
        #expect(batches.count > 1)
        #expect(batches.flatMap(\.correctionPrompts) == prompts)
        #expect(batches.compactMap(\.preferences) == [prefs])
        for batch in batches { #expect(try JSONEncoder().encode(batch).count <= 1024) }
        #expect(throws: MacCloudAPIError.self) { try request.batches(maxBytes: 100) }
        let partial = MacCloudSyncPushResponse(
            ok: true, serverTime: "", applied: MacCloudSyncPushApplied(
                vocabulary: 0, transcriptions: 0, correctionPrompts: prompts.count - 1,
                preferences: true, skippedCrossTenant: 1), rekeyedVocabularyIds: nil)
        #expect(!request.confirmed(by: partial))
    }
}
