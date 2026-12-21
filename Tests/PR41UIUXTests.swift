import AppKit
import SwiftUI
import Testing
@testable import zspeak

@MainActor
@Suite("PR41UIUX")
struct PR41UIUXTests {

    @Test("RemotePage diferencia falha ao iniciar, erro em execução e estado normal")
    func remotePageStatusHelpers() {
        #expect(
            RemotePage.statusTitle(
                isEnabled: false,
                isRunning: false,
                hasServerError: true,
                activeDeviceName: nil,
                isCompanionConnected: false
            ) == "Servidor remoto desligado"
        )
        #expect(
            RemotePage.statusTitle(
                isEnabled: true,
                isRunning: false,
                hasServerError: true,
                activeDeviceName: nil,
                isCompanionConnected: false
            ) == "Falha ao iniciar servidor remoto"
        )
        #expect(
            RemotePage.statusTitle(
                isEnabled: true,
                isRunning: true,
                hasServerError: true,
                activeDeviceName: nil,
                isCompanionConnected: false
            ) == "Erro no servidor remoto"
        )
        #expect(
            RemotePage.statusTitle(
                isEnabled: true,
                isRunning: true,
                hasServerError: false,
                activeDeviceName: "Pixel 8",
                isCompanionConnected: true
            ) == "Pixel 8 conectado"
        )
        #expect(
            RemotePage.statusTitle(
                isEnabled: true,
                isRunning: true,
                hasServerError: false,
                activeDeviceName: nil,
                isCompanionConnected: false
            ) == "Aguardando dispositivo móvel"
        )

        #expect(RemotePage.statusBannerTone(isEnabled: false, isRunning: false, hasOnlineDevice: false, hasServerError: true) == .neutral)
        #expect(RemotePage.statusBannerTone(isEnabled: true, isRunning: true, hasOnlineDevice: true, hasServerError: true) == .danger)
        #expect(RemotePage.statusBannerTone(isEnabled: true, isRunning: false, hasOnlineDevice: false, hasServerError: false) == .warning)
        #expect(RemotePage.statusBannerTone(isEnabled: true, isRunning: true, hasOnlineDevice: true, hasServerError: false) == .success)
        #expect(RemotePage.statusBannerTone(isEnabled: true, isRunning: true, hasOnlineDevice: false, hasServerError: false) == .info)
    }

    @Test("RemotePage memoiza geração do QR Code apenas quando URL muda ou falta imagem")
    func remotePageQRCachePolicy() {
        #expect(!RemotePage.shouldRegenerateQR(cachedURL: "", targetURL: "", hasImage: false))
        #expect(RemotePage.shouldRegenerateQR(cachedURL: "", targetURL: "zspeak://pair?a=1", hasImage: false))
        #expect(!RemotePage.shouldRegenerateQR(cachedURL: "zspeak://pair?a=1", targetURL: "zspeak://pair?a=1", hasImage: true))
        #expect(RemotePage.shouldRegenerateQR(cachedURL: "zspeak://pair?a=1", targetURL: "zspeak://pair?a=1", hasImage: false))
        #expect(RemotePage.shouldRegenerateQR(cachedURL: "zspeak://pair?a=1", targetURL: "zspeak://pair?a=2", hasImage: true))
    }

    @Test("OverlayController oculta overlay principal no modo tray e mantém visível nos casos ativos")
    func overlayVisibilityPolicy() {
        #expect(
            !OverlayController.shouldShowOverlay(
                state: .recording,
                trayModeEnabled: true,
                promptModeEnabled: false,
                isSelectionTranslationVisible: false,
                hasTransientNotice: false
            )
        )
        #expect(
            !OverlayController.shouldShowOverlay(
                state: .idle,
                trayModeEnabled: true,
                promptModeEnabled: false,
                isSelectionTranslationVisible: false,
                hasTransientNotice: true
            )
        )
        #expect(
            OverlayController.shouldShowOverlay(
                state: .recording,
                trayModeEnabled: true,
                promptModeEnabled: true,
                isSelectionTranslationVisible: false,
                hasTransientNotice: false
            )
        )
        #expect(
            OverlayController.shouldShowOverlay(
                state: .idle,
                trayModeEnabled: true,
                promptModeEnabled: false,
                isSelectionTranslationVisible: true,
                hasTransientNotice: false
            )
        )
        #expect(
            OverlayController.shouldShowOverlay(
                state: .recording,
                trayModeEnabled: false,
                promptModeEnabled: false,
                isSelectionTranslationVisible: false,
                hasTransientNotice: false
            )
        )
        #expect(
            OverlayController.shouldShowOverlay(
                state: .idle,
                trayModeEnabled: false,
                promptModeEnabled: false,
                isSelectionTranslationVisible: false,
                hasTransientNotice: true
            )
        )
    }

    @Test("Overlay oculto renderiza sem erro e mantém dot/waveform congeláveis")
    func hiddenOverlayAndRecordingDotSupportInactiveMode() throws {
        let model = OverlayModel()
        #expect(model.isVisible)
        model.isVisible = false
        model.state = .recording
        model.focusedAppName = "Xcode"
        model.microphoneName = "Built-in Mic"
        model.recordingStartedAt = Date()

        let renderer = ImageRenderer(content: OverlayView(model: model))
        renderer.scale = 1
        let image = try #require(renderer.nsImage)
        #expect(image.size.width > 0 && image.size.height > 0)

        let dotRenderer = ImageRenderer(content: LiquidAuroraRecordingDot(reduceMotion: false, isActive: false))
        dotRenderer.scale = 1
        let dotImage = try #require(dotRenderer.nsImage)
        #expect(dotImage.size.width > 0 && dotImage.size.height > 0)
    }

    @Test("AudioFileView exibe detailSection para progresso único e erro mesmo em modo Texto corrido")
    func audioFileDetailSectionVisibility() {
        let running = FileTranscriptionQueue.previewItem(
            fileName: "audio.m4a",
            status: .running,
            phase: .transcribing(current: 1, total: 3)
        )
        let failed = FileTranscriptionQueue.previewItem(
            fileName: "erro.m4a",
            status: .failed("Arquivo inválido")
        )
        let cancelled = FileTranscriptionQueue.previewItem(
            fileName: "cancelado.m4a",
            status: .cancelled
        )
        let plainDone = FileTranscriptionQueue.previewItem(
            fileName: "ok.m4a",
            status: .done,
            result: FileTranscriptionResult(
                text: "Olá mundo",
                segments: nil,
                sourceFileName: "ok.m4a",
                durationSeconds: 2,
                samples: []
            )
        )
        let meetingDone = FileTranscriptionQueue.previewItem(
            fileName: "reuniao.m4a",
            status: .done,
            mode: .meeting,
            result: FileTranscriptionResult(
                text: "Ana: Olá",
                segments: [
                    TranscribedSegment(
                        speakerId: "Speaker 0",
                        startTimeSeconds: 0,
                        endTimeSeconds: 2,
                        text: "Olá"
                    )
                ],
                sourceFileName: "reuniao.m4a",
                durationSeconds: 2,
                samples: []
            )
        )

        #expect(AudioFileView.shouldShowDetailSection(items: [running], selectedItem: nil, mode: .plain))
        #expect(AudioFileView.shouldShowDetailSection(items: [running], selectedItem: nil, mode: .meeting))
        #expect(AudioFileView.shouldShowDetailSection(items: [failed], selectedItem: nil, mode: .plain))
        #expect(AudioFileView.shouldShowDetailSection(items: [plainDone, failed], selectedItem: failed, mode: .plain))
        #expect(!AudioFileView.shouldShowDetailSection(items: [running, failed], selectedItem: nil, mode: .plain))
        #expect(!AudioFileView.shouldShowDetailSection(items: [plainDone], selectedItem: plainDone, mode: .plain))
        #expect(!AudioFileView.shouldShowDetailSection(items: [plainDone], selectedItem: plainDone, mode: .meeting))
        #expect(AudioFileView.shouldShowDetailSection(items: [meetingDone], selectedItem: meetingDone, mode: .meeting))
        #expect(!AudioFileView.shouldShowDetailSection(items: [cancelled], selectedItem: cancelled, mode: .plain))
    }

    @Test("RemotePage com sinais de erro e LAN exposta renderiza via ImageRenderer")
    func remotePageRendersSecurityBanners() throws {
        let isolated = TestUserDefaults(prefix: "pr41-remote-page")
        defer { isolated.cleanup() }
        let server = RemoteBridgeServer(
            userDefaults: isolated.defaults,
            tokenStorage: InMemoryRemoteBridgeTokenStorage()
        )
        server.bindScope = .localNetwork
        #expect(server.isPlaintextLANExposureActive)
        #expect(server.transportSecurityWarning != nil)

        let view = RemotePage()
            .environment(server)
            .frame(width: 720, height: 640)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        let image = try #require(renderer.nsImage)
        #expect(image.size.width > 0 && image.size.height > 0)
    }

    @Test("Views de histórico, vocabulário, prompts e benchmark renderizam sem erro com stores vazias")
    func storeViewsRenderCleanly() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zspeak-pr41-uiux-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let appState = AppState(skipBundlePermissionCheck: true)
        let historyStore = TranscriptionStore(baseDirectory: dir)
        let vocabStore = VocabularyStore(baseDirectory: dir)
        let promptStore = CorrectionPromptStore(baseDirectory: dir)
        let benchmarkStore = BenchmarkStore(baseDirectory: dir)

        let views: [AnyView] = [
            AnyView(HistoryView(store: historyStore).frame(width: 720, height: 480)),
            AnyView(VocabularyView(appState: appState, store: vocabStore).frame(width: 720, height: 480)),
            AnyView(CorrectionPromptsView(appState: appState, store: promptStore).frame(width: 720, height: 480)),
            AnyView(
                BenchmarkView(
                    appState: appState,
                    store: benchmarkStore,
                    historyStore: historyStore,
                    initialIsLoadingFixtures: false
                )
                .frame(width: 720, height: 480)
            ),
        ]

        for view in views {
            let renderer = ImageRenderer(content: view)
            renderer.scale = 1
            let image = try #require(renderer.nsImage)
            #expect(image.size.width > 0 && image.size.height > 0)
        }
    }

    @Test("AudioFileView e FileTranscriptionQueue expõem progresso real de diarização")
    func diarizationProgressWiring() async throws {
        let phase: FileTranscriptionPhase = .diarizing(elapsed: 12, estimated: 48)
        let fallbackDescription = AudioFileView.phaseDescription(phase)
        #expect(!fallbackDescription.contains("/"))
        #expect(AudioFileView.phaseProgress(phase) == nil)

        let zeroTotal = AudioFileTranscriber.DiarizationProgress(
            elapsed: 12,
            estimated: 48,
            chunksProcessed: 0,
            totalChunks: 0
        )
        #expect(AudioFileView.phaseProgress(phase, diarizationProgress: zeroTotal) == nil)

        let partial = AudioFileTranscriber.DiarizationProgress(
            elapsed: 12,
            estimated: 48,
            chunksProcessed: 2,
            totalChunks: 8
        )
        let partialDescription = AudioFileView.phaseDescription(phase, diarizationProgress: partial)
        #expect(partialDescription.contains("2/8"))
        #expect(AudioFileView.phaseProgress(phase, diarizationProgress: partial) == 0.25)

        let overflow = AudioFileTranscriber.DiarizationProgress(
            elapsed: 12,
            estimated: 48,
            chunksProcessed: 12,
            totalChunks: 8
        )
        #expect(AudioFileView.phaseDescription(phase, diarizationProgress: overflow).contains("8/8"))
        #expect(AudioFileView.phaseProgress(phase, diarizationProgress: overflow) == 1.0)

        let queue = FileTranscriptionQueue()
        var capturedDuringDiarizing: AudioFileTranscriber.DiarizationProgress?
        var capturedAfterTransition: AudioFileTranscriber.DiarizationProgress?
        let dummyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("zspeak-diar-ui-\(UUID().uuidString).wav")
        try Data("x".utf8).write(to: dummyURL)
        defer { try? FileManager.default.removeItem(at: dummyURL) }

        queue.transcribeHandler = { request, onProgress in
            onProgress(.diarizing(elapsed: 1, estimated: 4))
            queue.updateActiveDiarizationProgress(partial)
            onProgress(.diarizing(elapsed: 2, estimated: 4))
            capturedDuringDiarizing = queue.items.first?.diarizationProgress
            onProgress(.transcribing(current: 1, total: 2))
            capturedAfterTransition = queue.items.first?.diarizationProgress
            return FileTranscriptionQueue.Outcome(
                result: FileTranscriptionResult(
                    text: "ok",
                    segments: nil,
                    sourceFileName: request.url.lastPathComponent,
                    durationSeconds: 1,
                    samples: []
                ),
                recordID: nil
            )
        }

        _ = queue.enqueue(urls: [dummyURL], mode: .meeting)
        for _ in 0..<200 where queue.items.first?.status.isFinished != true {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(queue.items.first?.status == .done)
        #expect(capturedDuringDiarizing == partial)
        #expect(capturedAfterTransition == nil)
        #expect(queue.items.first?.diarizationProgress == nil)
    }
}
