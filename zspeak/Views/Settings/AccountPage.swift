import SwiftUI

/// Página de conta multi-tenant e sincronização na nuvem nos Ajustes do macOS.
struct AccountPage: View {
    @Environment(CloudSyncManager.self) private var cloudSync

    @State private var isRegisterMode = false
    @State private var name = ""
    @State private var email = ""
    @State private var password = ""
    @State private var inviteCode = ""
    @State private var currentPassword = ""
    @State private var newPassword = ""
    @State private var revokeOthersOnPasswordChange = false
    @State private var showChangePassword = false
    @State private var showLogoutConfirmation = false
    @State private var isSubmitting = false
    @State private var localFeedback: String?
    @State private var localError: String?

    var body: some View {
        Form {
            if cloudSync.isSessionExpired {
                Section {
                    Label(
                        "Sua sessão expirou. Seus ditados, vocabulário, prompts e arquivos de áudio locais foram preservados — entre novamente para retomar a sincronização.",
                        systemImage: "exclamationmark.shield.fill"
                    )
                    .foregroundStyle(.orange)
                    .font(.callout)
                }
            }

            if let error = localError ?? cloudSync.errorMessage, !error.isEmpty {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .font(.callout)
                }
            }

            if let localFeedback {
                Section {
                    Label(localFeedback, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.callout)
                }
            }

            if cloudSync.isAuthenticated, let user = cloudSync.user {
                authenticatedSections(user: user)
            } else if cloudSync.user != nil, !cloudSync.isTokenLoaded {
                Section {
                    Label("Aguardando o macOS liberar o acesso às Chaves…", systemImage: "key.fill")
                        .font(.callout)
                }
            } else {
                unauthenticatedSections
            }
        }
        .formStyle(.grouped)
        .zsAppSurface()
        .navigationTitle("Conta e Nuvem")
        .navigationSubtitle("Vocabulário, histórico e prompts sincronizados com segurança")
        .task(id: cloudSync.isTokenLoaded) {
            if cloudSync.isAuthenticated {
                await cloudSync.refreshSessions()
            } else {
                if email.isEmpty, let expiredEmail = cloudSync.user?.email {
                    email = expiredEmail
                    isRegisterMode = false
                }
                await cloudSync.refreshAuthConfig()
            }
        }
        .alert("Sair da conta neste Mac?", isPresented: $showLogoutConfirmation) {
            Button("Cancelar", role: .cancel) {}
            Button("Sair da conta", role: .destructive) {
                Task {
                    isSubmitting = true
                    await cloudSync.logout()
                    isSubmitting = false
                    localFeedback = nil
                    localError = nil
                }
            }
        } message: {
            Text("O histórico sai da tela. Áudios, backups, arquivos locais e alterações pendentes ficam neste Mac. As pendências voltam quando você entrar nesta conta.")
        }
    }

    @ViewBuilder
    private var unauthenticatedSections: some View {
        Section {
            Picker("Ação", selection: $isRegisterMode) {
                Text("Entrar").tag(false)
                Text("Criar conta").tag(true)
            }
            .pickerStyle(.segmented)

            if isRegisterMode {
                TextField("Nome", text: $name)
            }

            TextField("E-mail", text: $email)
                .textContentType(.emailAddress)

            SecureField(
                isRegisterMode ? "Senha (mín. 8 caracteres, letra e número)" : "Senha",
                text: $password
            )

            if isRegisterMode {
                TextField(inviteCodePlaceholder, text: $inviteCode)
            }

            HStack {
                if cloudSync.isSessionExpired {
                    Button("Sair da conta", role: .destructive) {
                        showLogoutConfirmation = true
                    }
                    .disabled(isSubmitting)
                }
                Spacer()
                Button {
                    submitAuth()
                } label: {
                    if isSubmitting {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text(isRegisterMode ? "Criar conta e sincronizar" : (cloudSync.isSessionExpired ? "Reconectar e sincronizar" : "Entrar e sincronizar"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isSubmitting || !canSubmitAuth)
            }
        } header: {
            Text(isRegisterMode ? "Nova conta isolada" : (cloudSync.isSessionExpired ? "Sessão expirada — entrar novamente" : "Entrar na sua conta"))
        } footer: {
            Text(authFooterText)
        }
    }

    private var inviteCodePlaceholder: String {
        if cloudSync.registrationMode == "invite_only" {
            return "Código de convite (obrigatório neste servidor)"
        }
        return "Código de convite (opcional)"
    }

    private var authFooterText: String {
        if isRegisterMode {
            switch cloudSync.registrationMode {
            case "closed":
                return "Novos cadastros estão desativados no servidor (\(cloudSync.baseURL))."
            case "invite_only":
                return "Cadastro restrito a convidados no servidor (\(cloudSync.baseURL)). Informe o código de convite recebido."
            default:
                return "Cada conta possui banco isolado na nuvem (\(cloudSync.baseURL)). Se o servidor exigir convite, preencha o código acima."
            }
        }
        return "Cada conta possui banco isolado na nuvem (\(cloudSync.baseURL)). Ao entrar, o Mac puxa seu vocabulário, histórico de textos e prompts."
    }

    @ViewBuilder
    private func authenticatedSections(user: MacCloudUserProfile) -> some View {
        Section("Conta conectada") {
            LabeledContent("Nome", value: user.name)
            LabeledContent("E-mail", value: user.email)
            LabeledContent("Sincronização") {
                if cloudSync.isSyncing {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Sincronizando...")
                            .foregroundStyle(.secondary)
                    }
                } else if let last = cloudSync.lastSyncAt {
                    Text(Self.formatDate(last))
                        .foregroundStyle(.secondary)
                } else {
                    Text("Pendente")
                        .foregroundStyle(.orange)
                }
            }

            HStack {
                Button {
                    localError = nil
                    localFeedback = nil
                    Task {
                        let synced = await cloudSync.syncNow(userInitiated: true)
                        if synced && cloudSync.errorMessage == nil {
                            localFeedback = "Dados sincronizados com a nuvem."
                        } else {
                            localFeedback = nil
                            localError = cloudSync.errorMessage ?? "Não foi possível sincronizar com a nuvem."
                        }
                    }
                } label: {
                    Label("Sincronizar agora", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(cloudSync.isSyncing)

                Spacer()

                Button("Sair da conta", role: .destructive) {
                    showLogoutConfirmation = true
                }
                .disabled(isSubmitting)
            }
        }

        Section("Segurança") {
            DisclosureGroup("Alterar senha", isExpanded: $showChangePassword) {
                SecureField("Senha atual", text: $currentPassword)
                SecureField("Nova senha (mín. 8 chars, letra e número)", text: $newPassword)
                Toggle("Encerrar sessões de outros aparelhos", isOn: $revokeOthersOnPasswordChange)
                HStack {
                    Spacer()
                    Button("Salvar nova senha") {
                        submitPasswordChange()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isSubmitting || currentPassword.isEmpty || newPassword.count < 8)
                }
            }
        }

        if !cloudSync.sessions.isEmpty {
            Section("Dispositivos conectados (\(cloudSync.sessions.count))") {
                ForEach(cloudSync.sessions) { session in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(session.deviceName ?? session.devicePlatform.uppercased())
                                    .font(.callout.weight(.medium))
                                if session.isCurrent == true {
                                    Text("Este Mac")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.green)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.green.opacity(0.16), in: Capsule())
                                }
                            }
                            Text("\(session.devicePlatform.uppercased()) • Visto em \(Self.formatDate(session.lastSeenAt))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if session.isCurrent != true {
                            Button("Revogar", role: .destructive) {
                                Task {
                                    await cloudSync.revokeSession(id: session.id)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private var canSubmitAuth: Bool {
        let validEmail = email.trimmingCharacters(in: .whitespacesAndNewlines).contains("@")
        let validPassword = password.count >= (isRegisterMode ? 8 : 1)
        if isRegisterMode {
            return validEmail && validPassword && name.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2
        }
        return validEmail && validPassword
    }

    private func submitAuth() {
        localError = nil
        localFeedback = nil
        isSubmitting = true
        let cleanEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanInvite = inviteCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawPass = password

        Task {
            defer { isSubmitting = false }
            do {
                if isRegisterMode {
                    try await cloudSync.register(
                        name: cleanName,
                        email: cleanEmail,
                        password: rawPass,
                        inviteCode: cleanInvite.isEmpty ? nil : cleanInvite
                    )
                } else {
                    try await cloudSync.login(email: cleanEmail, password: rawPass)
                }
                password = ""
                inviteCode = ""
                if cloudSync.lastSyncSucceeded && cloudSync.errorMessage == nil {
                    localFeedback = "Conta conectada e dados sincronizados."
                } else {
                    localFeedback = nil
                    localError = cloudSync.errorMessage ?? "Conta conectada, mas a sincronização inicial falhou."
                }
            } catch {
                localError = error.localizedDescription
            }
        }
    }

    private func submitPasswordChange() {
        localError = nil
        localFeedback = nil
        isSubmitting = true
        let cur = currentPassword
        let next = newPassword
        let revokeOthers = revokeOthersOnPasswordChange

        Task {
            defer { isSubmitting = false }
            do {
                try await cloudSync.changePassword(current: cur, new: next, revokeOthers: revokeOthers)
                currentPassword = ""
                newPassword = ""
                showChangePassword = false
                localFeedback = "Senha alterada com sucesso."
            } catch {
                localError = error.localizedDescription
            }
        }
    }

    private static func formatDate(_ iso: String) -> String {
        guard let date = CloudISO8601.parse(iso) else { return iso }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}
