import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

/// Página "Dispositivos" — configura o servidor local/Tailscale/VPS, lista os aparelhos
/// conectados (Android e iPhone) e gera o QR Code de pareamento instantâneo.
struct RemotePage: View {
    @Environment(RemoteBridgeServer.self) private var server

    @State private var selectedEndpointID: String = ""
    @State private var portInput: String = ""
    @State private var externalURLInput: String = ""
    @State private var revealToken = false
    @State private var copiedFeedback: String?

    private var endpoints: [RemoteEndpointOption] {
        server.availableEndpoints()
    }

    private var selectedEndpoint: RemoteEndpointOption? {
        endpoints.first(where: { $0.id == selectedEndpointID }) ?? endpoints.first
    }

    private var pairingURL: String {
        let base = selectedEndpoint?.baseURL ?? "http://127.0.0.1:\(server.activePort)"
        return server.pairingURL(baseURL: base, masked: false)
    }

    /// URL de pareamento exibida na UI, mascarando o token quando `revealToken == false`.
    private var displayedPairingURL: String {
        let base = selectedEndpoint?.baseURL ?? "http://127.0.0.1:\(server.activePort)"
        return server.pairingURL(baseURL: base, masked: !revealToken)
    }

    private var hasOnlineDevice: Bool {
        server.isCompanionConnected || server.connectedDevices.contains(where: \.isOnline)
    }

    private var statusBannerTone: ZSTone {
        guard server.isEnabled else { return .neutral }
        if server.lastError != nil { return .danger }
        if !server.isRunning { return .warning }
        return hasOnlineDevice ? .success : .info
    }

    private var statusTitle: String {
        if !server.isEnabled { return "Servidor remoto desligado" }
        if server.lastError != nil { return "Falha ao iniciar servidor remoto" }
        if !server.isRunning { return "Iniciando servidor remoto..." }
        if let active = server.connectedDevices.first(where: \.isOnline) {
            return "\(active.name) conectado"
        }
        return server.isCompanionConnected
            ? "Celular conectado e pronto"
            : "Aguardando dispositivo móvel"
    }

    private var statusSubtitle: String {
        if !server.isEnabled {
            return "Ative para receber ditados do Android ou iPhone usando o Parakeet Ultra deste Mac."
        }
        if let error = server.lastError {
            return error
        }
        if hasOnlineDevice {
            let count = server.connectedDevices.filter(\.isOnline).count
            return "\(max(1, count)) dispositivo(s) ativo(s) recentemente. As transcrições móveis são separadas no Histórico."
        }
        if server.bindScope == .loopbackOnly {
            return "Modo isolado ativo (127.0.0.1:\(server.activePort)). Aceita apenas túnel VPS ou conexões locais deste Mac."
        }
        return "Escaneie ou cole o código no app zspeak do Android ou iPhone para parear via VPS, Tailscale ou Wi-Fi."
    }

    private var statusChipText: String {
        if !server.isEnabled { return "Desligado" }
        if !server.isRunning { return "Parado" }
        let onlineCount = server.connectedDevices.filter(\.isOnline).count
        if onlineCount > 0 { return "\(onlineCount) online" }
        let scopeTag = server.bindScope == .loopbackOnly ? "127.0.0.1" : "Online"
        return server.isCompanionConnected ? "Sessão ativa" : "\(scopeTag) :\(server.activePort)"
    }

    var body: some View {
        @Bindable var bindableServer = server

        Form {
            Section {
                ZSStatusBanner(
                    title: statusTitle,
                    subtitle: statusSubtitle,
                    systemImage: hasOnlineDevice ? "iphone.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right",
                    tone: statusBannerTone,
                    chipText: statusChipText
                )
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }

            Section {
                if server.connectedDevices.isEmpty {
                    Text("Nenhum celular conectado ainda. Após parear ou falar pelo teclado mobile, ele aparece aqui.")
                        .font(.callout)
                        .foregroundStyle(ZSDesign.textSecondary)
                } else {
                    ForEach(server.connectedDevices) { device in
                        HStack(spacing: 12) {
                            ZSSettingsIcon(
                                systemImage: device.platform.localizedCaseInsensitiveContains("android") ? "smartphone" : "iphone",
                                color: device.isOnline ? ZSDesign.successAccent : ZSDesign.neutralAccent,
                                size: 28
                            )

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(device.name)
                                        .font(.callout.weight(.semibold))
                                        .foregroundStyle(ZSDesign.textPrimary)
                                    ZSStatusChip(
                                        text: device.isOnline ? "Online" : "Offline",
                                        tone: device.isOnline ? .success : .neutral
                                    )
                                }
                                Text("\(device.platform) • \(device.transcriptionCount) transcrições • \(deviceSubtitle(for: device))")
                                    .font(.caption)
                                    .foregroundStyle(ZSDesign.textSecondary)
                            }

                            Spacer()

                            Button(role: .destructive) {
                                server.removeDevice(id: device.id)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .help("Remover dispositivo")
                        }
                        .padding(.vertical, 2)
                    }

                    if server.ghostDevicesCount > 0 {
                        HStack {
                            Text("\(server.ghostDevicesCount) dispositivo(s) sem transcrições concluídas")
                                .font(.caption)
                                .foregroundStyle(ZSDesign.textSecondary)
                            Spacer()
                            Button("Limpar dispositivos fantasma", role: .destructive) {
                                server.removeGhostDevices()
                            }
                            .controlSize(.small)
                        }
                        .padding(.top, 4)
                    }
                }
            } header: {
                Text("Dispositivos conectados")
            }

            Section {
                Toggle(isOn: $bindableServer.isEnabled) {
                    ZSRowLabel(
                        "Permitir ditado pelo celular",
                        systemImage: "iphone.gen3",
                        color: ZSDesign.accent,
                        subtitle: "Recebe áudio PCM 16 kHz em RAM e devolve texto ao teclado Android/iPhone"
                    )
                }

                Picker(selection: $bindableServer.bindScope) {
                    ForEach(RemoteBindScope.allCases, id: \.self) { scope in
                        Text(scope.displayName).tag(scope)
                    }
                } label: {
                    ZSRowLabel(
                        "Isolamento de rede",
                        systemImage: server.bindScope == .loopbackOnly ? "lock.shield.fill" : "network.badge.shield.half.filled",
                        color: server.bindScope == .loopbackOnly ? ZSDesign.successAccent : ZSDesign.infoAccent,
                        subtitle: server.bindScope.subtitle
                    )
                }

                HStack {
                    ZSRowLabel(
                        "Porta TCP",
                        systemImage: "network",
                        color: ZSDesign.infoAccent,
                        subtitle: server.bindScope == .loopbackOnly
                            ? "Escuta apenas 127.0.0.1:\(server.activePort)"
                            : "Padrão \(RemoteBridgeServer.defaultPort)"
                    )
                    Spacer()
                    TextField("Porta", text: $portInput)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 88)
                        .multilineTextAlignment(.trailing)
                    Button("Aplicar") {
                        if let port = UInt16(portInput.trimmingCharacters(in: .whitespaces)), port > 0 {
                            server.updatePort(port)
                        } else {
                            portInput = String(server.activePort)
                        }
                    }
                    .controlSize(.small)
                }
            } header: {
                Text("Servidor no Mac")
            }

            Section {
                HStack(spacing: 8) {
                    ZSRowLabel(
                        "URL externa HTTPS (VPS)",
                        systemImage: "lock.icloud",
                        color: ZSDesign.accent,
                        subtitle: "Opcional para usar via túnel reverso fora da rede local"
                    )
                    Spacer()
                    TextField("https://zspeak.seudominio.com", text: $externalURLInput)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 215)
                    Button("Usar") {
                        server.customExternalURL = externalURLInput
                        externalURLInput = server.customExternalURL
                        if let first = server.availableEndpoints().first {
                            selectedEndpointID = first.id
                        }
                    }
                    .controlSize(.small)
                }

                if !endpoints.isEmpty {
                    Picker(selection: $selectedEndpointID) {
                        ForEach(endpoints) { option in
                            Text("\(option.kind.rawValue) — \(option.ipAddress) (\(option.interfaceName))")
                                .tag(option.id)
                        }
                    } label: {
                        ZSRowLabel(
                            "Endereço para parear",
                            systemImage: "wifi",
                            color: ZSDesign.successAccent,
                            subtitle: "Use VPS HTTPS ou Tailscale para funcionar no 5G fora de casa"
                        )
                    }
                }

                HStack(alignment: .center, spacing: 18) {
                    if let qrImage = Self.makeQRCodeImage(from: pairingURL) {
                        Image(nsImage: qrImage)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 148, height: 148)
                            .padding(10)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Pareamento instantâneo")
                            .font(.headline)
                            .foregroundStyle(ZSDesign.textPrimary)

                        Text("No app zspeak do Android ou iPhone, escaneie o QR Code ou cole o código abaixo.")
                            .font(.callout)
                            .foregroundStyle(ZSDesign.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)

                        Text(displayedPairingURL)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(ZSDesign.textTertiary)
                            .lineLimit(2)
                            .textSelection(.enabled)

                        HStack(spacing: 8) {
                            Button {
                                copyToClipboard(pairingURL, label: "Código de pareamento copiado")
                            } label: {
                                Label("Copiar código de pareamento", systemImage: "doc.on.doc")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)

                            if let copiedFeedback {
                                Text(copiedFeedback)
                                    .font(.caption)
                                    .foregroundStyle(ZSDesign.successAccent)
                            }
                        }
                    }
                }
                .padding(.vertical, 6)
            } header: {
                Text("Parear celular (Android / iPhone)")
            } footer: {
                Text("Quando a URL da VPS está preenchida, ela vira a opção padrão para uso no 4G/5G de qualquer lugar.")
            }

            Section {
                HStack {
                    ZSRowLabel(
                        "Token de acesso",
                        systemImage: "key.fill",
                        color: ZSDesign.warningAccent,
                        subtitle: "Obrigatório em todas as requisições (Bearer)"
                    )
                    Spacer()
                    Text(revealToken ? server.authToken : String(repeating: "•", count: 16))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(ZSDesign.textSecondary)
                        .textSelection(.enabled)
                    Button(revealToken ? "Ocultar" : "Mostrar") {
                        revealToken.toggle()
                    }
                    .controlSize(.small)
                    Button("Copiar") {
                        copyToClipboard(server.authToken, label: "Token copiado")
                    }
                    .controlSize(.small)
                    Button("Novo") {
                        server.regenerateToken()
                    }
                    .controlSize(.small)
                }

                LabeledContent("Blindagem ativa") {
                    Text("Somente áudio → texto • Bearer 192 bits • Anti-força-bruta (429) • Timeout 15s • Máx. 25 MB")
                        .font(.caption)
                        .foregroundStyle(ZSDesign.textSecondary)
                        .multilineTextAlignment(.trailing)
                }

                if server.blockedAttemptsCount > 0 {
                    LabeledContent("Tentativas não autorizadas bloqueadas") {
                        Text("\(server.blockedAttemptsCount)")
                            .foregroundStyle(ZSDesign.warningAccent)
                    }
                }

                if let ms = server.lastRemoteProcessingMs, let lastAt = server.lastRemoteTranscriptionAt {
                    LabeledContent("Última transcrição remota") {
                        Text("\(ms) ms (\(lastAt.formatted(date: .omitted, time: .shortened)))")
                            .foregroundStyle(ZSDesign.textSecondary)
                    }
                }
            } header: {
                Text("Segurança e telemetria")
            }
        }
        .formStyle(.grouped)
        .zsAppSurface()
        .navigationTitle("Dispositivos")
        .navigationSubtitle("Gerencie celulares pareados e dite direto de qualquer teclado")
        .onAppear {
            server.pruneStaleGhostDevices()
            portInput = String(server.activePort)
            externalURLInput = server.customExternalURL
            if selectedEndpointID.isEmpty {
                selectedEndpointID = endpoints.first?.id ?? ""
            }
        }
    }

    private func deviceSubtitle(for device: RemoteDeviceInfo) -> String {
        let relative = device.lastSeenAt.formatted(.relative(presentation: .named))
        if let ms = device.lastProcessingMs {
            return "visto \(relative) • último \(ms) ms"
        }
        return "visto \(relative)"
    }

    private func copyToClipboard(_ text: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedFeedback = label
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            if copiedFeedback == label {
                copiedFeedback = nil
            }
        }
    }

    private static func makeQRCodeImage(from string: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"

        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let rep = NSCIImageRep(ciImage: scaled)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}
