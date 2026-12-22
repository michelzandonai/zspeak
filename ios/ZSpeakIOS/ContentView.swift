import SwiftUI

private enum AppPalette {
    static let background = Color(red: 0x09 / 255.0, green: 0x0D / 255.0, blue: 0x14 / 255.0)
    static let card = Color(red: 0x10 / 255.0, green: 0x17 / 255.0, blue: 0x22 / 255.0)
    static let cardElevated = Color(red: 0x14 / 255.0, green: 0x1D / 255.0, blue: 0x2B / 255.0)
    static let cardBorder = Color.white.opacity(0.08)
    static let subtleBorder = Color.white.opacity(0.06)
}

struct ContentView: View {
    @Environment(CompanionSessionManager.self) private var manager

    @State private var showQRScanner = false
    @State private var manualCodeInput = ""
    @State private var showManualEntry = false
    @State private var showDisconnectConfirmation = false
    @State private var showDeleteModelConfirmation = false
    @State private var showVocabularyManager = false
    @State private var openVocabularyInAddMode = false
    @State private var accountModalTab: CloudAccountModalInitialTab?

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.114"
    }

    private var isRecording: Bool {
        if case .recording = manager.phase { return true }
        return false
    }

    private var isTranscribing: Bool {
        if case .transcribing = manager.phase { return true }
        return false
    }

    private var isStandby: Bool {
        switch manager.phase {
        case .standby, .recording, .transcribing:
            return true
        default:
            return false
        }
    }

    var body: some View {
        @Bindable var bindableManager = manager

        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 16) {
                    headerBar
                    if manager.isActivatedReturnPromptVisible && manager.isBackgroundSessionActive {
                        micReadyReturnBanner
                    }
                    if let installedVersion = manager.recentlyInstalledVersion {
                        otaCompletedBanner(version: installedVersion)
                    }
                    if manager.availableUpdate?.ios != nil {
                        otaUpdateCard
                    }
                    cloudAccountCard
                    engineAndModelCard
                    connectionAndSessionCard
                    if manager.hasPendingRetryAudio {
                        pendingRetryCard
                    }
                    if isRecording && !manager.livePreviewText.isEmpty {
                        livePreviewCard
                    }
                    if !manager.lastTranscriptionText.isEmpty {
                        lastResultCard
                    }
                    vocabularyCard
                    keyboardAndVoiceCard
                    pairingAndSecurityCard
                    setupChecklistCard
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .background(AppPalette.background.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .fullScreenCover(
                isPresented: Binding(
                    get: { manager.isExternalCapturePresented },
                    set: { presented in
                        if !presented {
                            manager.dismissExternalCapture()
                        }
                    }
                )
            ) {
                ActiveRecordingOverlayView(manager: manager)
            }
            .sheet(isPresented: $showVocabularyManager) {
                VocabularyManagerView(
                    store: manager.vocabularyStore,
                    startWithAddSheet: openVocabularyInAddMode
                )
            }
            .sheet(item: $accountModalTab) { tab in
                AccountView(manager: manager, initialTab: tab)
            }
            .onChange(of: bindableManager.shouldPresentVocabularySheet) { _, shouldPresent in
                guard shouldPresent else { return }
                openVocabularyInAddMode = false
                showVocabularyManager = true
                manager.shouldPresentVocabularySheet = false
            }
            .sheet(isPresented: $showQRScanner) {
                QRScannerView { scanned in
                    _ = manager.applyPairingString(scanned)
                }
            }
            .alert("Colar código de pareamento", isPresented: $showManualEntry) {
                TextField("zspeak://pair?url=...", text: $manualCodeInput)
                Button("Conectar") {
                    _ = manager.applyPairingString(manualCodeInput)
                    manualCodeInput = ""
                }
                Button("Cancelar", role: .cancel) {
                    manualCodeInput = ""
                }
            }
            .confirmationDialog(
                "Desconectar este iPhone do Mac?",
                isPresented: $showDisconnectConfirmation,
                titleVisibility: .visible
            ) {
                Button("Desconectar Mac", role: .destructive) {
                    manager.clearPairing()
                }
                Button("Cancelar", role: .cancel) {}
            } message: {
                Text("Você poderá parear novamente quando quiser usando o QR Code do zspeak no Mac.")
            }
            .confirmationDialog(
                "Remover modelo Parakeet Ultra do iPhone?",
                isPresented: $showDeleteModelConfirmation,
                titleVisibility: .visible
            ) {
                Button("Remover modelo", role: .destructive) {
                    Task {
                        await manager.deleteLocalModel()
                    }
                }
                Button("Cancelar", role: .cancel) {}
            } message: {
                Text("Isso libera cerca de 603 MB de armazenamento. Você poderá baixar o modelo novamente quando quiser.")
            }
        }
    }

    // MARK: - Cabeçalho

    private var headerBar: some View {
        HStack(spacing: 12) {
            Image("ZSpeakBrand")
                .resizable()
                .scaledToFit()
                .frame(width: 36, height: 36)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(AppPalette.cardBorder, lineWidth: 1)
                )

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text("zspeak")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.white)

                    Text("v\(appVersion)")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.72))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.08), in: Capsule())

                    if manager.engineMode == .local || manager.pairingConfig != nil {
                        routeChip
                    }
                }

                Text(
                    manager.engineMode == .local
                        ? "Parakeet Ultra 100% local no iPhone"
                        : "Teclado de voz conectado ao seu Mac"
                )
                .font(.caption)
                .foregroundStyle(.white.opacity(0.55))
            }

            Spacer()

            Button {
                Task {
                    await manager.refreshLocalModelState()
                    await manager.refreshConnection()
                    await manager.syncCloudNow(userInitiated: false)
                    await manager.checkForUpdates(force: true)
                }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 34, height: 34)
                    .background(AppPalette.card, in: Circle())
                    .overlay(
                        Circle()
                            .strokeBorder(AppPalette.cardBorder, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Atualizar estado e conexão")
        }
        .padding(.vertical, 4)
    }

    private var routeChip: some View {
        let isLocalEngine = manager.engineMode == .local
        let isTLS = !isLocalEngine && manager.routeBadge == "VPS TLS"
        let icon = isLocalEngine ? "cpu" : (isTLS ? "lock.fill" : "wifi")
        let tint: Color = isLocalEngine ? .green : (isTLS ? .cyan : .white.opacity(0.82))
        let bg: Color = isLocalEngine
            ? Color.green.opacity(0.15)
            : (isTLS ? Color.cyan.opacity(0.14) : Color.white.opacity(0.08))

        return HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 9, weight: .bold))
            Text(manager.routeBadge)
                .font(.caption2.weight(.semibold))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(bg, in: Capsule())
    }

    // MARK: - Conta Multi-Tenant & Nuvem

    private var cloudAccountCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: manager.isCloudAuthenticated ? "person.crop.circle.fill.badge.checkmark" : "icloud.slash.fill")
                    .font(.title3)
                    .foregroundStyle(manager.isCloudAuthenticated ? .green : .orange)

                VStack(alignment: .leading, spacing: 2) {
                    Text(manager.cloudUser?.name ?? "Conta na Nuvem")
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text(manager.cloudUser?.email ?? "Entre para sincronizar vocabulário e histórico entre iPhone e Mac.")
                        .font(.caption)
                        .foregroundStyle(manager.isCloudAuthenticated ? .cyan : .white.opacity(0.62))
                        .lineLimit(2)
                }

                Spacer()

                if manager.isCloudSyncing {
                    ProgressView()
                        .tint(.cyan)
                } else if manager.isCloudAuthenticated {
                    Text("Sincronizada")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.green.opacity(0.16), in: Capsule())
                } else if manager.isCloudSessionExpired {
                    Text("Sessão expirada")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.orange.opacity(0.16), in: Capsule())
                }
            }

            if let error = manager.cloudErrorMessage, !error.isEmpty {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if manager.isCloudAuthenticated {
                HStack(spacing: 10) {
                    Button {
                        Task {
                            await manager.syncCloudNow(userInitiated: true)
                        }
                    } label: {
                        Label(manager.isCloudSyncing ? "Sincronizando..." : "Sincronizar", systemImage: "arrow.triangle.2.circlepath")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(AppPalette.cardElevated, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .strokeBorder(AppPalette.cardBorder, lineWidth: 1)
                            )
                            .foregroundStyle(.cyan)
                    }
                    .buttonStyle(.plain)
                    .disabled(manager.isCloudSyncing)

                    Button {
                        accountModalTab = .manage
                    } label: {
                        Label("Conta", systemImage: "person.text.rectangle")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(Color.blue, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                }
            } else {
                HStack(spacing: 10) {
                    Button {
                        accountModalTab = .login
                    } label: {
                        Label("Entrar", systemImage: "person.badge.key.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(Color.blue, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)

                    Button {
                        accountModalTab = .register
                    } label: {
                        Label("Criar conta", systemImage: "person.badge.plus")
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)
                            .background(AppPalette.cardElevated, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .strokeBorder(AppPalette.cardBorder, lineWidth: 1)
                            )
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .zspeakCard()
    }

    // MARK: - Motor Local & Parakeet Ultra

    private var engineAndModelCard: some View {
        @Bindable var bindableManager = manager

        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Motor de Transcrição")
                    .font(.headline)
                    .foregroundStyle(.white)
                Spacer()
                if manager.localModelDiskBytes > 0 {
                    Text(Self.formattedBytes(manager.localModelDiskBytes))
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.cyan)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.cyan.opacity(0.14), in: Capsule())
                }
            }

            Picker("Motor de Transcrição", selection: $bindableManager.engineMode) {
                ForEach(TranscriptionEngineMode.allCases) { mode in
                    Text(mode.shortLabel).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            if manager.engineMode == .local {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(localModelDotColor)
                            .frame(width: 8, height: 8)
                        Text("Parakeet Ultra (Core ML / ANE)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                        Spacer()
                    }

                    switch manager.localModelStatus {
                    case .notDownloaded:
                        Text("Baixe os pesos uma única vez (~603 MB) para transcrever instantaneamente no iPhone, mesmo sem internet ou Mac.")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.68))
                            .fixedSize(horizontal: false, vertical: true)

                        Button {
                            manager.downloadLocalModel()
                        } label: {
                            Label("Baixar Parakeet Ultra (~603 MB)", systemImage: "arrow.down.circle.fill")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(Color.blue, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)

                    case .downloading(let progress, let detail):
                        VStack(alignment: .leading, spacing: 8) {
                            ProgressView(value: progress, total: 1.0)
                                .tint(.cyan)
                            HStack {
                                Text("\(Int((progress * 100).rounded()))% • \(detail)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.cyan)
                                    .lineLimit(2)
                                Spacer()
                                Button("Cancelar") {
                                    manager.cancelLocalModelDownload()
                                }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.8))
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(12)
                        .background(AppPalette.cardElevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                    case .loading:
                        HStack(spacing: 10) {
                            ProgressView()
                                .tint(.cyan)
                            Text("Carregando Parakeet Ultra no Neural Engine...")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.cyan)
                        }
                        .padding(.vertical, 4)

                    case .ready:
                        Text("Carregado no Apple Neural Engine • pronto para ditar em tempo real.")
                            .font(.caption)
                            .foregroundStyle(.green.opacity(0.9))

                        HStack(spacing: 10) {
                            Button {
                                Task {
                                    await manager.unloadLocalModel()
                                }
                            } label: {
                                Label("Liberar RAM", systemImage: "memorychip")
                                    .font(.caption.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 9)
                                    .background(AppPalette.cardElevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .strokeBorder(AppPalette.cardBorder, lineWidth: 1)
                                    )
                                    .foregroundStyle(.white.opacity(0.9))
                            }
                            .buttonStyle(.plain)

                            Button(role: .destructive) {
                                showDeleteModelConfirmation = true
                            } label: {
                                Label("Remover", systemImage: "trash")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 9)
                                    .background(Color.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .foregroundStyle(.red)
                            }
                            .buttonStyle(.plain)
                        }

                    case .downloadedUnloaded:
                        Text("Salvo no iPhone • recarrega sozinho ao ditar e libera RAM na economia de bateria.")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.72))
                            .fixedSize(horizontal: false, vertical: true)

                        HStack(spacing: 10) {
                            Button {
                                Task {
                                    await manager.loadLocalModelIntoMemory()
                                }
                            } label: {
                                Label("Carregar na RAM", systemImage: "bolt.fill")
                                    .font(.caption.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 9)
                                    .background(Color.blue.opacity(0.24), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .foregroundStyle(.cyan)
                            }
                            .buttonStyle(.plain)

                            Button(role: .destructive) {
                                showDeleteModelConfirmation = true
                            } label: {
                                Label("Remover", systemImage: "trash")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 9)
                                    .background(Color.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .foregroundStyle(.red)
                            }
                            .buttonStyle(.plain)
                        }

                    case .error(let errorMsg):
                        Text(errorMsg)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)

                        Button {
                            manager.downloadLocalModel()
                        } label: {
                            Label("Tentar baixar novamente", systemImage: "arrow.clockwise")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 11)
                                .background(Color.orange, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .foregroundStyle(.black)
                        }
                        .buttonStyle(.plain)
                    }

                    Text("100% offline no Neural Engine • descarrega da RAM automaticamente ao entrar em economia de bateria")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.48))
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("Enquanto você fala, o zspeak envia trechos de áudio para \(manager.pairingConfig?.audioDestination ?? "o servidor pareado"). Ao terminar, envia a gravação completa. Cancelar interrompe novos envios.")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.65))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .zspeakCard()
    }

    private var localModelDotColor: Color {
        switch manager.localModelStatus {
        case .ready: return .green
        case .downloadedUnloaded, .loading, .downloading: return .cyan
        case .notDownloaded: return .orange
        case .error: return .red
        }
    }

    // MARK: - Sessão do Microfone & Ditado

    private var connectionAndSessionCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 10) {
                Circle()
                    .fill(connectionDotColor)
                    .frame(width: 9, height: 9)
                    .shadow(color: connectionDotColor.opacity(0.6), radius: 4)

                VStack(alignment: .leading, spacing: 2) {
                    Text(connectionTitle)
                        .font(.headline)
                        .foregroundStyle(.white)
                    if manager.engineMode == .remote, let config = manager.pairingConfig {
                        Text(config.audioDestination)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.white.opacity(0.45))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else if manager.engineMode == .local {
                        Text("Sem dependência de rede ou MacBook")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.48))
                    }
                }

                Spacer()

                HStack(spacing: 5) {
                    Image(systemName: "cpu")
                        .font(.system(size: 10, weight: .semibold))
                    Text(manager.activeModelDisplayName)
                        .font(.caption2.weight(.semibold))
                }
                .foregroundStyle(manager.canActivateBackgroundSession || manager.isMacReachable ? Color.blue : Color.white.opacity(0.5))
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    ((manager.canActivateBackgroundSession || manager.isMacReachable) ? Color.blue.opacity(0.18) : Color.white.opacity(0.06)),
                    in: Capsule()
                )
            }

            Text(manager.statusMessage)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.72))
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 10) {
                Button {
                    manager.toggleBackgroundSession()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: isStandby ? "waveform.circle.fill" : "bolt.fill")
                            .font(.title3)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(isStandby ? "Microfone pronto para o teclado" : "Ativar microfone para o teclado")
                                .font(.subheadline.weight(.semibold))
                            Text(isStandby
                                 ? standbyBatterySubtitle
                                 : "Você também pode ligar e desligar direto na barra do teclado")
                                .font(.caption)
                                .opacity(0.82)
                        }
                        Spacer()
                        Image(systemName: isStandby ? "checkmark.circle.fill" : "chevron.right")
                            .font(.subheadline.weight(.semibold))
                            .opacity(0.85)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity)
                    .background(
                        isStandby
                            ? Color.green.opacity(0.18)
                            : Color.blue,
                        in: RoundedRectangle(cornerRadius: 13, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .strokeBorder(
                                isStandby ? Color.green.opacity(0.35) : Color.white.opacity(0.14),
                                lineWidth: 1
                            )
                    )
                    .foregroundStyle(isStandby ? Color.green : Color.white)
                }
                .buttonStyle(.plain)
                .disabled(!manager.canActivateBackgroundSession)
                .opacity(manager.canActivateBackgroundSession ? 1 : 0.5)

                Button {
                    manager.toggleManualRecording()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: isRecording ? "stop.circle.fill" : (isTranscribing ? "ellipsis.circle.fill" : "mic.circle.fill"))
                            .font(.title3)
                        Text(dictationTestButtonTitle)
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        if isRecording {
                            if let startedAt = manager.recordingStartedAt {
                                TimelineView(.periodic(from: startedAt, by: 1.0)) { context in
                                    let elapsed = context.date.timeIntervalSince(startedAt)
                                    Text(RecordingTimerFormatter.format(elapsedSeconds: elapsed))
                                        .font(.caption2.weight(.semibold).monospacedDigit())
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(Color.red.opacity(0.24), in: Capsule())
                                }
                            } else {
                                Text("Ao vivo")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Color.red.opacity(0.24), in: Capsule())
                            }
                        }
                    }
                    .padding(13)
                    .frame(maxWidth: .infinity)
                    .background(
                        isRecording ? Color.red.opacity(0.18) : AppPalette.cardElevated,
                        in: RoundedRectangle(cornerRadius: 13, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .strokeBorder(
                                isRecording ? Color.red.opacity(0.35) : AppPalette.cardBorder,
                                lineWidth: 1
                            )
                    )
                    .foregroundStyle(isRecording ? Color.red : Color.white)
                }
                .buttonStyle(.plain)
                .disabled(!manager.canActivateBackgroundSession || isTranscribing)
                .opacity(manager.canActivateBackgroundSession ? 1 : 0.5)
            }
        }
        .zspeakCard()
    }

    private var standbyBatterySubtitle: String {
        if manager.micSleepTimeout == .never {
            return "Microfone sempre ligado em segundo plano até você desligar"
        }
        if manager.sleepOnScreenLock {
            return "Economia ativa: desliga em \(manager.micSleepTimeout.shortLabel) sem uso ou 15s ao travar"
        }
        return "Economia ativa: desliga em \(manager.micSleepTimeout.shortLabel) sem uso"
    }

    private var connectionDotColor: Color {
        if manager.engineMode == .local {
            return manager.localModelStatus.isInstalled ? .green : .orange
        }
        guard manager.pairingConfig != nil else { return .orange }
        return manager.isMacReachable ? .green : .orange
    }

    private var connectionTitle: String {
        if manager.engineMode == .local {
            switch manager.localModelStatus {
            case .ready: return "iPhone pronto (offline)"
            case .downloadedUnloaded: return "Modelo salvo (recarga automática)"
            case .loading: return "Carregando modelo..."
            case .downloading: return "Baixando Parakeet Ultra..."
            case .notDownloaded: return "Modelo ainda não baixado"
            case .error: return "Atenção no modelo local"
            }
        }
        guard manager.pairingConfig != nil else { return "Mac não pareado" }
        return manager.isMacReachable ? "Mac conectado" : "Mac indisponível"
    }

    private var dictationTestButtonTitle: String {
        if isRecording { return "Parar e transcrever agora" }
        if isTranscribing {
            return manager.engineMode == .local ? "Transcrevendo no iPhone..." : "Transcrevendo no Mac..."
        }
        return "Testar ditado aqui no app"
    }

    // MARK: - Vocabulário Customizado

    private var vocabularyCard: some View {
        let previewTerms = manager.vocabularyStore.entries
            .filter(\.isEnabled)
            .prefix(5)
            .map(\.term)
            .joined(separator: " • ")

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Vocabulário Customizado")
                    .font(.headline)
                    .foregroundStyle(.white)
                Spacer()
                Text("\(manager.vocabularyStore.activeCount) ativos")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.cyan)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.cyan.opacity(0.14), in: Capsule())
            }

            if !previewTerms.isEmpty {
                Text(previewTerms)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(2)
            } else {
                Text("Adicione termos técnicos, nomes e variações fonéticas para o Parakeet acertar de primeira.")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.65))
            }

            HStack(spacing: 10) {
                Button {
                    openVocabularyInAddMode = false
                    showVocabularyManager = true
                } label: {
                    Label("Gerenciar vocabulário", systemImage: "text.book.closed.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(AppPalette.cardElevated, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(AppPalette.cardBorder, lineWidth: 1)
                        )
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)

                Button {
                    openVocabularyInAddMode = true
                    showVocabularyManager = true
                } label: {
                    Label("Novo termo", systemImage: "plus")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .background(Color.blue, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
        }
        .zspeakCard()
    }

    // MARK: - Gravação Pendente, Prévia ao Vivo & Última Transcrição

    private var micReadyReturnBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.uturn.backward.circle.fill")
                .font(.title3)
                .foregroundStyle(.green)

            VStack(alignment: .leading, spacing: 2) {
                Text("Microfone ativo — volte ao app anterior")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Text("Toque na seta no canto superior esquerdo para voltar ao campo e ditar direto do teclado.")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.78))
            }

            Spacer()

            Button {
                manager.dismissActivatedReturnPrompt()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white.opacity(0.70))
                    .frame(width: 26, height: 26)
                    .background(Color.white.opacity(0.10), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Fechar aviso de retorno")
        }
        .zspeakCard(background: Color.green.opacity(0.18))
    }

    private func otaCompletedBanner(version: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.seal.fill")
                .font(.title3)
                .foregroundStyle(.green)

            VStack(alignment: .leading, spacing: 2) {
                Text("zspeak v\(version) instalado com sucesso!")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Text("Atualização concluída e microfone pronto.")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.75))
            }

            Spacer()

            Button {
                manager.dismissRecentlyInstalledBanner()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white.opacity(0.70))
                    .frame(width: 26, height: 26)
                    .background(Color.white.opacity(0.10), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Fechar aviso")
        }
        .zspeakCard(background: Color.green.opacity(0.16))
    }

    private var otaUpdateCard: some View {
        let update = manager.availableUpdate
        let ios = update?.ios
        let version = ios?.version ?? update?.version ?? ""

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.cyan)
                Text("Nova versão v\(version) disponível")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Spacer()
            }

            if let notes = update?.notes, !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(notes)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.76))
                    .fixedSize(horizontal: false, vertical: true)
            }

            switch manager.otaInstallStage {
            case .requestingPrompt(let ver):
                HStack(spacing: 10) {
                    ProgressView()
                        .tint(.cyan)
                    Text("Aguardando confirmação em Instalar (v\(ver))...")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.cyan)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Cancelar") {
                        manager.cancelPendingOTAInstall()
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.75))
                    .buttonStyle(.plain)
                }
                .padding(.vertical, 4)

            case .installing(let ver, let progress, let elapsed, let statusText):
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: progress, total: 1.0)
                        .tint(.cyan)
                    HStack {
                        Text("v\(ver) • \(Int(progress * 100))% • \(elapsed)s")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.cyan)
                        Spacer()
                        Button("Cancelar") {
                            manager.cancelPendingOTAInstall()
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.72))
                        .buttonStyle(.plain)
                    }
                    Text(statusText)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.84))
                        .fixedSize(horizontal: false, vertical: true)
                }

            case .stalled(let ver):
                VStack(alignment: .leading, spacing: 8) {
                    Text("A instalação da v\(ver) não concluiu automaticamente.")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.orange)
                    HStack(spacing: 10) {
                        Button {
                            manager.installAvailableUpdate()
                        } label: {
                            Label("Tentar novamente", systemImage: "arrow.clockwise")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(Color.blue, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)

                        Button {
                            manager.openAvailableUpdatePage()
                        } label: {
                            Text("Abrir no Safari")
                                .font(.subheadline.weight(.medium))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .background(AppPalette.cardElevated, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                                        .strokeBorder(AppPalette.cardBorder, lineWidth: 1)
                                )
                                .foregroundStyle(.white.opacity(0.88))
                        }
                        .buttonStyle(.plain)
                    }
                }

            case .idle:
                HStack(spacing: 10) {
                    Button {
                        manager.installAvailableUpdate()
                    } label: {
                        Label("Atualizar para v\(version)", systemImage: "arrow.down.app.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(Color.blue, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)

                    Button {
                        manager.openAvailableUpdatePage()
                    } label: {
                        Text("Safari")
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(AppPalette.cardElevated, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .strokeBorder(AppPalette.cardBorder, lineWidth: 1)
                            )
                            .foregroundStyle(.white.opacity(0.88))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .zspeakCard(background: Color.blue.opacity(0.14))
    }

    private var pendingRetryCard: some View {
        let secs = max(1, Int(manager.pendingRetryDurationSeconds.rounded()))
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
                Text("Áudio salvo (\(secs)s)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Spacer()
            }

            if let error = manager.pendingRetryError, !error.isEmpty {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.72))
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Button {
                    manager.retryPendingTranscription()
                } label: {
                    Label(isTranscribing ? "Processando..." : "Transcrever novamente", systemImage: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Color.orange, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .foregroundStyle(.black)
                }
                .buttonStyle(.plain)
                .disabled(isTranscribing)

                Button {
                    manager.discardPendingRetry()
                } label: {
                    Text("Descartar")
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(AppPalette.cardElevated, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(AppPalette.cardBorder, lineWidth: 1)
                        )
                        .foregroundStyle(.white.opacity(0.85))
                }
                .buttonStyle(.plain)
                .disabled(isTranscribing)
            }
        }
        .zspeakCard(background: Color.orange.opacity(0.12))
    }

    private var livePreviewCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(.red)
                    .frame(width: 7, height: 7)
                Text("Prévia ao vivo")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.75))
                Spacer()
            }
            Text(manager.livePreviewText)
                .font(.callout)
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
        }
        .zspeakCard(background: AppPalette.cardElevated)
    }

    private var lastResultCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Última transcrição", systemImage: "text.quote")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.65))
                Spacer()
                if let ms = manager.lastProcessingMs {
                    Text("\(ms) ms")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.green)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.green.opacity(0.16), in: Capsule())
                }
            }

            Text(manager.lastTranscriptionText)
                .font(.body)
                .foregroundStyle(.white)
                .textSelection(.enabled)
        }
        .zspeakCard()
    }

    // MARK: - Teclado e Voz

    private var keyboardAndVoiceCard: some View {
        @Bindable var bindableManager = manager

        return VStack(alignment: .leading, spacing: 14) {
            Text("Teclado e Voz")
                .font(.headline)
                .foregroundStyle(.white)

            Toggle(isOn: $bindableManager.autoRecordOnOpen) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Abrir microfone automaticamente")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                    Text("Desligado (padrão): grava apenas quando você tocar em Falar e pausa áudio externo durante o ditado. Ligado: começa a gravar assim que o teclado abre.")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.58))
                }
            }
            .tint(.blue)

            Divider()
                .overlay(AppPalette.subtleBorder)

            Toggle(isOn: $bindableManager.localLivePreviewEnabled) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Prévia ao vivo durante a fala")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                    Text("Mostra o texto em tempo real enquanto você fala (mesma janela incremental do Mac).")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.58))
                }
            }
            .tint(.blue)

            Divider()
                .overlay(AppPalette.subtleBorder)

            Toggle(isOn: $bindableManager.hapticEnabled) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Vibração tátil nas teclas")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                    Text("Resposta tátil ao digitar no QWERTY, iniciar e concluir ditados.")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.58))
                }
            }
            .tint(.blue)

            Divider()
                .overlay(AppPalette.subtleBorder)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 12) {
                    Text("Desligar microfone sem uso")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                    Spacer()
                    Picker("Desligar microfone sem uso", selection: $bindableManager.micSleepTimeout) {
                        ForEach(MicSleepTimeoutOption.allCases) { option in
                            Text(option.shortLabel).tag(option)
                        }
                    }
                    .pickerStyle(.menu)
                    .tint(.cyan)
                }
                Text("Encerra o microfone automaticamente após esse tempo sem ditar. Em \"Nunca\", fica ligado até você desligar manualmente.")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.58))
            }

            Divider()
                .overlay(AppPalette.subtleBorder)

            Toggle(isOn: $bindableManager.sleepOnScreenLock) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Desligar ao bloquear a tela")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                    Text("Opcional: desliga o microfone 15s após travar o iPhone (ignorado quando o tempo acima for \"Nunca\").")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.58))
                }
            }
            .disabled(manager.micSleepTimeout == .never)
            .opacity(manager.micSleepTimeout == .never ? 0.5 : 1)
            .tint(.blue)
        }
        .zspeakCard()
    }

    // MARK: - Pareamento & Atualizações OTA

    private var pairingAndSecurityCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Pareamento & Atualizações")
                    .font(.headline)
                    .foregroundStyle(.white)
                Spacer()
                if manager.pairingConfig != nil {
                    Text(manager.isMacReachable ? "Conectado" : "Salvo")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(manager.isMacReachable ? .green : .white.opacity(0.7))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.08), in: Capsule())
                }
            }

            if manager.engineMode == .local {
                Text("No modo local, o áudio fica no iPhone. O pareamento é opcional para receber avisos de atualização.")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.60))
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text("No modo remoto, o servidor recebe trechos de áudio durante o ditado e a gravação completa ao terminar. Confira o destino antes de falar.")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
            if let config = manager.pairingConfig {
                Label(config.audioDestination, systemImage: "network")
                    .font(.caption.monospaced())
                    .foregroundStyle(.cyan)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Button {
                    showQRScanner = true
                } label: {
                    Label("Escanear QR Code", systemImage: "qrcode.viewfinder")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(Color.blue, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)

                Button {
                    if let clip = UIPasteboard.general.string,
                       manager.applyPairingString(clip) {
                        return
                    }
                    showManualEntry = true
                } label: {
                    Label("Colar código", systemImage: "doc.on.clipboard")
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(AppPalette.cardElevated, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(AppPalette.cardBorder, lineWidth: 1)
                        )
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }

            if manager.pairingConfig != nil {
                Button {
                    manager.copyPairingCodeToPasteboard()
                } label: {
                    Label("Copiar pareamento para o Teclado", systemImage: "keyboard")
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(AppPalette.cardElevated, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(AppPalette.cardBorder, lineWidth: 1)
                        )
                        .foregroundStyle(.white.opacity(0.92))
                }
                .buttonStyle(.plain)
            }

            #if targetEnvironment(simulator)
            Button {
                manager.pairWithLocalSimulatorMac()
            } label: {
                Label("Conectar ao Mac local (127.0.0.1)", systemImage: "laptopcomputer")
                    .font(.subheadline.weight(.medium))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(AppPalette.cardElevated, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(AppPalette.cardBorder, lineWidth: 1)
                    )
                    .foregroundStyle(.white.opacity(0.88))
            }
            .buttonStyle(.plain)
            #endif

            HStack(spacing: 8) {
                Image(systemName: "lock.shield.fill")
                    .font(.caption)
                    .foregroundStyle(.cyan)
                Text(manager.engineMode == .local
                     ? "Modo local: 100% no iPhone • zero envio de áudio à rede"
                     : "Cancelar interrompe novos envios. Os trechos anteriores já foram enviados.")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.white.opacity(0.68))
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.cyan.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.cyan.opacity(0.18), lineWidth: 1)
            )

            if manager.pairingConfig != nil {
                HStack {
                    Spacer()
                    Button(role: .destructive) {
                        showDisconnectConfirmation = true
                    } label: {
                        Label("Desconectar Mac", systemImage: "link.badge.plus")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.red.opacity(0.86))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.top, 2)
            }
        }
        .zspeakCard()
    }

    // MARK: - Como ativar

    private var setupChecklistCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Como ativar em qualquer app")
                .font(.headline)
                .foregroundStyle(.white)

            checklistRow(
                step: "1",
                text: "Ajustes → Geral → Teclado → Teclados → Adicionar Novo Teclado → zspeak."
            )
            checklistRow(
                step: "2",
                text: "Toque em zspeak e ative \"Permitir Acesso Total\" para o teclado conversar com o app local."
            )
            checklistRow(
                step: "3",
                text: "Baixe o Parakeet Ultra acima e ative o microfone para ditar 100% offline em qualquer app."
            )
        }
        .zspeakCard()
    }

    private func checklistRow(step: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(step)
                .font(.caption2.weight(.bold).monospacedDigit())
                .foregroundStyle(.white.opacity(0.88))
                .frame(width: 20, height: 20)
                .background(Color.white.opacity(0.10), in: Circle())

            Text(text)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.68))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private static func formattedBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

private struct ActiveRecordingOverlayView: View {
    let manager: CompanionSessionManager

    private var isRecording: Bool {
        if case .recording = manager.phase { return true }
        return false
    }

    private var isTranscribing: Bool {
        if case .transcribing = manager.phase { return true }
        return false
    }

    private var errorText: String? {
        if case .error(let msg) = manager.phase { return msg }
        return nil
    }

    var body: some View {
        ZStack {
            AppPalette.background.ignoresSafeArea()

            VStack(spacing: 24) {
                HStack {
                    Label("zspeak voz", systemImage: "waveform")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.76))
                    Spacer()
                    Button {
                        if isRecording {
                            manager.cancelActiveRecording()
                        } else {
                            manager.dismissExternalCapture()
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.white.opacity(0.8))
                            .frame(width: 34, height: 34)
                            .background(Color.white.opacity(0.10), in: Circle())
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                if isRecording {
                    let level = CGFloat(max(0.08, min(1.0, manager.liveAudioLevel)))
                    ZStack {
                        Circle()
                            .fill(Color.red.opacity(0.16))
                            .frame(width: 112 + level * 54, height: 112 + level * 54)
                            .animation(.easeOut(duration: 0.08), value: level)

                        Circle()
                            .fill(Color.red)
                            .frame(width: 82, height: 82)
                            .shadow(color: .red.opacity(0.45), radius: 14)

                        Image(systemName: "mic.fill")
                            .font(.system(size: 32, weight: .semibold))
                            .foregroundStyle(.white)
                    }

                    Text("Ouvindo...")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.white)

                    if let startedAt = manager.recordingStartedAt {
                        TimelineView(.periodic(from: startedAt, by: 1.0)) { context in
                            let elapsed = context.date.timeIntervalSince(startedAt)
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(Color.red)
                                    .frame(width: 7, height: 7)
                                Text(RecordingTimerFormatter.format(elapsedSeconds: elapsed))
                                    .font(.subheadline.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.92))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(Color.red.opacity(0.18), in: Capsule())
                        }
                    }

                    if !manager.livePreviewText.isEmpty {
                        Text(manager.livePreviewText)
                            .font(.body)
                            .foregroundStyle(.white.opacity(0.92))
                            .multilineTextAlignment(.center)
                            .padding(14)
                            .frame(maxWidth: .infinity)
                            .background(AppPalette.cardElevated, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    } else {
                        Text("Fale agora — toque em Parar ao concluir. Nas próximas vezes, o ditado fica direto no teclado.")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.60))
                            .multilineTextAlignment(.center)
                    }
                } else if isTranscribing {
                    ProgressView()
                        .controlSize(.large)
                        .tint(.cyan)
                    Text(manager.engineMode == .local ? "Transcrevendo no iPhone..." : "Transcrevendo no Mac...")
                        .font(.headline)
                        .foregroundStyle(.white)
                } else if let completed = manager.externalCaptureCompletedText {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 56))
                        .foregroundStyle(.green)

                    Text("Pronto para inserir")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.white)

                    Text(completed)
                        .font(.body)
                        .foregroundStyle(.white.opacity(0.92))
                        .multilineTextAlignment(.center)
                        .padding(14)
                        .frame(maxWidth: .infinity)
                        .background(AppPalette.cardElevated, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                    Text("Toque na seta no canto superior esquerdo para voltar ao app anterior e inserir automaticamente.")
                        .font(.caption)
                        .foregroundStyle(.cyan)
                        .multilineTextAlignment(.center)
                } else if let error = errorText {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 46))
                        .foregroundStyle(.orange)
                    Text(error)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.85))
                        .multilineTextAlignment(.center)
                } else {
                    ProgressView()
                        .tint(.white)
                    Text("Preparando microfone...")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.7))
                }

                Spacer()

                VStack(spacing: 10) {
                    if isRecording {
                        Button {
                            manager.toggleManualRecording()
                        } label: {
                            Label("Parar e transcrever", systemImage: "stop.fill")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 15)
                                .background(Color.red, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)

                        Button {
                            manager.cancelActiveRecording()
                        } label: {
                            Text("Cancelar")
                                .font(.subheadline.weight(.medium))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(AppPalette.cardElevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .foregroundStyle(.white.opacity(0.82))
                        }
                        .buttonStyle(.plain)
                    } else if manager.hasPendingRetryAudio && !isTranscribing {
                        Button {
                            manager.retryPendingTranscription()
                        } label: {
                            Label("Transcrever novamente", systemImage: "arrow.clockwise")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 15)
                                .background(Color.orange, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .foregroundStyle(.black)
                        }
                        .buttonStyle(.plain)
                    } else if !isTranscribing {
                        Button {
                            manager.dismissExternalCapture()
                        } label: {
                            Text("Fechar")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 13)
                                .background(AppPalette.cardElevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(20)
        }
    }
}

private extension View {
    func zspeakCard(background: Color = AppPalette.card) -> some View {
        padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                background,
                in: RoundedRectangle(cornerRadius: 18, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(AppPalette.cardBorder, lineWidth: 1)
            )
    }
}
