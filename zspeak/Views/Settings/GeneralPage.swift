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
    @Environment(TranscriptionStore.self) private var store: TranscriptionStore?

    @AppStorage(TextInserter.pasteModeKey) private var pasteModeRaw: String = PasteMode.instant.rawValue
    @AppStorage(TextInserter.keepTranscriptionInClipboardKey) private var keepTranscriptionInClipboard: Bool = false
    @AppStorage("playRecordingSounds") private var playRecordingSounds: Bool = false
    @AppStorage("showOverlayLatency") private var showOverlayLatency: Bool = false
    // Mesma chave/default de TrayLivePreview.isEnabled (ausente = ligado).
    @AppStorage(TrayLivePreview.enabledDefaultsKey) private var trayModeEnabled: Bool = true
    @AppStorage(TranscriptionStoreRetention.limitKey) private var historyRetentionLimit: Int = TranscriptionStoreRetention.defaultLimit
    @AppStorage(TranscriptionStoreRetention.audioLimitKey) private var historyAudioRetentionLimit: Int = TranscriptionStoreRetention.defaultAudioLimit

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

            Section {
                Picker(selection: $historyRetentionLimit) {
                    ForEach(TranscriptionStoreRetention.options, id: \.self) { limit in
                        Text(TranscriptionStoreRetention.label(for: limit)).tag(limit)
                    }
                } label: {
                    ZSRowLabel("Histórico de texto", systemImage: "text.bubble.fill", color: .cyan, subtitle: "Registros leves salvos em history.json")
                }
                .onChange(of: historyRetentionLimit) { _, _ in
                    store?.applyRetentionLimit()
                }

                Picker(selection: $historyAudioRetentionLimit) {
                    ForEach(TranscriptionStoreRetention.audioOptions, id: \.self) { limit in
                        Text(TranscriptionStoreRetention.audioLabel(for: limit)).tag(limit)
                    }
                } label: {
                    ZSRowLabel("Áudios WAV salvos", systemImage: "waveform.circle.fill", color: .purple, subtitle: "Rotação independente do histórico de texto")
                }
                .onChange(of: historyAudioRetentionLimit) { _, _ in
                    store?.applyRetentionLimit()
                }
            } header: {
                Text("Retenção e armazenamento")
            } footer: {
                Text("Os textos permanecem buscáveis mesmo depois que os WAVs antigos são rotacionados para economizar espaço em disco.")
            }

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
        .navigationSubtitle("Inicialização, inserção de texto e feedback")
    }
}
