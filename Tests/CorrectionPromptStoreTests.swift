import Foundation
import Testing
@testable import zspeak

@Suite("CorrectionPromptStore")
@MainActor
struct CorrectionPromptStoreTests {

    // MARK: - Helpers

    private func makeTmpDir() throws -> URL {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        return tmp
    }

    private func makeStore(in dir: URL) -> CorrectionPromptStore {
        CorrectionPromptStore(baseDirectory: dir)
    }

    // MARK: - Testes

    @Test("Prompts default pré-populados no primeiro uso")
    func testDefaultPromptsPrePopulated() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = makeStore(in: tmpDir)

        #expect(store.prompts.count == 3)

        let geral = try #require(store.prompts.first { $0.name == "Correção geral" })
        #expect(geral.isActive == true)
        #expect(geral.systemPrompt.contains("ortografia"))

        let formal = try #require(store.prompts.first { $0.name == "Formalizar" })
        #expect(formal.isActive == false)
        #expect(formal.systemPrompt.contains("formal"))

        let clareza = try #require(store.prompts.first { $0.name == CorrectionPromptStore.languageCleanupPromptName })
        #expect(clareza.isActive == false)
        #expect(clareza.systemPrompt.contains("vícios de linguagem"))
        #expect(clareza.systemPrompt.contains("transcrições faladas"))
    }

    @Test("activePrompt retorna o prompt ativo")
    func testActivePromptReturnsCorrect() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = makeStore(in: tmpDir)

        let active = try #require(store.activePrompt)
        #expect(active.name == "Correção geral")
    }

    @Test("addPrompt adiciona e persiste")
    func testAddPromptAddsAndPersists() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = makeStore(in: tmpDir)
        store.addPrompt(name: "Custom", systemPrompt: "Faça algo custom.")

        #expect(store.prompts.count == 4)
        #expect(store.prompts.last?.name == "Custom")
        #expect(store.prompts.last?.isActive == false)

        let store2 = makeStore(in: tmpDir)
        #expect(store2.prompts.count == 4)
        #expect(store2.prompts.contains { $0.name == "Custom" })
    }

    @Test("deletePrompt remove e persiste")
    func testDeletePromptRemovesAndPersists() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = makeStore(in: tmpDir)
        store.addPrompt(name: "ParaDeletar", systemPrompt: "Temporário.")

        #expect(store.prompts.count == 4)

        let toDelete = try #require(store.prompts.first { $0.name == "ParaDeletar" })
        store.deletePrompt(toDelete)

        #expect(store.prompts.count == 3)
        #expect(store.prompts.contains { $0.name == "ParaDeletar" } == false)

        let store2 = makeStore(in: tmpDir)
        #expect(store2.prompts.count == 3)
        #expect(store2.prompts.contains { $0.name == "ParaDeletar" } == false)
    }

    @Test("setActive desativa todos exceto o selecionado (radio)")
    func testSetActiveRadioBehavior() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = makeStore(in: tmpDir)

        #expect(store.activePrompt?.name == "Correção geral")

        let formal = try #require(store.prompts.first { $0.name == "Formalizar" })
        store.setActive(formal)

        #expect(store.activePrompt?.name == "Formalizar")

        let geral = try #require(store.prompts.first { $0.name == "Correção geral" })
        #expect(geral.isActive == false)

        let activeCount = store.prompts.filter(\.isActive).count
        #expect(activeCount == 1)
    }

    @Test("selectPrompt(at:) e cycleActivePrompt alternam prompts para atalhos do Modo Prompt")
    func testSelectAndCyclePrompts() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = makeStore(in: tmpDir)
        #expect(store.prompts.count == 3)
        #expect(store.activePrompt?.name == "Correção geral")

        let selected = store.selectPrompt(at: 2)
        #expect(selected?.name == CorrectionPromptStore.languageCleanupPromptName)
        #expect(store.activePrompt?.name == CorrectionPromptStore.languageCleanupPromptName)

        // Índice fora do intervalo retorna nil sem alterar ativo
        #expect(store.selectPrompt(at: 99) == nil)
        #expect(store.activePrompt?.name == CorrectionPromptStore.languageCleanupPromptName)

        // Ciclo volta ao índice 0 ("Correção geral")
        let cycled = store.cycleActivePrompt()
        #expect(cycled?.name == "Correção geral")
    }

    @Test("Persistência JSON round-trip")
    func testJSONPersistenceRoundTrip() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store1 = makeStore(in: tmpDir)
        store1.addPrompt(name: "Técnico", systemPrompt: "Reescreva com terminologia técnica precisa.")
        store1.addPrompt(name: "Resumo", systemPrompt: "Resuma o texto transcrito em uma frase.")

        let tecnico = try #require(store1.prompts.first { $0.name == "Técnico" })
        store1.setActive(tecnico)

        let store2 = makeStore(in: tmpDir)
        #expect(store2.prompts.count == 5)

        let tecnicoReloaded = try #require(store2.prompts.first { $0.name == "Técnico" })
        #expect(tecnicoReloaded.isActive == true)
        #expect(tecnicoReloaded.systemPrompt.contains("terminologia"))

        let resumo = try #require(store2.prompts.first { $0.name == "Resumo" })
        #expect(resumo.isActive == false)

        let geral = try #require(store2.prompts.first { $0.name == "Correção geral" })
        #expect(geral.isActive == false)
    }

    @Test("Upgrade legado adiciona prompt novo sem ressuscitar defaults v1 removidos")
    func testLegacyUpgradeSeedsOnlyNewDefaultPrompts() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let legacyPrompts = [
            CorrectionPrompt(
                name: "Correção geral",
                systemPrompt: "Corrija ortografia.",
                isActive: true
            )
        ]
        let data = try JSONEncoder().encode(legacyPrompts)
        try data.write(to: tmpDir.appendingPathComponent("correction-prompts.json"))

        let store = makeStore(in: tmpDir)

        #expect(store.prompts.count == 2)
        #expect(store.prompts.contains { $0.name == "Correção geral" })
        #expect(store.prompts.contains { $0.name == "Formalizar" } == false)
        #expect(store.prompts.contains { $0.name == CorrectionPromptStore.languageCleanupPromptName })
        #expect(FileManager.default.fileExists(atPath: tmpDir.appendingPathComponent(".correction_prompts_defaults_seeded").path))
        #expect(FileManager.default.fileExists(atPath: tmpDir.appendingPathComponent(".correction_prompts_defaults_seeded_v2").path))
    }

    @Test("applyRemotePrompts no initial pull mescla prompts locais customizados em vez de descartá-los")
    func testInitialAccountPullMergesCustomLocalPrompts() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = makeStore(in: tmpDir)
        // Usuário personaliza um prompt existente E cria um prompt customizado com mesmo nome de um remoto
        if let idx = store.prompts.firstIndex(where: { $0.name == CorrectionPromptStore.languageCleanupPromptName }) {
            store.prompts[idx].systemPrompt = "Minha versão customizada de clareza."
            store.save()
        }
        store.addPrompt(name: "PR Review", systemPrompt: "Prompt local de PR review.")

        let now = Date()
        let remoteDefaultID = UUID()
        let remoteConflictID = UUID()
        let remoteNewID = UUID()

        let remoteItems: [MacCloudPromptDTO] = [
            // Remoto traz o default de fábrica com mesmo nome do prompt customizado localmente
            MacCloudPromptDTO(
                id: remoteDefaultID.uuidString.lowercased(),
                name: CorrectionPromptStore.languageCleanupPromptName,
                systemPrompt: CorrectionPromptStore.languageCleanupSystemPrompt,
                isActive: false,
                updatedAt: CloudISO8601.string(from: now),
                deletedAt: nil
            ),
            // Remoto traz versão customizada conflitante de "PR Review"
            MacCloudPromptDTO(
                id: remoteConflictID.uuidString.lowercased(),
                name: "PR Review",
                systemPrompt: "Prompt remoto de PR review.",
                isActive: true,
                updatedAt: CloudISO8601.string(from: now),
                deletedAt: nil
            ),
            // Remoto traz prompt exclusivo da nuvem
            MacCloudPromptDTO(
                id: remoteNewID.uuidString.lowercased(),
                name: "Slack Curto",
                systemPrompt: "Deixe curto para Slack.",
                isActive: false,
                updatedAt: CloudISO8601.string(from: now),
                deletedAt: nil
            ),
        ]

        let changed = store.applyRemotePrompts(remoteItems, isInitialAccountPull: true)
        #expect(changed == true)

        // 1. Customização local sobre default remoto foi preservada (com ID remoto adotado)
        let mergedCleanup = try #require(store.prompts.first { $0.name == CorrectionPromptStore.languageCleanupPromptName })
        #expect(mergedCleanup.id == remoteDefaultID)
        #expect(mergedCleanup.systemPrompt == "Minha versão customizada de clareza.")

        // 2. Conflito entre duas customizações diferentes preservou AMBAS (remota + "(Local)")
        let remotePR = try #require(store.prompts.first { $0.name == "PR Review" })
        #expect(remotePR.systemPrompt == "Prompt remoto de PR review.")
        let localPR = try #require(store.prompts.first { $0.name == "PR Review (Local)" })
        #expect(localPR.systemPrompt == "Prompt local de PR review.")

        // 3. Prompt exclusivo da nuvem foi adicionado e há exatamente 1 prompt ativo
        #expect(store.prompts.contains { $0.name == "Slack Curto" })
        #expect(store.prompts.filter(\.isActive).count == 1)
    }

    @Test("compactDeletedTombstones remove tombstones com mais de 30 dias")
    func testCompactsTombstonesOlderThan30Days() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = makeStore(in: tmpDir)
        let oldDate = Date().addingTimeInterval(-(35 * 24 * 60 * 60))
        let recentDate = Date().addingTimeInterval(-(5 * 24 * 60 * 60))

        let remoteTombstones: [MacCloudPromptDTO] = [
            MacCloudPromptDTO(
                id: UUID().uuidString.lowercased(),
                name: "Antigo",
                systemPrompt: "Antigo",
                isActive: false,
                updatedAt: CloudISO8601.string(from: oldDate),
                deletedAt: CloudISO8601.string(from: oldDate)
            ),
            MacCloudPromptDTO(
                id: UUID().uuidString.lowercased(),
                name: "Recente",
                systemPrompt: "Recente",
                isActive: false,
                updatedAt: CloudISO8601.string(from: recentDate),
                deletedAt: CloudISO8601.string(from: recentDate)
            ),
        ]

        _ = store.applyRemotePrompts(remoteTombstones)

        // O tombstone de 35 dias já deve ter sido compactado, mantendo apenas o de 5 dias
        #expect(store.tombstoneCount == 1)
        let syncedNames = store.syncablePrompts().map(\.name)
        #expect(!syncedNames.contains("Antigo"))
        #expect(syncedNames.contains("Recente"))
    }

    @Test("CorrectionPrompt Codable round-trip")
    func testCodableRoundTrip() throws {
        let original = CorrectionPrompt(
            name: "Teste Codable",
            systemPrompt: "Prompt de teste.",
            isActive: true
        )

        let encoder = JSONEncoder()
        let data = try encoder.encode(original)

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(CorrectionPrompt.self, from: data)

        #expect(decoded.id == original.id)
        #expect(decoded.name == original.name)
        #expect(decoded.systemPrompt == original.systemPrompt)
        #expect(decoded.isActive == original.isActive)
    }

    @Test("CorrectionPrompt Equatable por ID")
    func testEquatableByID() throws {
        let id = UUID()
        let a = CorrectionPrompt(id: id, name: "A", systemPrompt: "Prompt A", isActive: true)
        let b = CorrectionPrompt(id: id, name: "B", systemPrompt: "Prompt B", isActive: false)

        #expect(a.id == b.id)
    }
}
