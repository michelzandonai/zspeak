import Foundation
import Testing
@testable import zspeak

// Testes de logica de estado do AppState — sem dependencias de audio/microfone
@MainActor
@Suite("AppState - Logica de estado")
struct AppStateTests {

    // MARK: - Estado inicial

    @Test("Estado inicial deve ser idle com modelo e acessibilidade desativados")
    func testInitialState() {
        let appState = AppState()

        #expect(appState.state == .idle)
        #expect(appState.isModelReady == false)
        #expect(appState.accessibilityGranted == false)
        #expect(appState.lastTranscription == "")
        #expect(appState.errorMessage == nil)
    }

    @Test("Init instala o trim VAD no RecordingController")
    func testVADTrimHookWired() {
        let appState = AppState(skipBundlePermissionCheck: true)

        // O closure em si cai para RMS quando o modelo Silero não está
        // disponível — aqui só protegemos o wiring feito no init.
        #expect(appState.recordingController.trimSpeechForASR != nil)
    }

    // MARK: - Toggle sem pre-requisitos

    @Test("Toggle sem modelo pronto deve setar errorMessage")
    func testToggleRecordingWithoutModel() {
        let appState = AppState()
        appState.isModelReady = false
        appState.accessibilityGranted = true

        appState.toggleRecording()

        #expect(appState.state == .idle)
        #expect(appState.errorMessage != nil)
        #expect(appState.errorMessage?.contains("carregando") == true)
    }

    @Test("Toggle com modelo pronto mas sem acessibilidade não deve falhar por acessibilidade")
    func testToggleRecordingWithoutAccessibility() {
        let appState = AppState()
        appState.isModelReady = true
        appState.accessibilityGranted = false

        appState.toggleRecording()

        #expect(appState.errorMessage?.contains("Acessibilidade") != true)
        #expect(appState.state != .processing)
    }

    @Test("Toggle sem modelo nem acessibilidade nao deve mudar state")
    func testToggleRecordingBlocked() {
        let appState = AppState()
        appState.isModelReady = false
        appState.accessibilityGranted = false

        appState.toggleRecording()

        #expect(appState.state == .idle)
        #expect(appState.errorMessage != nil)
    }

    // MARK: - Metodos condicionais

    @Test("startRecordingIfIdle quando nao esta idle nao deve mudar state")
    func testStartRecordingIfIdleWhenNotIdle() {
        let appState = AppState()
        appState.isModelReady = true
        appState.accessibilityGranted = true

        // Forcar state para processing para testar o guard
        appState.state = .processing

        appState.startRecordingIfIdle()

        #expect(appState.state == .processing)
    }

    @Test("stopRecordingIfActive quando nao esta gravando nao deve mudar state")
    func testStopRecordingIfActiveWhenNotRecording() {
        let appState = AppState()

        // State idle — stopRecordingIfActive nao deve fazer nada
        appState.stopRecordingIfActive()

        #expect(appState.state == .idle)

        // State processing — tambem nao deve fazer nada
        appState.state = .processing
        appState.stopRecordingIfActive()

        #expect(appState.state == .processing)
    }

    @Test("cancelRecording quando idle nao deve fazer nada")
    func testCancelRecordingWhenIdle() {
        let appState = AppState()

        appState.cancelRecording()

        #expect(appState.state == .idle)
        #expect(appState.errorMessage == nil)
    }

    // MARK: - Toggle durante processing

    @Test("Toggle durante processing deve ser ignorado")
    func testToggleDuringProcessing() {
        let appState = AppState()
        appState.state = .processing

        appState.toggleRecording()

        #expect(appState.state == .processing)
    }

    // MARK: - Fiação Onda 2 (hooks ASR, LLM, arquivos, toasts e preservação de fonte)

    @Test("Init fia hooks de arquivo longo, LLM, rota/wake e polimento automático")
    func testWave2HooksWiredOnInit() {
        let appState = AppState(skipBundlePermissionCheck: true)

        #expect(appState.fileCoordinator.transcribeLongFile != nil)
        #expect(appState.fileCoordinator.transcribeLongSamples != nil)
        #expect(appState.llmCoordinator.focusedAppContextProvider != nil)
        #expect(appState.recordingController.autoPolishTranscription != nil)
        #expect(appState.recordingController.shouldRunLivePreview != nil)
        #expect(appState.microphoneManager.onRouteOrWakeChange != nil)
    }

    @Test("VocabularyStore fia metadata de proteção de casing e hooks do LLM")
    func testVocabularyWiringProtectsCaseAndConnectsLLM() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("appstate-vocab-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let appState = AppState(skipBundlePermissionCheck: true)
        let vocabStore = VocabularyStore(baseDirectory: dir)
        vocabStore.addEntry(term: "zspeak", aliases: ["we speaker"], context: .global)
        appState.vocabularyStore = vocabStore

        #expect(appState.llmCoordinator.vocabularyTermsProvider != nil)
        #expect(appState.llmCoordinator.postProcessLLMOutput != nil)
        #expect(appState.fileCoordinator.applyVocabularyReplacementsWithMetadata != nil)
        #expect(appState.fileCoordinator.protectedTokensProvider != nil)

        let postProcessed = appState.recordingController.applyVocabularyReplacements?("we speaker funciona")
        #expect(postProcessed?.hasPrefix("zspeak") == true)
    }

    @Test("errorMessage dispara toast transitório e hasRecentError")
    func testErrorMessageTriggersTransientNotice() {
        let appState = AppState(skipBundlePermissionCheck: true)

        #expect(appState.hasRecentError == false)
        #expect(appState.transientNotice == nil)

        appState.errorMessage = "Falha simulada"
        #expect(appState.hasRecentError == true)
        #expect(appState.transientNotice?.kind == .error)
        #expect(appState.transientNotice?.message == "Falha simulada")

        appState.errorMessage = nil
        #expect(appState.hasRecentError == false)
        #expect(appState.transientNotice == nil)
    }

    @Test("persistTranscription do FileTranscriptionCoordinator grava com origin .file")
    func testFileCoordinatorPersistsWithFileOrigin() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("appstate-file-origin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let isolated = TestUserDefaults(prefix: "appstate-file-origin")
        defer { isolated.cleanup() }

        let appState = AppState(skipBundlePermissionCheck: true)
        let store = TranscriptionStore(baseDirectory: dir, userDefaults: isolated.defaults)
        appState.store = store

        let id = appState.fileCoordinator.persistTranscription?("texto do arquivo", "Parakeet Ultra (arquivo)", 42.0, nil, nil)
        #expect(id != nil)
        #expect(store.records.first?.origin == .file)
    }
}
