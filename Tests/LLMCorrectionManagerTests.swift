import Foundation
import MLXLMCommon
import Testing
@testable import zspeak

@Suite("LLMCorrectionManager - Inferencia")
struct LLMCorrectionManagerTests {

    private func makeTmpDir() throws -> URL {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        return tmp
    }

    @Test("Modelo LLM padrao vem do catalogo selecionavel")
    func testDefaultLLMModelComesFromSelectableCatalog() {
        let model = LLMModelOption.defaultModel

        #expect(model.id == LLMModelOption.defaultID)
        #expect(model.displayName == "Qwen 3 8B MLX 4-bit")
        #expect(model.subtitle.contains("Padrao seguro"))
        #expect(model.subtitle.contains("~4.35 GB"))
    }

    @Test("Perfil LLM de correcao usa Qwen non-thinking apenas para modelos hibridos/thinking")
    func testLLMGenerationProfileUsesQwenNonThinkingWhenApplicable() {
        let parameters = LLMGenerationProfile.accuracyFocused(
            maxTokens: LLMGenerationProfile.correctionMaxTokens,
            modelID: LLMModelOption.defaultID
        )

        #expect(LLMGenerationProfile.correctionMaxTokens == 1024)
        #expect(parameters.maxTokens == 1024)
        #expect(parameters.temperature == 0.2)
        #expect(parameters.topP == 0.9)
        #expect(parameters.topK == 20)
        #expect(parameters.minP == 0)
        #expect(LLMGenerationProfile.nonThinkingPromptSuffix(modelID: LLMModelOption.defaultID).contains("/no_think"))
    }

    @Test("Perfil LLM preserva modo deterministico e sem /no_think para Phi-4, Qwen2.5 e Instruct-2507")
    func testLLMGenerationProfileExcludesNonThinkingModelsFromNoThink() {
        let nonThinkingModels = [
            "mlx-community/Phi-4-mini-instruct-4bit",
            "mlx-community/Qwen3-4B-Instruct-2507-4bit",
            "mlx-community/Qwen2.5-7B-Instruct-4bit",
            "mlx-community/Qwen2.5-3B-Instruct-4bit",
        ]

        for modelID in nonThinkingModels {
            let parameters = LLMGenerationProfile.accuracyFocused(maxTokens: 128, modelID: modelID)
            #expect(parameters.maxTokens == 128)
            #expect(parameters.temperature == 0)
            #expect(parameters.topP == 1.0)
            #expect(parameters.topK == 0)
            #expect(LLMGenerationProfile.nonThinkingPromptSuffix(modelID: modelID).isEmpty)
        }

        // Modelos híbridos Qwen3 / Qwen3.5 mantêm /no_think
        #expect(LLMGenerationProfile.nonThinkingPromptSuffix(modelID: "mlx-community/Qwen3.5-9B-OptiQ-4bit").contains("/no_think"))
    }

    @Test("Modelo aposentado expõe sinalização e sugestão de migração")
    func testRetiredModelExposesMigrationSuggestion() {
        let retired = LLMModelOption.customModel(id: "mlx-community/Qwen3-4B-Instruct-2507-4bit")
        #expect(retired.isRetiredModel == true)
        #expect(retired.migrationSuggestion != nil)
        #expect(retired.usageWarning?.contains("aposentado") == true)
        #expect(LLMModelOption.defaultModel.isRetiredModel == false)
    }

    @Test("Guardrail enxuto permanece compacto (~100-150 tokens)")
    func testGuardrailIsCompact() {
        let words = LLMCorrectionManager.transcriptionOnlyGuardrail
            .split(whereSeparator: \.isWhitespace)
        #expect(words.count <= 130)
        #expect(words.count >= 50)
    }

    @Test("composeSystemPrompt injeta app focado e lista compacta deduplicada de vocabulário")
    func testComposeSystemPromptInjectsContext() {
        let context = LLMCorrectionContext(
            promptID: UUID(),
            vocabularyTerms: ["zspeak", "Antigravity", "zspeak", "  Parakeet Ultra  ", ""],
            focusedAppName: "Antigravity",
            isDevContext: true
        )

        let composed = LLMCorrectionManager.composeSystemPrompt(
            basePrompt: "Corrija a pontuação.",
            context: context
        )

        #expect(composed.contains("Corrija a pontuação."))
        #expect(composed.contains("Antigravity"))
        #expect(composed.contains("ambiente de desenvolvimento"))
        #expect(composed.contains("zspeak, Antigravity, Parakeet Ultra"))
    }

    @Test("sanitizedLLMOutput remove preâmbulos PT-BR, tags think e leaks preservando fala legítima")
    func testSanitizedLLMOutputHandlesPTBRPreamblesAndLeaks() {
        #expect(
            LLMCorrectionManager.sanitizedLLMOutput("Aqui está o texto corrigido:\nVamos subir o deploy hoje.")
                == "Vamos subir o deploy hoje."
        )
        #expect(
            LLMCorrectionManager.sanitizedLLMOutput("Texto corrigido: \"Precisamos testar o zspeak.\"")
                == "Precisamos testar o zspeak."
        )
        #expect(
            LLMCorrectionManager.sanitizedLLMOutput("Claro, aqui está:\nRevisar o PR do backend.")
                == "Revisar o PR do backend."
        )
        #expect(
            LLMCorrectionManager.sanitizedLLMOutput("<think>analisando...</think>\nTexto final: Tudo certo.")
                == "Tudo certo."
        )
        #expect(
            LLMCorrectionManager.sanitizedLLMOutput("Processo de raciocínio: vamos analisar a transcrição passo a passo.", fallback: "texto original")
                == "texto original"
        )
        // Fala legítima do usuário começando com "Claro," NÃO deve ser cortada
        #expect(
            LLMCorrectionManager.sanitizedLLMOutput("Claro, posso revisar amanhã de manhã.")
                == "Claro, posso revisar amanhã de manhã."
        )
    }

    @Test("LLMStreamingSanitizer filtra <think> partido entre chunks e preâmbulo PT-BR incrementalmente")
    func testStreamingSanitizerFiltersIncrementalChunks() {
        var sanitizer = LLMStreamingSanitizer()
        let chunks = [
            "<thi", "nk>raciocínio ", "interno</thi", "nk>\n",
            "Aqui está o ", "texto corrigido: ",
            "Subir ", "o build ", "do zspeak."
        ]

        var lastPreview = ""
        for chunk in chunks {
            if let preview = sanitizer.append(chunk) {
                lastPreview = preview
            }
        }

        #expect(lastPreview == "Subir o build do zspeak.")
        #expect(!lastPreview.contains("raciocínio"))
        #expect(!lastPreview.contains("Aqui está"))
    }

    @Test("Localizador do MLX encontra metallib junto ao binario")
    func testRuntimeResourceLocatorFindsColocatedMetallib() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let executableURL = tmpDir.appendingPathComponent("zspeak")
        let metallibURL = tmpDir.appendingPathComponent("mlx.metallib")
        try Data([1]).write(to: metallibURL)

        let found = MLXRuntimeResources.firstExistingMetallibURL(
            executableURL: executableURL,
            mainBundleURL: tmpDir,
            bundleResourceURLs: [],
            frameworkResourceURLs: [],
            currentDirectoryURL: tmpDir
        )

        #expect(found?.standardizedFileURL == metallibURL.standardizedFileURL)
    }

    @Test("Localizador do MLX encontra metallib dentro do bundle SwiftPM")
    func testRuntimeResourceLocatorFindsSwiftPMBundleMetallib() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let resourcesURL = tmpDir
            .appendingPathComponent(MLXRuntimeResources.swiftPMBundleName, isDirectory: true)
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resourcesURL, withIntermediateDirectories: true)

        let metallibURL = resourcesURL.appendingPathComponent(MLXRuntimeResources.defaultMetallibName)
        try Data([1]).write(to: metallibURL)

        let found = MLXRuntimeResources.firstExistingMetallibURL(
            executableURL: nil,
            mainBundleURL: tmpDir,
            bundleResourceURLs: [],
            frameworkResourceURLs: [],
            currentDirectoryURL: tmpDir
        )

        #expect(found?.standardizedFileURL == metallibURL.standardizedFileURL)
    }

    @Test("Localizador do MLX encontra metallib direto em resourceURL de bundle")
    func testRuntimeResourceLocatorFindsDirectBundleResourceMetallib() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let metallibURL = tmpDir.appendingPathComponent(MLXRuntimeResources.defaultMetallibName)
        try Data([1]).write(to: metallibURL)

        let found = MLXRuntimeResources.firstExistingMetallibURL(
            executableURL: nil,
            mainBundleURL: tmpDir.appendingPathComponent("App.app", isDirectory: true),
            bundleResourceURLs: [tmpDir],
            frameworkResourceURLs: [],
            currentDirectoryURL: tmpDir.appendingPathComponent("cwd", isDirectory: true)
        )

        #expect(found?.standardizedFileURL == metallibURL.standardizedFileURL)
    }

    @Test("Localizador do MLX ignora metallib vazio")
    func testRuntimeResourceLocatorIgnoresEmptyMetallib() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let executableURL = tmpDir.appendingPathComponent("zspeak")
        let metallibURL = tmpDir.appendingPathComponent("mlx.metallib")
        _ = FileManager.default.createFile(atPath: metallibURL.path, contents: Data())

        let found = MLXRuntimeResources.firstExistingMetallibURL(
            executableURL: executableURL,
            mainBundleURL: tmpDir,
            bundleResourceURLs: [],
            frameworkResourceURLs: [],
            currentDirectoryURL: tmpDir
        )

        #expect(found == nil)
    }

    @Test("Teste prompts variados com texto real longo")
    func testPromptVariados() async throws {
        let manager = LLMCorrectionManager()
        guard await manager.checkModelExists() else {
            print("SKIP: modelo nao baixado")
            return
        }
        guard MLXRuntimeResources.loadableMetallibURL() != nil else {
            print("SKIP: runtime MLX sem metallib valido")
            return
        }
        try await manager.loadModel()
        guard case .ready = await manager.modelState else {
            print("SKIP: modelo nao carregou")
            return
        }

        let texto = "eu preciso configurar o servidor de deploy no kubernetes e tambem ajustar o pipeline de CI CD no github actions porque ta falhando nos testes de integracao e o banco de dados ta com latencia alta"

        let promptA = "Reformate o texto abaixo como lista de topicos. Use - no inicio de cada topico. Cada ideia separada deve ser um topico diferente. Nao adicione nada novo. Apenas reorganize:\n\n"
        let promptB = "Corrija a ortografia e pontuacao do texto abaixo. Retorne apenas o texto corrigido:"
        let promptC = "Extraia os pontos principais do texto abaixo em formato de lista com bullets (-):"

        let prompts = [("Topicos", promptA), ("Correcao", promptB), ("Bullets", promptC)]

        for (nome, prompt) in prompts {
            let result = try await manager.correct(text: texto, systemPrompt: prompt, maxTokens: 512)
            print("=== \(nome) ===")
            print(result)
            print("")
        }
    }
}

@Suite("LLMCorrectionManager - Cache local")
struct LLMCorrectionManagerCacheTests {

    @Test("Estado inicial detecta modelo selecionado ja baixado")
    func initialStateDetectsSelectedModelCache() async throws {
        let fixture = try LLMCacheTestFixture()
        defer { fixture.cleanup() }

        try fixture.cacheModel(id: LLMModelOption.defaultID, byteCount: 128)

        let manager = LLMCorrectionManager(
            userDefaults: fixture.defaults,
            cacheBaseDirectory: fixture.cacheBaseDirectory
        )

        #expect(await manager.modelState == .downloaded)
        #expect(await manager.checkModelExists())
        #expect(await manager.modelSizeOnDisk() == 128)
    }

    @Test("Estado inicial preserva preset antigo quando ele ja existe no cache")
    func initialStatePreservesCachedRetiredPreset() async throws {
        let fixture = try LLMCacheTestFixture()
        defer { fixture.cleanup() }

        let retiredCachedID = "mlx-community/Qwen3-4B-Instruct-2507-4bit"
        fixture.defaults.set(retiredCachedID, forKey: "selectedLLMModelID")
        try fixture.cacheModel(id: retiredCachedID, byteCount: 256)

        let manager = LLMCorrectionManager(
            userDefaults: fixture.defaults,
            cacheBaseDirectory: fixture.cacheBaseDirectory
        )

        #expect(await manager.selectedModel.id == retiredCachedID)
        #expect(await manager.modelState == .downloaded)
        #expect(await manager.checkModelExists())
        #expect(await manager.modelSizeOnDisk() == 256)
    }

    @Test("Selecionar modelo usa cache isolado e persiste escolha")
    func selectingModelUsesCacheAndPersistsChoice() async throws {
        let fixture = try LLMCacheTestFixture()
        defer { fixture.cleanup() }

        let modelID = "mlx-community/Phi-4-mini-instruct-4bit"
        try fixture.cacheModel(id: modelID, byteCount: 64)

        let manager = LLMCorrectionManager(
            userDefaults: fixture.defaults,
            cacheBaseDirectory: fixture.cacheBaseDirectory
        )

        let state = await manager.selectModel(id: modelID)

        #expect(state == .downloaded)
        #expect(await manager.selectedModel.id == modelID)
        #expect(fixture.defaults.string(forKey: "selectedLLMModelID") == modelID)
        #expect(await manager.modelSizeOnDisk() == 64)
    }

    @Test("Lista modelos conhecidos e caches remotos desconhecidos")
    func cachedModelsOnlyListsKnownModels() async throws {
        let fixture = try LLMCacheTestFixture()
        defer { fixture.cleanup() }

        let smallModelID = "mlx-community/Phi-4-mini-instruct-4bit"
        let unknownModelID = "mlx-community/Modelo-Desconhecido-4bit"
        try fixture.cacheModel(id: smallModelID, byteCount: 32)
        try fixture.cacheModel(id: LLMModelOption.defaultID, byteCount: 96)
        try fixture.cacheModel(id: unknownModelID, byteCount: 256)

        let manager = LLMCorrectionManager(
            userDefaults: fixture.defaults,
            cacheBaseDirectory: fixture.cacheBaseDirectory
        )

        let cachedModels = await manager.cachedModelsOnDisk()
        let ids = cachedModels.map(\.id)

        #expect(ids == [LLMModelOption.defaultID, smallModelID, unknownModelID])
        #expect(cachedModels.first { $0.id == smallModelID }?.sizeBytes == 32)
        #expect(cachedModels.first { $0.id == LLMModelOption.defaultID }?.sizeBytes == 96)
        #expect(cachedModels.first { $0.id == unknownModelID }?.sizeBytes == 256)
    }

    @Test("Remover modelo selecionado limpa cache e volta para nao baixado")
    func deletingSelectedModelRemovesCacheAndState() async throws {
        let fixture = try LLMCacheTestFixture()
        defer { fixture.cleanup() }

        try fixture.cacheModel(id: LLMModelOption.defaultID, byteCount: 128)

        let manager = LLMCorrectionManager(
            userDefaults: fixture.defaults,
            cacheBaseDirectory: fixture.cacheBaseDirectory
        )

        try await manager.deleteModel()

        #expect(await manager.modelState == .notDownloaded)
        #expect(await manager.modelSizeOnDisk() == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.modelDirectory(for: LLMModelOption.defaultID).path))
    }

    @Test("Cancelar download limpa cache parcial do modelo selecionado")
    func cancelDownloadCleansPartialSelectedModelCache() async throws {
        let fixture = try LLMCacheTestFixture()
        defer { fixture.cleanup() }

        try fixture.cacheModel(id: LLMModelOption.defaultID, byteCount: 128)

        let manager = LLMCorrectionManager(
            userDefaults: fixture.defaults,
            cacheBaseDirectory: fixture.cacheBaseDirectory
        )

        try await manager.cancelDownloadAndCleanup()

        #expect(await manager.modelState == .notDownloaded)
        #expect(await manager.downloadProgressSnapshot() == nil)
        #expect(await manager.modelSizeOnDisk() == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.modelDirectory(for: LLMModelOption.defaultID).path))
    }

    @Test("Remover outro modelo nao altera estado do modelo selecionado")
    func deletingOtherModelKeepsSelectedModelState() async throws {
        let fixture = try LLMCacheTestFixture()
        defer { fixture.cleanup() }

        let otherModelID = "mlx-community/Phi-4-mini-instruct-4bit"
        try fixture.cacheModel(id: otherModelID, byteCount: 64)

        let manager = LLMCorrectionManager(
            userDefaults: fixture.defaults,
            cacheBaseDirectory: fixture.cacheBaseDirectory
        )

        try await manager.deleteModel(id: otherModelID)

        #expect(await manager.selectedModel.id == LLMModelOption.defaultID)
        #expect(await manager.modelState == .notDownloaded)
        #expect(!FileManager.default.fileExists(atPath: fixture.modelDirectory(for: otherModelID).path))
    }
}

private struct LLMCacheTestFixture {
    let isolatedDefaults: TestUserDefaults
    var suiteName: String { isolatedDefaults.suiteName }
    var defaults: UserDefaults { isolatedDefaults.defaults }
    let rootDirectory: URL
    let cacheBaseDirectory: URL

    init() throws {
        isolatedDefaults = TestUserDefaults(prefix: "zspeak.tests.llm-cache")

        rootDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("zspeak-llm-cache-\(UUID().uuidString)", isDirectory: true)
        cacheBaseDirectory = rootDirectory
            .appendingPathComponent("models", isDirectory: true)

        try FileManager.default.createDirectory(
            at: cacheBaseDirectory,
            withIntermediateDirectories: true
        )
    }

    func cacheModel(id modelID: String, byteCount: Int) throws {
        let directory = modelDirectory(for: modelID)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        try Data(repeating: 1, count: byteCount)
            .write(to: directory.appendingPathComponent("weights.safetensors"))
    }

    func modelDirectory(for modelID: String) -> URL {
        cacheBaseDirectory.appendingPathComponent(modelID, isDirectory: true)
    }

    func cleanup() {
        isolatedDefaults.cleanup()
        try? FileManager.default.removeItem(at: rootDirectory)
    }
}
