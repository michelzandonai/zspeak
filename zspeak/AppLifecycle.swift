import AppKit
import SwiftUI

@MainActor
struct AppAppearanceInstaller {
    private let applyAppearance: (NSAppearance?) -> Void

    init(applyAppearance: @escaping (NSAppearance?) -> Void) {
        self.applyAppearance = applyAppearance
    }

    static var live: AppAppearanceInstaller {
        AppAppearanceInstaller { appearance in
            NSApplication.shared.appearance = appearance
        }
    }

    func applyDarkAquaAppearance() {
        applyAppearance(NSAppearance(named: .darkAqua))
    }
}

@MainActor
struct AppDockIconInstaller {
    private let setActivationPolicy: (NSApplication.ActivationPolicy) -> Bool

    init(setActivationPolicy: @escaping (NSApplication.ActivationPolicy) -> Bool) {
        self.setActivationPolicy = setActivationPolicy
    }

    static var live: AppDockIconInstaller {
        AppDockIconInstaller { policy in
            NSApplication.shared.setActivationPolicy(policy)
        }
    }

    func showDockIcon() {
        _ = setActivationPolicy(.regular)
    }

    func hideDockIcon() {
        _ = setActivationPolicy(.accessory)
    }
}

@MainActor
final class ZSpeakAppDelegate: NSObject, NSApplicationDelegate {
    static var onDidFinishLaunching: (() -> Void)?
    static var onWillTerminate: (() -> Void)?
    static var onShouldHandleReopen: (() -> Void)?

    /// Handler de "Abrir com" / arrastar no ícone do Dock. Instalado no
    /// `onDidFinishLaunching`; até lá as URLs ficam represadas em
    /// `pendingOpenURLs` — o Finder pode abrir o app JÁ com arquivos, e sem o
    /// buffer esse primeiro lote se perderia.
    static var onOpenURLs: (([URL]) -> Void)? {
        didSet {
            guard let onOpenURLs, !pendingOpenURLs.isEmpty else { return }
            let pending = pendingOpenURLs
            pendingOpenURLs = []
            onOpenURLs(pending)
        }
    }

    private static var pendingOpenURLs: [URL] = []

    private let appearanceInstaller: AppAppearanceInstaller
    private let dockIconInstaller: AppDockIconInstaller

    override convenience init() {
        self.init(appearanceInstaller: .live, dockIconInstaller: .live)
    }

    init(
        appearanceInstaller: AppAppearanceInstaller,
        dockIconInstaller: AppDockIconInstaller = .live
    ) {
        self.appearanceInstaller = appearanceInstaller
        self.dockIconInstaller = dockIconInstaller
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        appearanceInstaller.applyDarkAquaAppearance()
        dockIconInstaller.showDockIcon()
        Self.onDidFinishLaunching?()
    }

    func applicationWillTerminate(_ notification: Notification) {
        Self.onWillTerminate?()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if let handler = Self.onOpenURLs {
            handler(urls)
        } else {
            Self.pendingOpenURLs.append(contentsOf: urls)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            Self.onShouldHandleReopen?()
        }
        return true
    }
}

@MainActor
struct StartupWindowPresenter {
    private let hasPendingPermissions: () -> Bool
    private let isSilentLoginLaunch: () -> Bool
    private let showSettings: (SettingsPage) -> Void

    init(
        hasPendingPermissions: @escaping () -> Bool = { false },
        isSilentLoginLaunch: @escaping () -> Bool = { StartupWindowPresenter.detectSilentLoginLaunch() },
        showSettings: @escaping (SettingsPage) -> Void
    ) {
        self.hasPendingPermissions = hasPendingPermissions
        self.isSilentLoginLaunch = isSilentLoginLaunch
        self.showSettings = showSettings
    }

    /// Abre Configurações no startup APENAS quando há permissão pendente
    /// (direto em `.permissions`) ou abertura manual (`.overview`).
    /// No login silencioso (`LaunchAtLogin`) com todas as permissões OK,
    /// não abre janela. Retorna `true` se abriu Settings.
    @discardableResult
    func showInitialWindow() -> Bool {
        if hasPendingPermissions() {
            showSettings(.permissions)
            return true
        }
        guard !isSilentLoginLaunch() else { return false }
        showSettings(.overview)
        return true
    }

    /// Detecta inicialização silenciosa via Login Item do macOS (`keyAELaunchedAsLogInItem`).
    static func detectSilentLoginLaunch() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == AEEventID(kAEOpenApplication),
              let prop = event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData)) else {
            return false
        }
        return prop.enumCodeValue == DescType(keyAELaunchedAsLogInItem)
    }
}

@MainActor
struct SettingsWindowPresenter {
    private let setInitialPage: (String) -> Void
    private let showDockIcon: () -> Void
    private let activateApplication: () -> Void
    private let showWindow: () -> Void

    init(
        setInitialPage: @escaping (String) -> Void,
        showDockIcon: @escaping () -> Void = {},
        activateApplication: @escaping () -> Void,
        showWindow: @escaping () -> Void
    ) {
        self.setInitialPage = setInitialPage
        self.showDockIcon = showDockIcon
        self.activateApplication = activateApplication
        self.showWindow = showWindow
    }

    func show(_ page: SettingsPage) {
        setInitialPage(page.rawValue)
        showDockIcon()
        activateApplication()
        showWindow()
    }
}

@MainActor
final class SettingsWindowController {
    private let appState: AppState
    private let activationKeyManager: ActivationKeyManager
    private let accessibilityManager: AccessibilityManager
    private let store: TranscriptionStore
    private let benchmarkStore: BenchmarkStore
    private let vocabularyStore: VocabularyStore
    private let correctionPromptStore: CorrectionPromptStore
    private let promptModeManager: PromptModeManager
    private let cloudSyncManager: CloudSyncManager
    private var window: NSWindow?
    private lazy var presenter = SettingsWindowPresenter(
        setInitialPage: { page in
            UserDefaults.standard.set(page, forKey: "settings.initialPage")
        },
        showDockIcon: {
            NSApp.setActivationPolicy(.regular)
        },
        activateApplication: {
            NSApp.activate(ignoringOtherApps: true)
        },
        showWindow: { [weak self] in
            self?.showWindow()
        }
    )

    init(
        appState: AppState,
        activationKeyManager: ActivationKeyManager,
        accessibilityManager: AccessibilityManager,
        store: TranscriptionStore,
        benchmarkStore: BenchmarkStore,
        vocabularyStore: VocabularyStore,
        correctionPromptStore: CorrectionPromptStore,
        promptModeManager: PromptModeManager,
        cloudSyncManager: CloudSyncManager
    ) {
        self.appState = appState
        self.activationKeyManager = activationKeyManager
        self.accessibilityManager = accessibilityManager
        self.store = store
        self.benchmarkStore = benchmarkStore
        self.vocabularyStore = vocabularyStore
        self.correctionPromptStore = correctionPromptStore
        self.promptModeManager = promptModeManager
        self.cloudSyncManager = cloudSyncManager
    }

    func show(initialPage: SettingsPage = .overview) {
        presenter.show(initialPage)
    }

    private func showWindow() {
        if window == nil {
            let content = SettingsView()
                .preferredColorScheme(.dark)
                .environment(appState)
                .environment(appState.microphoneManager)
                .environment(activationKeyManager)
                .environment(accessibilityManager)
                .environment(store)
                .environment(benchmarkStore)
                .environment(vocabularyStore)
                .environment(correctionPromptStore)
                .environment(promptModeManager)
                .environment(appState.remoteBridgeServer)
                .environment(cloudSyncManager)

            let hostingController = NSHostingController(rootView: content)
            let settingsWindow = NSWindow(contentViewController: hostingController)
            settingsWindow.title = "Configurações"
            settingsWindow.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            settingsWindow.setContentSize(NSSize(width: 920, height: 640))
            applyZSpeakChrome(to: settingsWindow)
            settingsWindow.center()
            settingsWindow.isReleasedWhenClosed = false
            settingsWindow.standardWindowButton(.miniaturizeButton)?.isHidden = true
            settingsWindow.standardWindowButton(.zoomButton)?.isHidden = true
            window = settingsWindow
        }

        window?.makeKeyAndOrderFront(nil)
    }
}

@MainActor
final class AudioFileWindowController {
    private let appState: AppState
    private let store: TranscriptionStore
    private var window: NSWindow?

    init(appState: AppState, store: TranscriptionStore) {
        self.appState = appState
        self.store = store
    }

    func show() {
        if window == nil {
            let content = AudioFileWindowContent()
                .preferredColorScheme(.dark)
                .environment(appState)
                .environment(store)

            let hostingController = NSHostingController(rootView: content)
            let audioFileWindow = NSWindow(contentViewController: hostingController)
            audioFileWindow.title = "Transcrever arquivo"
            audioFileWindow.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            audioFileWindow.setContentSize(NSSize(width: 720, height: 580))
            applyZSpeakChrome(to: audioFileWindow)
            audioFileWindow.center()
            audioFileWindow.isReleasedWhenClosed = false
            window = audioFileWindow
        }

        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    private let appState: AppState
    private let store: TranscriptionStore
    private let promptModeManager: PromptModeManager
    private let accessibilityManager: AccessibilityManager
    private let settingsWindowController: SettingsWindowController
    private let audioFileWindowController: AudioFileWindowController
    private let activationKeyManager: ActivationKeyManager?
    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    /// Mini-overlay do modo tray — mostra a cauda recente da transcrição em
    /// até quatro linhas logo abaixo da barra de menu.
    private let infoPanel = TrayInfoOverlayPanel()
    private var lastTrayIconAppPID: pid_t?

    init(
        appState: AppState,
        store: TranscriptionStore,
        promptModeManager: PromptModeManager,
        accessibilityManager: AccessibilityManager,
        settingsWindowController: SettingsWindowController,
        audioFileWindowController: AudioFileWindowController,
        activationKeyManager: ActivationKeyManager? = nil
    ) {
        self.appState = appState
        self.store = store
        self.promptModeManager = promptModeManager
        self.accessibilityManager = accessibilityManager
        self.settingsWindowController = settingsWindowController
        self.audioFileWindowController = audioFileWindowController
        self.activationKeyManager = activationKeyManager
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        menu.delegate = self
        menu.appearance = NSAppearance(named: .darkAqua)
        // Sem isto, o AppKit re-habilita itens com action+target e ignora o
        // `isEnabled = false` de "Iniciar Gravação"/"Transcrever arquivo..."
        // enquanto o modelo ainda carrega.
        menu.autoenablesItems = false
        statusItem.menu = menu
        infoPanel.overlayModel.getAudioLevel = { [weak appState] in
            appState?.currentAudioLevel() ?? 0
        }
        infoPanel.overlayModel.getMicClipping = { [weak appState] in
            appState?.isMicClipping() ?? false
        }
        updateButton()
        startObserving()
    }

    func menuWillOpen(_ menu: NSMenu) {
        rebuildMenu()
    }

    private func startObserving() {
        withObservationTracking {
            _ = appState.state
            _ = appState.recordingStartedAt
            _ = appState.recordingController.recordingSourceLabel
            _ = appState.isModelReady
            _ = appState.modelLoadError
            _ = appState.isLoadingModel
            _ = appState.selectedASRModel
            _ = appState.qwen3ASRState
            _ = appState.isSwitchingASRModel
            _ = appState.microphoneManager.permissionState
            _ = appState.errorMessage
            _ = appState.transientNotice
            _ = appState.isAwaitingEscapeConfirmation
            _ = appState.lastCaptureStartLatencyMs
            // Modo compacto: o texto ao vivo aparece no próprio item do tray.
            _ = appState.liveTranscriptionPreview
            // Modo Prompt esconde o mini-overlay (overlay grande em cena).
            _ = promptModeManager.isEnabled
            _ = activationKeyManager?.escapeToCancel
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.updateButton()
                self?.startObserving()
            }
        }
    }

    private func updateButton() {
        let trayModeEnabled = TrayLivePreview.isEnabled()
        let hasTransientNotice = appState.transientNotice != nil
        let infoOverlayVisible = TrayInfoOverlay.isVisible(
            state: appState.state,
            trayModeEnabled: trayModeEnabled,
            promptModeActive: promptModeManager.isEnabled,
            hasTransientNotice: hasTransientNotice
        )
        let hasWarning = appState.hasRecentError

        // Com o mini-overlay em cena o texto já aparece logo abaixo da barra —
        // o item do tray fica no selo compacto (ZS + indicador de estado/aviso).
        let itemPresentation = infoOverlayVisible
            ? TrayLivePreview.compactBadge(state: appState.state, hasWarning: hasWarning)
            : TrayLivePreview.presentation(
                state: appState.state,
                previewText: appState.liveTranscriptionPreview,
                enabled: trayModeEnabled,
                maxWidth: TrayLivePreview.maxWidth(),
                hasWarning: hasWarning
            )
        TrayLivePreview.apply(itemPresentation, to: statusItem)
        if appState.state == .preparing || (appState.state == .idle && !hasWarning) {
            statusItem.button?.setAccessibilityLabel("zspeak, \(statusText)")
        }
        let errorSuffix = appState.errorMessage.map { " · ⚠️ \($0)" } ?? ""
        statusItem.button?.toolTip = "\(statusText) · \(appState.selectedASRModel.shortName) · \(appState.recordingController.recordingSourceLabel)\(errorSuffix)"

        let activeDictation = appState.isRecordingOrPreparing || appState.state == .processing
        let targetApp = activeDictation ? TextInserter.previousApp : nil
        let targetAppPID = targetApp?.processIdentifier
        infoPanel.overlayModel.sourceLabel = appState.isRecordingOrPreparing ? appState.recordingController.recordingSourceLabel : nil
        infoPanel.overlayModel.focusedAppName = targetApp?.localizedName
        if lastTrayIconAppPID != targetAppPID {
            lastTrayIconAppPID = targetAppPID
            infoPanel.overlayModel.focusedAppIcon = targetApp?.icon
        }
        infoPanel.overlayModel.isDevContext = (activeDictation && targetApp != nil)
            ? appState.isFocusedAppDevContext
            : nil
        infoPanel.overlayModel.escapeToCancel = activationKeyManager?.escapeToCancel ?? true
        infoPanel.overlayModel.isAwaitingEscapeConfirmation = appState.isAwaitingEscapeConfirmation
        infoPanel.overlayModel.captureLatencyMs = appState.lastCaptureStartLatencyMs
        infoPanel.overlayModel.showLatency = UserDefaults.standard.bool(forKey: "showOverlayLatency")
        infoPanel.overlayModel.transientNotice = appState.transientNotice

        // Mini-overlay sob a barra de menu com a cauda recente do texto ou toast transitório.
        if infoOverlayVisible {
            infoPanel.present(
                TrayLivePreview.presentation(
                    state: appState.state,
                    previewText: appState.liveTranscriptionPreview,
                    enabled: trayModeEnabled,
                    maxWidth: TrayLivePreview.maxWidth(),
                    hasWarning: hasWarning
                ),
                recordingStartedAt: appState.recordingStartedAt,
                anchoredTo: statusItem.button
            )
        } else {
            infoPanel.dismiss()
        }
    }

    private func rebuildMenu() {
        menu.removeAllItems()

        addItem(title: statusText, symbolName: statusIconName, enabled: false)
        addItem(title: "Fonte: \(appState.recordingController.recordingSourceLabel)", symbolName: "waveform", enabled: false)
        addItem(title: "Alternar computador / minha voz", symbolName: "arrow.triangle.2.circlepath", action: #selector(toggleRecordingSource))
        addASRModelSubmenu()
        menu.addItem(.separator())

        if promptModeManager.isEnabled {
            addItem(title: "Modo Prompt LLM: ATIVO", symbolName: "sparkles", enabled: false)
        }

        if appState.isSelectionLookupModeEnabled {
            addItem(title: "Modo Tradução: ATIVO", symbolName: "text.magnifyingglass", enabled: false)
        }

        addItem(
            title: promptModeManager.isEnabled ? "Desligar Modo Prompt" : "Ligar Modo Prompt",
            symbolName: "sparkles",
            action: #selector(togglePromptMode)
        )
        addItem(
            title: appState.isSelectionLookupModeEnabled ? "Desligar Modo Tradução" : "Ligar Modo Tradução",
            symbolName: "text.magnifyingglass",
            action: #selector(toggleSelectionLookupMode)
        )

        if appState.recordingController.requiresMicrophone && appState.microphoneManager.permissionState != .authorized {
            addItem(title: microphonePermissionTitle, symbolName: "mic.slash", enabled: false)

            if appState.microphoneManager.permissionState != .notDetermined {
                addItem(
                    title: "Configurar Microfone...",
                    symbolName: "gearshape",
                    action: #selector(openPermissionsSettings)
                )
            }
        }

        if !accessibilityManager.isGranted {
            addItem(title: "Acessibilidade ausente: sem colagem automática", symbolName: "exclamationmark.triangle", enabled: false)
            addItem(
                title: "Configurar Acessibilidade...",
                symbolName: "gearshape",
                action: #selector(openPermissionsSettings)
            )
        }

        menu.addItem(.separator())

        addItem(
            title: appState.isRecordingOrPreparing ? "Parar Gravação" : "Iniciar Gravação",
            symbolName: appState.isRecordingOrPreparing ? "stop.fill" : "mic.fill",
            action: #selector(toggleRecording),
            enabled: appState.state != .processing && appState.isModelReady,
            keyEquivalent: "r"
        )

        menu.addItem(.separator())

        let recentRecords = Array(store.records.prefix(5))
        if let lastRecord = recentRecords.first {
            addItem(title: "Última transcrição:", enabled: false)
            addCopyItem(text: lastRecord.text)
            addCorrectInVocabularyItem(title: "Corrigir última no Vocabulário…", text: lastRecord.text)
            if recentRecords.count > 1 {
                addRecentTranscriptionsSubmenu(records: recentRecords)
            }
            menu.addItem(.separator())
        } else if !appState.lastTranscription.isEmpty {
            addItem(title: "Última transcrição:", enabled: false)
            addCopyItem(text: appState.lastTranscription)
            addCorrectInVocabularyItem(title: "Corrigir no Vocabulário…", text: appState.lastTranscription)
            menu.addItem(.separator())
        }

        if let error = appState.errorMessage {
            addItem(title: error, symbolName: "exclamationmark.triangle", enabled: false)
            addItem(
                title: "Dispensar aviso",
                symbolName: "xmark.circle",
                action: #selector(dismissRecentError)
            )
            menu.addItem(.separator())
        }

        if appState.modelLoadError != nil && !appState.isLoadingModel {
            addItem(
                title: "Tentar carregar o modelo novamente",
                symbolName: "arrow.clockwise",
                action: #selector(retryModelLoad)
            )
        }

        addItem(
            title: "Histórico...",
            symbolName: "clock.arrow.circlepath",
            action: #selector(openHistorySettings)
        )

        addItem(
            title: "Vocabulário...",
            symbolName: "text.book.closed",
            action: #selector(openVocabularySettings)
        )

        addItem(
            title: "Transcrever arquivo...",
            symbolName: "waveform.badge.plus",
            action: #selector(openAudioFileWindow),
            enabled: appState.isModelReady,
            keyEquivalent: "T"
        )

        addItem(
            title: "Configurações...",
            symbolName: "gearshape",
            action: #selector(openSettings),
            keyEquivalent: ","
        )

        addItem(
            title: "Sair",
            symbolName: "power",
            action: #selector(quit),
            keyEquivalent: "q"
        )
    }

    private func addItem(
        title: String,
        symbolName: String? = nil,
        action: Selector? = nil,
        enabled: Bool = true,
        keyEquivalent: String = ""
    ) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        item.target = action == nil ? nil : self
        item.isEnabled = enabled
        if let symbolName {
            item.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
        }
        menu.addItem(item)
    }

    private func addCopyItem(text: String) {
        let singleLine = TrayLivePreview.sanitizedSingleLine(text)
        let truncatedText = singleLine.prefix(80) + (singleLine.count > 80 ? "..." : "")
        let item = NSMenuItem(title: String(truncatedText), action: #selector(copyTranscription(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = text
        item.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        menu.addItem(item)
    }

    private func addCorrectInVocabularyItem(title: String, text: String) {
        let item = NSMenuItem(title: title, action: #selector(correctInVocabulary(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = text
        item.image = NSImage(systemSymbolName: "text.book.closed", accessibilityDescription: nil)
        menu.addItem(item)
    }

    private func addRecentTranscriptionsSubmenu(records: [TranscriptionRecord]) {
        let parentItem = NSMenuItem(title: "Últimas 5 transcrições", action: nil, keyEquivalent: "")
        parentItem.image = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: nil)

        let submenu = NSMenu(title: "Últimas 5 transcrições")
        submenu.appearance = NSAppearance(named: .darkAqua)
        submenu.autoenablesItems = false

        for record in records {
            let singleLine = TrayLivePreview.sanitizedSingleLine(record.text)
            let label = String(singleLine.prefix(58)) + (singleLine.count > 58 ? "…" : "")
            let entryItem = NSMenuItem(title: label, action: #selector(copyTranscription(_:)), keyEquivalent: "")
            entryItem.target = self
            entryItem.representedObject = record.text

            let actionsMenu = NSMenu(title: label)
            actionsMenu.appearance = NSAppearance(named: .darkAqua)
            actionsMenu.autoenablesItems = false

            let copyAction = NSMenuItem(title: "Copiar texto", action: #selector(copyTranscription(_:)), keyEquivalent: "")
            copyAction.target = self
            copyAction.representedObject = record.text
            copyAction.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
            actionsMenu.addItem(copyAction)

            let vocabAction = NSMenuItem(title: "Corrigir no Vocabulário…", action: #selector(correctInVocabulary(_:)), keyEquivalent: "")
            vocabAction.target = self
            vocabAction.representedObject = record.text
            vocabAction.image = NSImage(systemSymbolName: "text.book.closed", accessibilityDescription: nil)
            actionsMenu.addItem(vocabAction)

            entryItem.submenu = actionsMenu
            submenu.addItem(entryItem)
        }

        parentItem.submenu = submenu
        menu.addItem(parentItem)
    }

    private func addASRModelSubmenu() {
        let modelLabel: String
        if appState.isSwitchingASRModel {
            modelLabel = "Modelo: Trocando…"
        } else if case .downloading(let progress) = appState.qwen3ASRState {
            let pct = LLMDownloadProgressPresentation.percentText(
                snapshot: appState.qwen3DownloadProgress,
                fallbackFraction: progress
            )
            modelLabel = "Modelo: \(appState.selectedASRModel.shortName) · Baixando Qwen3 \(pct)"
        } else {
            modelLabel = "Modelo: \(appState.selectedASRModel.shortName)"
        }

        let parentItem = NSMenuItem(title: modelLabel, action: nil, keyEquivalent: "")
        parentItem.image = NSImage(systemSymbolName: "cpu", accessibilityDescription: nil)

        let submenu = NSMenu(title: "Modelo de transcrição")
        submenu.appearance = NSAppearance(named: .darkAqua)
        submenu.autoenablesItems = false

        let canSwitch = appState.state == .idle && !appState.isSwitchingASRModel

        let parakeetItem = NSMenuItem(
            title: ASRModelOption.parakeetUltra.menuTitle,
            action: #selector(selectParakeetUltraModel),
            keyEquivalent: ""
        )
        parakeetItem.target = self
        parakeetItem.state = appState.selectedASRModel == .parakeetUltra ? .on : .off
        parakeetItem.isEnabled = canSwitch
        submenu.addItem(parakeetItem)

        let qwenTitle: String
        switch appState.qwen3ASRState {
        case .notDownloaded:
            qwenTitle = "\(ASRModelOption.qwen3ASR1_7B.menuTitle) · Baixar \(ASRModelOption.qwen3ASR1_7B.sizeLabel)…"
        case .downloading(let progress):
            let pct = LLMDownloadProgressPresentation.percentText(
                snapshot: appState.qwen3DownloadProgress,
                fallbackFraction: progress
            )
            qwenTitle = "\(ASRModelOption.qwen3ASR1_7B.menuTitle) · Baixando \(pct)"
        case .loading:
            qwenTitle = "\(ASRModelOption.qwen3ASR1_7B.menuTitle) · Carregando…"
        case .downloaded, .ready:
            qwenTitle = ASRModelOption.qwen3ASR1_7B.menuTitle
        case .error:
            qwenTitle = "\(ASRModelOption.qwen3ASR1_7B.menuTitle) · Tentar novamente…"
        }

        let qwenItem = NSMenuItem(
            title: qwenTitle,
            action: #selector(selectQwen3ASRModel),
            keyEquivalent: ""
        )
        qwenItem.target = self
        qwenItem.state = appState.selectedASRModel == .qwen3ASR1_7B ? .on : .off
        if case .downloading = appState.qwen3ASRState {
            qwenItem.isEnabled = false
        } else {
            qwenItem.isEnabled = canSwitch
        }
        submenu.addItem(qwenItem)

        submenu.addItem(.separator())
        let manageItem = NSMenuItem(
            title: "Gerenciar modelos…",
            action: #selector(openGeneralSettings),
            keyEquivalent: ""
        )
        manageItem.target = self
        manageItem.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        submenu.addItem(manageItem)

        parentItem.submenu = submenu
        menu.addItem(parentItem)
    }

    @objc private func selectParakeetUltraModel() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.appState.selectASRModel(.parakeetUltra)
            self.updateButton()
            self.rebuildMenu()
        }
    }

    @objc private func selectQwen3ASRModel() {
        let needsDownload = !appState.qwen3ASRState.isUsableOrDownloaded
        if needsDownload {
            settingsWindowController.show(initialPage: .general)
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.appState.selectASRModel(.qwen3ASR1_7B, downloadIfNeeded: true)
            self.updateButton()
            self.rebuildMenu()
        }
    }

    @objc private func openGeneralSettings() {
        settingsWindowController.show(initialPage: .general)
    }

    @objc private func togglePromptMode() {
        promptModeManager.toggle()
        rebuildMenu()
    }

    @objc private func toggleSelectionLookupMode() {
        appState.toggleSelectionLookupMode()
        rebuildMenu()
    }

    @objc private func toggleRecordingSource() {
        appState.toggleRecordingSource()
        updateButton()
        rebuildMenu()
    }

    @objc private func toggleRecording() {
        appState.toggleRecording()
        updateButton()
        rebuildMenu()
    }

    @objc private func copyTranscription(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        appState.showTransientNotice(
            OverlayNotice(message: "Transcrição copiada para o clipboard.", kind: .info, symbolName: "doc.on.doc.fill"),
            duration: .seconds(2.0)
        )
    }

    @objc private func correctInVocabulary(_ sender: NSMenuItem) {
        if let text = sender.representedObject as? String {
            appState.pendingVocabularyCorrectionDraft = text
        }
        settingsWindowController.show(initialPage: .vocabulary)
    }

    @objc private func dismissRecentError() {
        appState.errorMessage = nil
        appState.dismissTransientNotice()
        updateButton()
        rebuildMenu()
    }

    @objc private func openHistorySettings() {
        settingsWindowController.show(initialPage: .history)
    }

    @objc private func openVocabularySettings() {
        settingsWindowController.show(initialPage: .vocabulary)
    }

    @objc private func openAudioFileWindow() {
        audioFileWindowController.show()
    }

    @objc private func openSettings() {
        settingsWindowController.show(initialPage: .overview)
    }

    @objc private func openPermissionsSettings() {
        settingsWindowController.show(initialPage: .permissions)
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }

    private var statusIconName: String {
        switch appState.state {
        case .idle:
            return appState.isModelReady ? "checkmark.circle.fill" : "hourglass"
        case .preparing:
            return "mic.badge.plus"
        case .recording:
            return "mic.fill"
        case .processing:
            return "waveform"
        }
    }

    @objc private func retryModelLoad() {
        Task { await appState.initialize() }
    }

    private var statusText: String {
        switch appState.state {
        case .idle:
            if appState.modelLoadError != nil { return "Falha ao carregar o modelo" }
            if appState.recordingController.requiresMicrophone && appState.microphoneManager.permissionState != .authorized {
                return microphonePermissionTitle
            }
            return appState.isModelReady ? "Pronto" : "Carregando modelo..."
        case .preparing: return "Preparando \(appState.recordingController.recordingSourceLabel.lowercased())…"
        case .recording: return "Gravando..."
        case .processing: return "Transcrevendo..."
        }
    }

    private var microphonePermissionTitle: String {
        switch appState.microphoneManager.permissionState {
        case .unavailable:
            return "Build sem acesso ao microfone"
        case .notDetermined:
            return "Permissão de microfone pendente"
        case .denied, .restricted:
            return "Microfone necessário"
        case .authorized:
            return "Pronto"
        }
    }
}

@MainActor
private func applyZSpeakChrome(to window: NSWindow) {
    window.appearance = NSAppearance(named: .darkAqua)
    window.backgroundColor = NSColor(
        srgbRed: 0.022,
        green: 0.039,
        blue: 0.061,
        alpha: 1
    )
    window.titlebarAppearsTransparent = true
    window.isOpaque = true
}
