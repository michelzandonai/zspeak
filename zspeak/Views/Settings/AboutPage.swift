import SwiftUI
import AppKit

/// Página "Sobre" — identidade do app centrada no topo e informações em
/// sections agrupadas, no padrão dos Ajustes do Sistema.
struct AboutPage: View {
    @Environment(AppState.self) private var appState: AppState?

    private var activeASRModel: ASRModelOption {
        appState?.selectedASRModel ?? .parakeetUltra
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }

    private var buildNumber: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
    }

    /// True quando o processo atual tem um ícone próprio declarado no bundle.
    private var bundleHasIcon: Bool {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleIconFile") != nil
            || Bundle.main.object(forInfoDictionaryKey: "CFBundleIconName") != nil
    }

    var body: some View {
        Form {
            Section {
                VStack(spacing: 10) {
                    // Ícone real do bundle; squircle como fallback quando o
                    // processo não roda de um .app com ícone (ex.: testes).
                    if bundleHasIcon {
                        Image(nsImage: NSApplication.shared.applicationIconImage)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 72, height: 72)
                    } else {
                        ZSSettingsIcon(systemImage: "waveform.badge.mic", color: .blue, size: 64)
                    }

                    VStack(spacing: 2) {
                        Text("zspeak")
                            .font(.title.weight(.bold))
                        Text("Transcrição local para devs")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 8) {
                        Text("Versão \(appVersion) (\(buildNumber))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ZSStatusChip(text: "Transcrição no Mac", tone: .success, systemImage: "desktopcomputer")
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }

            Section("Tecnologia") {
                LabeledContent("Modelo ASR", value: activeASRModel.displayName)
                LabeledContent("Motor", value: activeASRModel.engineLabel)
                LabeledContent("Processamento", value: "No dispositivo")
            }

            Section("Plataforma") {
                LabeledContent("Sistema", value: "macOS 14+")
                LabeledContent("Arquitetura", value: "Apple Silicon")
            }

            Section("Privacidade") {
                Text("O Mac processa a fala. Com uma conta conectada, o histórico de textos, o vocabulário, os prompts e algumas preferências são sincronizados com a nuvem. Os áudios ficam fora dessa sincronização.")
                    .fixedSize(horizontal: false, vertical: true)
                Text("No ditado remoto, o celular envia o áudio ao Mac pela conexão configurada em Dispositivos e recebe o texto de volta.")
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section {
                HStack {
                    Label("Repositório", systemImage: "chevron.left.forwardslash.chevron.right")
                    Spacer()
                    Button("Abrir no GitHub") {
                        if let url = URL(string: "https://github.com/michelzandonai/zspeak") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .controlSize(.small)
                }
            } header: {
                Text("Links")
            }
        }
        .formStyle(.grouped)
        .zsAppSurface()
        .navigationTitle("Sobre")
    }
}
