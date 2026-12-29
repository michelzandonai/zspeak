import SwiftUI
import AppKit
import LaunchAtLogin

/// Modo de inserção de texto após transcrição.
enum PasteMode: String, CaseIterable, Identifiable {
    case instant    // cola automático no app ativo (requer Accessibility)
    case clipboard  // só copia para o clipboard, usuário decide onde colar

    var id: String { rawValue }

    var label: String {
        switch self {
        case .instant: return "Colar automaticamente"
        case .clipboard: return "Apenas copiar para o clipboard"
        }
    }
}

/// Página Geral — toggles amplos que afetam o app inteiro.
struct GeneralPage: View {
    @Environment(AppState.self) private var appState: AppState?
    @Environment(TranscriptionStore.self) private var store: TranscriptionStore?

    @AppStorage(TextInserter.pasteModeKey) private var pasteModeRaw: String = PasteMode.instant.rawValue
    @AppStorage(TextInserter.keepTranscriptionInClipboardKey) private var keepTranscriptionInClipboard: Bool = false
    @AppStorage("playRecordingSounds") private var playRecordingSounds: Bool = false
    @AppStorage("showOverlayLatency") private var showOverlayLatency: Bool = false
    // Mesma chave/default de TrayLivePreview.isEnabled (ausente = ligado).
    @AppStorage(TrayLivePreview.enabledDefaultsKey) private var trayModeEnabled: Bool = true
    @State private var confirmRemoveQwen3 = false

    private var pasteMode: Binding<PasteMode> {
        Binding(
            get: { PasteMode(rawValue: pasteModeRaw) ?? .instant },
            set: { pasteModeRaw = $0.rawValue }
        )
    }

    var body: some View {
        Form {
            Section {
                LaunchAtLogin.Toggle {
                    ZSRowLabel("Iniciar com o sistema", systemImage: "power", color: .green)
                }
            } footer: {
                Text("Abre o zspeak automaticamente quando você faz login no macOS.")
            }

            if let appState {
                asrModelSection(appState: appState)
            }

            Section {
                Picker(selection: pasteMode) {
                    ForEach(PasteMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                } label: {
                    ZSRowLabel("Após a transcrição", systemImage: "doc.on.clipboard.fill", color: .blue)
                }

                Toggle(isOn: $keepTranscriptionInClipboard) {
                    ZSRowLabel(
                        "Sempre manter transcrição no clipboard",
                        systemImage: "clipboard.fill",
                        color: .teal,
                        subtitle: "Não restaura o clipboard anterior após colar"
                    )
                }
            } header: {
                Text("Inserção de texto")
            } footer: {
                Text("\"Colar automaticamente\" simula ⌘+V no app ativo (precisa de Acessibilidade). Se o campo focado não for editável ou a opção acima estiver ligada, o texto permanece no clipboard para ⌘V manual.")
            }

            HistoryRetentionSection(store: store, inGeneral: true)

            Section {
                Toggle(isOn: $trayModeEnabled) {
                    ZSRowLabel(
                        "Modo tray",
                        systemImage: "menubar.dock.rectangle",
                        color: .indigo,
                        subtitle: "Transcrição ao vivo abaixo da barra de menu"
                    )
                }
            } header: {
                Text("Durante a gravação")
            } footer: {
                Text("Ligado: o texto aparece num painel discreto sob a barra de menu, com indicador de estado no item do tray. Desligado: volta o overlay flutuante com a animação de voz.")
            }

            Section {
                Toggle(isOn: $playRecordingSounds) {
                    ZSRowLabel("Som ao gravar", systemImage: "speaker.wave.2.fill", color: .pink, subtitle: "Bip no início e no fim da gravação")
                }
            } footer: {
                Text("Usa o bip padrão do sistema como feedback sonoro — útil quando o overlay está fora da visão.")
            }

            Section {
                Toggle(isOn: $showOverlayLatency) {
                    ZSRowLabel("Mostrar latência no overlay", systemImage: "gauge.with.needle", color: .orange, subtitle: "Tempo entre hotkey e primeiro sample")
                }
            } footer: {
                Text("Útil para debug de performance da captura.")
            }
        }
        .formStyle(.grouped)
        .zsAppSurface()
        .navigationTitle("Geral")
        .navigationSubtitle("Inicialização, modelo ASR, inserção de texto e feedback")
        .task {
            await appState?.refreshASRModelMetadata()
        }
        .alert("Remover Qwen3-ASR 1.7B do disco?", isPresented: $confirmRemoveQwen3) {
            Button("Cancelar", role: .cancel) {}
            Button("Remover", role: .destructive) {
                Task { await appState?.removeQwen3ASRModel() }
            }
        } message: {
            Text("Os arquivos locais do Qwen3-ASR 1.7B serão apagados e o modelo ativo voltará para Parakeet Ultra.")
        }
    }

    @ViewBuilder
    private func asrModelSection(appState: AppState) -> some View {
        let isBusy = appState.state != .idle || appState.isSwitchingASRModel

        Section {
            // Parakeet Ultra
            HStack(spacing: 10) {
                Button {
                    Task { await appState.selectASRModel(.parakeetUltra) }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: appState.selectedASRModel == .parakeetUltra ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(appState.selectedASRModel == .parakeetUltra ? ZSDesign.successAccent : ZSDesign.textSecondary)
                            .frame(width: 20)
                        ZSRowLabel(
                            ASRModelOption.parakeetUltra.displayName,
                            systemImage: "bolt.fill",
                            color: .blue,
                            subtitle: ASRModelOption.parakeetUltra.subtitle
                        )
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isBusy)

                Spacer(minLength: 8)

                if appState.selectedASRModel == .parakeetUltra {
                    ZSStatusChip(text: "Ativo", tone: .success)
                } else {
                    Button("Usar") {
                        Task { await appState.selectASRModel(.parakeetUltra) }
                    }
                    .controlSize(.small)
                    .disabled(isBusy)
                }
            }

            // Qwen3-ASR 1.7B
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Button {
                        if appState.qwen3ASRState.isUsableOrDownloaded {
                            Task { await appState.selectASRModel(.qwen3ASR1_7B) }
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: appState.selectedASRModel == .qwen3ASR1_7B ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(appState.selectedASRModel == .qwen3ASR1_7B ? ZSDesign.successAccent : ZSDesign.textSecondary)
                                .frame(width: 20)
                            ZSRowLabel(
                                ASRModelOption.qwen3ASR1_7B.displayName,
                                systemImage: "cpu.fill",
                                color: .purple,
                                subtitle: qwen3Subtitle(appState: appState)
                            )
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isBusy || !appState.qwen3ASRState.isUsableOrDownloaded)

                    Spacer(minLength: 8)

                    qwen3ActionControls(appState: appState, isBusy: isBusy)
                }

                if case .downloading(let progress) = appState.qwen3ASRState {
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: appState.qwen3DownloadProgress?.fraction ?? progress)
                            .progressViewStyle(.linear)
                        HStack {
                            Text(
                                LLMDownloadProgressPresentation.statusText(
                                    snapshot: appState.qwen3DownloadProgress,
                                    fallbackFraction: progress
                                )
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            Spacer()
                            if let remaining = LLMDownloadProgressPresentation.remainingText(
                                snapshot: appState.qwen3DownloadProgress
                            ) {
                                Text(remaining)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.leading, 30)
                } else if case .error(let message) = appState.qwen3ASRState {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(ZSDesign.warningAccent)
                        .padding(.leading, 30)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } header: {
            Text("Modelo de transcrição")
        } footer: {
            Text("Alterne a qualquer momento aqui ou pelo menu da barra superior. Parakeet Ultra prioriza velocidade (~55 ms); Qwen3-ASR 1.7B prioriza precisão em PT-BR com termos técnicos e usa seu Vocabulário direto no contexto do modelo.")
        }
    }

    private func qwen3Subtitle(appState: AppState) -> String {
        if let bytes = appState.qwen3ModelSizeOnDisk {
            let formatted = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            return "Alta precisão PT-BR + código · vocabulário por contexto · \(formatted) em disco"
        }
        return ASRModelOption.qwen3ASR1_7B.subtitle
    }

    @ViewBuilder
    private func qwen3ActionControls(appState: AppState, isBusy: Bool) -> some View {
        switch appState.qwen3ASRState {
        case .notDownloaded:
            Button("Baixar") {
                Task { await appState.downloadQwen3ASRModel(activateAfterDownload: true) }
            }
            .controlSize(.small)
            .disabled(isBusy)

        case .downloading:
            Button("Cancelar") {
                Task { await appState.cancelQwen3ASRDownload() }
            }
            .controlSize(.small)

        case .loading:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Carregando…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

        case .downloaded, .ready:
            HStack(spacing: 6) {
                if appState.selectedASRModel == .qwen3ASR1_7B {
                    ZSStatusChip(text: "Ativo", tone: .success)
                } else {
                    Button("Usar") {
                        Task { await appState.selectASRModel(.qwen3ASR1_7B) }
                    }
                    .controlSize(.small)
                    .disabled(isBusy)
                }

                Button(role: .destructive) {
                    confirmRemoveQwen3 = true
                } label: {
                    Image(systemName: "trash")
                }
                .controlSize(.small)
                .disabled(isBusy)
                .help("Remover Qwen3-ASR 1.7B do disco")
                .accessibilityLabel("Remover Qwen3-ASR 1.7B do disco")
            }

        case .error:
            HStack(spacing: 6) {
                Button("Tentar novamente") {
                    Task { await appState.downloadQwen3ASRModel(activateAfterDownload: true) }
                }
                .controlSize(.small)
                .disabled(isBusy)

                if appState.qwen3ModelSizeOnDisk != nil {
                    Button(role: .destructive) {
                        confirmRemoveQwen3 = true
                    } label: {
                        Image(systemName: "trash")
                    }
                    .controlSize(.small)
                    .disabled(isBusy)
                    .help("Remover cache corrompido do Qwen3-ASR 1.7B")
                    .accessibilityLabel("Remover cache do Qwen3-ASR 1.7B")
                }
            }
        }
    }
}
