import AppKit
import SwiftUI
import Testing
@testable import zspeak

@MainActor
@Suite(
    "Visual Snapshots",
    .serialized,
    .disabled(
        if: ProcessInfo.processInfo.environment["CI"] != nil,
        "Rendering SwiftUI difere entre runner CI e Xcode local (fonts, materials); baselines são locais."
    )
)
struct VisualSnapshotTests {

    @Test("Overlay recording permanece estável")
    func testOverlayRecordingSnapshot() async throws {
        let model = OverlayModel()
        model.state = .recording
        model.focusedAppName = "Claude Code"
        model.microphoneName = "MacBook Pro Microphone"
        model.liveTranscriptionPreview = "Vamos transformar esta reunião em um resumo com decisões, riscos e próximos passos."
        model.getAudioLevel = { 0.42 }
        model.waveformAnimationPhaseOverride = 12.42
        model.waveformLevelOverride = 0.70

        try await SnapshotTestHelpers.assertSnapshot(
            named: "overlay-recording",
            of: OverlayView(model: model),
            size: CGSize(width: 440, height: 224)
        )
    }

    @Test("Overlay prompt com resultado expandido permanece estável")
    func testOverlayPromptSnapshot() async throws {
        let model = OverlayModel()
        model.state = .idle
        model.promptModeEnabled = true
        model.focusedAppName = "VS Code"
        model.prompts = [
            CorrectionPrompt(name: "Correção geral", systemPrompt: "", isActive: true),
            CorrectionPrompt(name: "Formalizar", systemPrompt: "", isActive: false),
        ]
        model.selectedPromptID = model.prompts.first?.id
        model.lastTranscription = "preciso ajustar o pipeline de deploy no kubernetes e revisar o banco"
        model.lastLLMResult = "Preciso ajustar o pipeline de deploy no Kubernetes e revisar o banco."
        model.lastLLMPromptName = "Correção geral"
        model.isResultExpanded = true

        try await SnapshotTestHelpers.assertSnapshot(
            named: "overlay-prompt",
            of: OverlayView(model: model),
            size: CGSize(width: 520, height: 520)
        )
    }

    @Test("Aba da pasta com transcrição aberta permanece estável")
    func testAudioFileFolderTabSnapshot() async throws {
        let appState = AppState(skipBundlePermissionCheck: true)
        let store = TranscriptionStore(baseDirectory: makeTemporaryDirectory())

        // Datas fixas: a lista real da pasta de Downloads varia por máquina e
        // tornaria o snapshot impossível de comparar.
        let base = Date(timeIntervalSince1970: 1_780_000_000)
        let entries = [
            RecentAudioScanner.Entry(
                url: URL(fileURLWithPath: "/Downloads/WhatsApp Ptt 2026-08-31 at 15.14.15.ogg"),
                fileName: "WhatsApp Ptt 2026-08-31 at 15.14.15.ogg",
                arrivedAt: base,
                sizeBytes: 143_360
            ),
            RecentAudioScanner.Entry(
                url: URL(fileURLWithPath: "/Downloads/9.ogg"),
                fileName: "9.ogg",
                arrivedAt: base.addingTimeInterval(-86_400),
                sizeBytes: 75_776
            ),
            RecentAudioScanner.Entry(
                url: URL(fileURLWithPath: "/Downloads/8.ogg"),
                fileName: "8.ogg",
                arrivedAt: base.addingTimeInterval(-90_000),
                sizeBytes: 47_104
            ),
        ]

        let view = AudioFileView(
            appState: appState,
            store: store,
            initialMode: .plain,
            previewFolderEntries: entries,
            initialSource: .folder
        )

        try await SnapshotTestHelpers.assertSnapshot(
            named: "audio-file-folder-tab",
            of: view,
            size: CGSize(width: 900, height: 700)
        )
    }

    @Test("Audio file processing permanece estável")
    func testAudioFileProcessingSnapshot() async throws {
        let appState = AppState(skipBundlePermissionCheck: true)
        let store = TranscriptionStore(baseDirectory: makeTemporaryDirectory())

        let view = AudioFileView(
            appState: appState,
            store: store,
            initialMode: .plain,
            previewItems: [
                FileTranscriptionQueue.previewItem(
                    fileName: "daily-standup.m4a",
                    status: .running,
                    phase: .transcribing(current: 2, total: 5)
                )
            ]
        )

        try await SnapshotTestHelpers.assertSnapshot(
            named: "audio-file-processing",
            of: view,
            size: CGSize(width: 720, height: 520)
        )
    }

    @Test("Reunião parcial exibe participantes e nova tentativa dos trechos ausentes")
    func testAudioFileResultMeetingSnapshot() async throws {
        let appState = AppState(skipBundlePermissionCheck: true)
        let store = TranscriptionStore(baseDirectory: makeTemporaryDirectory())
        let isolated = TestUserDefaults(prefix: "snapshot-meeting-partial")
        defer { isolated.cleanup() }
        let names = ["Speaker 0": "Ana", "Speaker 1": "Bruno"]
        let segments = [
            TranscribedSegment(
                speakerId: "Speaker 0",
                startTimeSeconds: 0,
                endTimeSeconds: 4.8,
                text: "Vamos revisar o deploy."
            ),
            TranscribedSegment(
                speakerId: "Speaker 1",
                startTimeSeconds: 8,
                endTimeSeconds: 12.2,
                text: "Eu ajusto o banco."
            ),
        ]
        let missing = SpeakerSegment(speakerId: "Speaker 0", startTimeSeconds: 5, endTimeSeconds: 8)
        let failures = [missing.startTimeSeconds...missing.endTimeSeconds]
        let result = FileTranscriptionResult(
            text: FileTranscriptionResult.meetingText(
                segments: segments,
                failedSegments: failures,
                speakerNames: names
            ),
            segments: segments,
            sourceFileName: "reuniao-opus.opus",
            durationSeconds: 12.2,
            samples: [],
            failedSegments: failures,
            meetingRecovery: MeetingRecovery(audioDigest: Data(), missing: [missing], recognized: segments)
        )
        let doneItem = FileTranscriptionQueue.previewItem(
            fileName: result.sourceFileName,
            status: .done,
            mode: .meeting,
            result: result
        )
        let view = AudioFileView(
            appState: appState,
            store: store,
            initialMode: .meeting,
            initialDiarizerState: .ready,
            initialSpeakerNames: names,
            previewItems: [doneItem],
            initialSelectedItemID: doneItem.id,
            previewFolderEntries: [],
            initialSource: .attached
        )
        .defaultAppStorage(isolated.defaults)

        try await SnapshotTestHelpers.assertSnapshot(
            named: "audio-file-meeting-result",
            of: view,
            size: CGSize(width: 820, height: 1_100)
        )
    }

    // MARK: - Overlay states

    @Test("Overlay preparing permanece estável")
    func testOverlayPreparingSnapshot() async throws {
        let model = OverlayModel()
        model.state = .preparing
        model.focusedAppName = "Cursor"
        // Congela a rolagem/respiração da waveform — sem o override, o offset
        // contínuo varia entre runs e o snapshot fica não-determinístico.
        model.waveformAnimationPhaseOverride = 0.42

        try await SnapshotTestHelpers.assertSnapshot(
            named: "overlay-preparing",
            of: OverlayView(model: model),
            size: CGSize(width: 440, height: 162)
        )
    }

    @Test("Overlay transcribing permanece estável")
    func testOverlayTranscribingSnapshot() async throws {
        let model = OverlayModel()
        model.state = .processing
        model.focusedAppName = "Cursor"

        try await SnapshotTestHelpers.assertSnapshot(
            named: "overlay-transcribing",
            of: OverlayView(model: model),
            size: CGSize(width: 440, height: 124)
        )
    }

    @Test("Overlay idle vazio permanece estável")
    func testOverlayIdleEmptySnapshot() async throws {
        let model = OverlayModel()
        model.state = .idle
        model.focusedAppName = "Cursor"
        model.promptModeEnabled = false
        model.lastTranscription = ""

        try await SnapshotTestHelpers.assertSnapshot(
            named: "overlay-idle-empty",
            of: OverlayView(model: model),
            size: CGSize(width: 320, height: 88)
        )
    }

    @Test("Overlay prompt mode sem prompts permanece estável")
    func testOverlayPromptModeNoPromptsSnapshot() async throws {
        // Cenário do bug UX da issue #13: modo prompt ativo mas sem prompts
        // cadastrados — o seletor deve mostrar "Selecionar prompt" e o botão
        // Aplicar fica desabilitado.
        let model = OverlayModel()
        model.state = .idle
        model.promptModeEnabled = true
        model.focusedAppName = "VS Code"
        model.prompts = []
        model.selectedPromptID = nil
        model.lastTranscription = ""
        model.lastLLMResult = nil

        try await SnapshotTestHelpers.assertSnapshot(
            named: "overlay-prompt-mode-no-prompts",
            of: OverlayView(model: model),
            size: CGSize(width: 520, height: 220)
        )
    }

    // MARK: - Settings

    @Test("Sidebar principal permanece estável")
    func testSettingsSidebarSnapshot() async throws {
        try await SnapshotTestHelpers.assertSnapshot(
            named: "settings-sidebar-overview",
            of: SettingsSidebar(selection: .constant(.overview)),
            size: CGSize(width: 240, height: 720)
        )
    }

    @Test("Settings overview permanece estável")
    func testSettingsOverviewSnapshot() async throws {
        let context = makeSettingsContext()
        context.historyStore.addRecord(
            text: "Preciso revisar o pipeline de deploy no Kubernetes e abrir um pull request.",
            modelName: "Parakeet TDT 0.6B V3",
            duration: 4.2,
            targetAppName: "Cursor",
            samples: nil
        )

        try await SnapshotTestHelpers.assertSnapshot(
            named: "settings-overview",
            of: settingsEnvironment(OverviewPage(), context: context),
            size: CGSize(width: 980, height: 720)
        )
    }

    @Test("Settings history permanece estável")
    func testSettingsHistorySnapshot() async throws {
        let context = makeSettingsContext()
        context.historyStore.addRecord(
            text: "Vamos ajustar o fluxo de permissões e validar a nova tela em dark mode.",
            modelName: "Parakeet TDT 0.6B V3",
            duration: 5.1,
            targetAppName: "Xcode",
            samples: nil
        )
        context.historyStore.addRecord(
            text: "Correção geral aplicada ao texto transcrito com termos técnicos em inglês.",
            modelName: "LLM local",
            duration: 0.8,
            targetAppName: "Cursor",
            samples: nil
        )

        try await SnapshotTestHelpers.assertSnapshot(
            named: "settings-history",
            of: HistoryView(store: context.historyStore),
            size: CGSize(width: 980, height: 720)
        )
    }

    @Test("Settings benchmark permanece estável")
    func testSettingsBenchmarkSnapshot() async throws {
        let context = makeSettingsContext()
        context.benchmarkStore.fixtures = [
            BenchmarkFixture(
                id: UUID(),
                name: "Frase técnica PT-BR",
                expectedText: "Ajustar o pipeline de deploy no Kubernetes",
                audioFileName: "fixture-pt.wav",
                duration: 4.8,
                lastResult: BenchmarkResult(
                    transcribedText: "Ajustar o pipeline de deploy no Kubernetes",
                    latency: 0.84,
                    timestamp: Date(),
                    similarity: 0.96,
                    wordErrorRate: 0.04,
                    characterErrorRate: 0.02
                )
            ),
            BenchmarkFixture(
                id: UUID(),
                name: "Code-switching",
                expectedText: "Abrir pull request e revisar cache Redis",
                audioFileName: "fixture-code.wav",
                duration: 3.6,
                lastResult: BenchmarkResult(
                    transcribedText: "Abrir pull request e revisar cache Redis",
                    latency: 0.66,
                    timestamp: Date(),
                    similarity: 0.92,
                    wordErrorRate: 0.08,
                    characterErrorRate: 0.03
                )
            ),
        ]

        // Um gabarito revisado entra no resumo. O segundo permanece pendente.
        context.benchmarkStore.markReviewed(fixtureID: context.benchmarkStore.fixtures[0].id)
        try await SnapshotTestHelpers.assertSnapshot(
            named: "settings-benchmark",
            of: BenchmarkView(
                appState: context.appState,
                store: context.benchmarkStore,
                historyStore: context.historyStore,
                initialIsLoadingFixtures: false
            ),
            size: CGSize(width: 980, height: 820)
        )
    }

    @Test("Settings vocabulary permanece estável")
    func testSettingsVocabularySnapshot() async throws {
        let context = makeSettingsContext()
        context.vocabularyStore.addEntry(term: "GitHub Actions", aliases: ["guithub actions", "git actions"], weight: 14)
        context.vocabularyStore.addEntry(term: "CoreML", aliases: ["core ml"], weight: 12)

        try await SnapshotTestHelpers.assertSnapshot(
            named: "settings-vocabulary",
            of: VocabularyView(appState: context.appState, store: context.vocabularyStore),
            size: CGSize(width: 980, height: 760)
        )
    }

    @Test("Settings vocabulary edição de termo permanece estável")
    func testSettingsVocabularyEditingSnapshot() async throws {
        let context = makeSettingsContext()
        while let entry = context.vocabularyStore.entries.first {
            context.vocabularyStore.deleteEntry(entry)
        }

        context.vocabularyStore.addEntry(
            term: "branch stage",
            aliases: ["brent stage", "brand stage", "brain stage"],
            weight: 15
        )

        let entryID = try #require(context.vocabularyStore.entries.first?.id)

        try await SnapshotTestHelpers.assertSnapshot(
            named: "settings-vocabulary-editing",
            of: VocabularyView(
                appState: context.appState,
                store: context.vocabularyStore,
                initialExpandedIDs: [entryID]
            ),
            size: CGSize(width: 980, height: 760)
        )
    }

    @Test("Modal de novo termo do vocabulário permanece estável")
    func testVocabularyNewTermSheetSnapshot() async throws {
        try await SnapshotTestHelpers.assertSnapshot(
            named: "settings-vocabulary-new-term",
            of: NewVocabularyTermSheet { _, _, _, _ in },
            size: CGSize(width: 440, height: 440)
        )
    }

    @Test("Settings correction permanece estável")
    func testSettingsCorrectionSnapshot() async throws {
        let context = makeSettingsContext()

        try await SnapshotTestHelpers.assertSnapshot(
            named: "settings-correction",
            of: CorrectionPromptsView(appState: context.appState, store: context.correctionPromptStore),
            size: CGSize(width: 980, height: 900)
        )
    }

    @Test("Settings keyboard permanece estável")
    func testSettingsKeyboardSnapshot() async throws {
        let context = makeSettingsContext()

        try await SnapshotTestHelpers.assertSnapshot(
            named: "settings-keyboard",
            of: settingsEnvironment(KeyboardPage(), context: context),
            size: CGSize(width: 980, height: 720)
        )
    }

    @Test("Settings microphone permanece estável")
    func testSettingsMicrophoneSnapshot() async throws {
        let context = makeSettingsContext()

        try await SnapshotTestHelpers.assertSnapshot(
            named: "settings-microphone",
            of: settingsEnvironment(MicrophonePage(), context: context),
            size: CGSize(width: 980, height: 720)
        )
    }

    @Test("Settings mostra captura combinada ativada")
    func testSettingsCombinedAudioSnapshot() async throws {
        let isolated = TestUserDefaults(prefix: "snapshot-system-audio")
        defer { isolated.cleanup() }
        let defaults = isolated.defaults
        defaults.set(true, forKey: RecordingAudioCapture.systemAudioEnabledKey)
        defaults.set(true, forKey: RecordingAudioCapture.microphoneWithSystemAudioKey)
        let context = makeSettingsContext()
        try await SnapshotTestHelpers.assertSnapshot(
            named: "settings-combined-audio",
            of: settingsEnvironment(MicrophonePage(defaults: defaults), context: context),
            size: CGSize(width: 980, height: 720)
        )
    }

    @Test("Settings mostra captura somente do computador para ouvir nos fones")
    func testSettingsSystemOnlySnapshot() async throws {
        let isolated = TestUserDefaults(prefix: "snapshot-system-only")
        defer { isolated.cleanup() }
        let defaults = isolated.defaults
        defaults.set(true, forKey: RecordingAudioCapture.systemAudioEnabledKey)
        let context = makeSettingsContext()
        try await SnapshotTestHelpers.assertSnapshot(
            named: "settings-system-only",
            of: settingsEnvironment(MicrophonePage(defaults: defaults), context: context),
            size: CGSize(width: 980, height: 720)
        )
    }

    @Test("Settings mostra permissão de áudio do computador pendente")
    func testSettingsSystemAudioPermissionSnapshot() async throws {
        let isolated = TestUserDefaults(prefix: "snapshot-system-audio-permission")
        defer { isolated.cleanup() }
        let defaults = isolated.defaults
        defaults.set(true, forKey: RecordingAudioCapture.systemAudioEnabledKey)
        let context = makeSettingsContext()
        try await SnapshotTestHelpers.assertSnapshot(
            named: "settings-system-audio-permission",
            of: settingsEnvironment(PermissionsPage(refreshOnAppear: false, defaults: defaults, systemAudioPermissionGranted: false), context: context),
            size: CGSize(width: 980, height: 980)
        )
    }

    @Test("Overview não mostra pronto quando falta permissão do áudio do computador")
    func testOverviewSystemAudioPermissionSnapshot() async throws {
        let isolated = TestUserDefaults(prefix: "snapshot-system-audio-overview")
        defer { isolated.cleanup() }
        let defaults = isolated.defaults
        defaults.set(true, forKey: RecordingAudioCapture.systemAudioEnabledKey)
        let context = makeSettingsContext()
        try await SnapshotTestHelpers.assertSnapshot(
            named: "overview-system-audio-permission",
            of: settingsEnvironment(OverviewPage(defaults: defaults, systemAudioPermissionGranted: false), context: context),
            size: CGSize(width: 980, height: 760)
        )
    }

    @Test("Settings general permanece estável")
    func testSettingsGeneralSnapshot() async throws {
        try await SnapshotTestHelpers.assertSnapshot(
            named: "settings-general",
            of: GeneralPage(),
            size: CGSize(width: 980, height: 720)
        )
    }

    @Test("Settings permissions permanece estável")
    func testSettingsPermissionsSnapshot() async throws {
        let context = makeSettingsContext()

        try await SnapshotTestHelpers.assertSnapshot(
            named: "settings-permissions",
            of: settingsEnvironment(PermissionsPage(refreshOnAppear: false), context: context),
            size: CGSize(width: 980, height: 760)
        )
    }

    @Test("Settings about permanece estável")
    func testSettingsAboutSnapshot() async throws {
        try await SnapshotTestHelpers.assertSnapshot(
            named: "settings-about",
            of: AboutPage(),
            size: CGSize(width: 980, height: 720)
        )
    }

    // MARK: - MenuBar
    //
    // Snapshots de `MenuBarView` ficam pra Onda 2: hoje ele depende de
    // `microphoneManager.permissionState` (global, lido via AVCaptureDevice) e
    // `accessibilityManager.isGranted` (global, AXIsProcessTrusted). Ambos
    // variam com o ambiente de execução e tornam o snapshot não-determinístico.
    // Depois da refatoração do AppState (issue #24) os managers terão injeção
    // de dependência com estado mockável e esses testes voltam.

    // MARK: - Helpers

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private struct SettingsSnapshotContext {
        let isolatedDefaults: TestUserDefaults
        let appState: AppState
        let historyStore: TranscriptionStore
        let benchmarkStore: BenchmarkStore
        let vocabularyStore: VocabularyStore
        let correctionPromptStore: CorrectionPromptStore
        let activationKeyManager: ActivationKeyManager
        let accessibilityManager: AccessibilityManager
        let promptModeManager: PromptModeManager
    }

    private func makeSettingsContext() -> SettingsSnapshotContext {
        let isolatedDefaults = TestUserDefaults(prefix: "snapshot-settings-context")
        let appState = AppState(skipBundlePermissionCheck: true)
        let historyStore = TranscriptionStore(baseDirectory: makeTemporaryDirectory())
        let benchmarkStore = BenchmarkStore(baseDirectory: makeTemporaryDirectory())
        let vocabularyStore = VocabularyStore(baseDirectory: makeTemporaryDirectory())
        let correctionPromptStore = CorrectionPromptStore(baseDirectory: makeTemporaryDirectory())
        let promptModeManager = PromptModeManager()
        let activationKeyManager = ActivationKeyManager(userDefaults: isolatedDefaults.defaults)
        let accessibilityManager = AccessibilityManager(initialIsGranted: true, startPolling: false)

        appState.microphoneManager.permissionState = .authorized
        appState.microphoneManager.useSystemDefault = false
        appState.microphoneManager.microphones = []
        appState.accessibilityGranted = true

        activationKeyManager.selectedKey = .rightCommand
        activationKeyManager.activationMode = .toggle
        activationKeyManager.escapeToCancel = true
        activationKeyManager.customShortcutDescription = ""

        appState.store = historyStore
        appState.benchmarkStore = benchmarkStore
        appState.vocabularyStore = vocabularyStore
        appState.correctionPromptStore = correctionPromptStore
        appState.promptModeManager = promptModeManager

        return SettingsSnapshotContext(
            isolatedDefaults: isolatedDefaults,
            appState: appState,
            historyStore: historyStore,
            benchmarkStore: benchmarkStore,
            vocabularyStore: vocabularyStore,
            correctionPromptStore: correctionPromptStore,
            activationKeyManager: activationKeyManager,
            accessibilityManager: accessibilityManager,
            promptModeManager: promptModeManager
        )
    }

    private func settingsEnvironment<V: View>(_ view: V, context: SettingsSnapshotContext) -> some View {
        view
            .environment(context.appState)
            .environment(context.appState.microphoneManager)
            .environment(context.activationKeyManager)
            .environment(context.accessibilityManager)
            .environment(context.historyStore)
            .environment(context.benchmarkStore)
            .environment(context.vocabularyStore)
            .environment(context.correctionPromptStore)
            .environment(context.promptModeManager)
    }
}
