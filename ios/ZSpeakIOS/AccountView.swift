import SwiftUI

private enum AccountPalette {
    static let background = Color(red: 0x09 / 255.0, green: 0x0D / 255.0, blue: 0x14 / 255.0)
    static let card = Color(red: 0x10 / 255.0, green: 0x17 / 255.0, blue: 0x22 / 255.0)
    static let cardElevated = Color(red: 0x14 / 255.0, green: 0x1D / 255.0, blue: 0x2B / 255.0)
    static let cardBorder = Color.white.opacity(0.08)
}

enum CloudAccountModalInitialTab: String, Identifiable {
    case login
    case register
    case manage

    var id: String { rawValue }
}

/// Tela de autenticação multi-tenant e gerenciamento da conta na nuvem no iPhone.
struct AccountView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var manager: CompanionSessionManager

    @State private var authMode: CloudAccountModalInitialTab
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
    @State private var feedbackMessage: String?
    @State private var errorMessage: String?

    init(manager: CompanionSessionManager, initialTab: CloudAccountModalInitialTab = .login) {
        self.manager = manager
        _authMode = State(initialValue: initialTab == .register ? .register : .login)
        _email = State(initialValue: manager.cloudUser?.email ?? "")
    }

    var body: some View {
        NavigationStack {
            List {
                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    .listRowBackground(Color.red.opacity(0.12))
                }

                if let feedbackMessage {
                    Section {
                        Label(feedbackMessage, systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                    .listRowBackground(Color.green.opacity(0.12))
                }

                if manager.isCloudSessionExpired {
                    Section {
                        Label(
                            "Sessão expirada. Entre novamente — seu vocabulário e histórico locais continuam intactos.",
                            systemImage: "exclamationmark.shield.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                    }
                    .listRowBackground(Color.orange.opacity(0.14))
                }

                if let user = manager.cloudUser, manager.isCloudAuthenticated {
                    loggedInContent(user: user)
                } else {
                    authFormContent
                }
            }
            .scrollContentBackground(.hidden)
            .background(AccountPalette.background.ignoresSafeArea())
            .navigationTitle(manager.isCloudAuthenticated ? "Minha Conta" : "Conta na Nuvem")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Fechar") {
                        dismiss()
                    }
                }
            }
            .task {
                if manager.isCloudAuthenticated {
                    await manager.cloudRefreshSessions()
                }
            }
            .confirmationDialog(
                "Sair da conta neste iPhone?",
                isPresented: $showLogoutConfirmation,
                titleVisibility: .visible
            ) {
                Button("Sair da conta", role: .destructive) {
                    Task {
                        isSubmitting = true
                        await manager.cloudLogout()
                        isSubmitting = false
                        if manager.cloudUser == nil {
                            dismiss()
                        } else {
                            errorMessage = manager.cloudErrorMessage
                        }
                    }
                }
                Button("Cancelar", role: .cancel) {}
            } message: {
                Text("O histórico e o vocabulário saem deste aparelho. Alterações ainda não enviadas ficam reservadas para a próxima entrada na mesma conta. O modelo permanece salvo.")
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Login / Cadastro

    @ViewBuilder
    private var authFormContent: some View {
        Section {
            Picker("Modo", selection: $authMode) {
                Text("Entrar").tag(CloudAccountModalInitialTab.login)
                Text("Criar conta").tag(CloudAccountModalInitialTab.register)
            }
            .pickerStyle(.segmented)
            .listRowBackground(AccountPalette.background)
            .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
        }

        Section {
            if authMode == .register {
                TextField("Seu nome", text: $name)
                    .textContentType(.name)
                    .autocorrectionDisabled()
                    .listRowBackground(AccountPalette.card)
            }

            TextField("E-mail", text: $email)
                .keyboardType(.emailAddress)
                .textContentType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .listRowBackground(AccountPalette.card)

            SecureField(
                authMode == .register ? "Senha (mín. 8 caracteres, letra e número)" : "Senha",
                text: $password
            )
            .textContentType(authMode == .register ? .newPassword : .password)
            .listRowBackground(AccountPalette.card)

            if authMode == .register {
                TextField("Código de convite (opcional)", text: $inviteCode)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .listRowBackground(AccountPalette.card)
            }
        } header: {
            Text(authMode == .register ? "Nova conta isolada" : "Acesse seus dados")
        } footer: {
            Text("Vocabulário, histórico de textos e preferências ficam vinculados apenas à sua conta em todos os seus aparelhos.")
        }

        Section {
            Button {
                submitAuth()
            } label: {
                HStack {
                    Spacer()
                    if isSubmitting {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Text(authMode == .register ? "Criar conta e sincronizar" : "Entrar e sincronizar")
                            .font(.subheadline.weight(.semibold))
                    }
                    Spacer()
                }
            }
            .disabled(isSubmitting || !canSubmitAuth)
            .listRowBackground(canSubmitAuth ? Color.blue : AccountPalette.cardElevated)
            .foregroundStyle(.white)
        }
    }

    private var canSubmitAuth: Bool {
        let validEmail = email.trimmingCharacters(in: .whitespacesAndNewlines).contains("@")
        let validPassword = password.count >= (authMode == .register ? 8 : 1)
        if authMode == .register {
            return validEmail && validPassword && name.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2
        }
        return validEmail && validPassword
    }

    private func submitAuth() {
        errorMessage = nil
        feedbackMessage = nil
        isSubmitting = true
        let cleanEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanInvite = inviteCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawPassword = password

        Task {
            defer { isSubmitting = false }
            do {
                if authMode == .register {
                    try await manager.cloudRegister(
                        name: cleanName,
                        email: cleanEmail,
                        password: rawPassword,
                        inviteCode: cleanInvite.isEmpty ? nil : cleanInvite
                    )
                } else {
                    try await manager.cloudLogin(email: cleanEmail, password: rawPassword)
                }
                password = ""
                inviteCode = ""
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Conta Autenticada

    @ViewBuilder
    private func loggedInContent(user: CloudUserProfile) -> some View {
        Section("Perfil") {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(user.name)
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text(user.email)
                        .font(.caption)
                        .foregroundStyle(.cyan)
                }
                Spacer()
                Text("Ativa")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.green)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.green.opacity(0.16), in: Capsule())
            }
            .listRowBackground(AccountPalette.card)

            HStack {
                Text("Última sincronização")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.8))
                Spacer()
                if manager.isCloudSyncing {
                    ProgressView()
                        .tint(.cyan)
                } else if let syncedAt = manager.lastCloudSyncAt {
                    Text(Self.shortDateLabel(syncedAt))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.65))
                } else {
                    Text("Pendente")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            .listRowBackground(AccountPalette.card)

            Button {
                feedbackMessage = nil
                errorMessage = nil
                Task {
                    await manager.syncCloudNow(userInitiated: true)
                    if let err = manager.cloudErrorMessage {
                        errorMessage = err
                    } else {
                        feedbackMessage = "Dados sincronizados com a nuvem."
                    }
                }
            } label: {
                Label("Sincronizar agora", systemImage: "arrow.triangle.2.circlepath")
                    .foregroundStyle(.cyan)
            }
            .disabled(manager.isCloudSyncing)
            .listRowBackground(AccountPalette.card)
        }

        Section("Segurança") {
            DisclosureGroup("Alterar senha", isExpanded: $showChangePassword) {
                SecureField("Senha atual", text: $currentPassword)
                    .textContentType(.password)
                SecureField("Nova senha (mín. 8 chars, letra + número)", text: $newPassword)
                    .textContentType(.newPassword)
                Toggle("Encerrar sessões de outros aparelhos", isOn: $revokeOthersOnPasswordChange)
                    .tint(.blue)
                Button {
                    submitChangePassword()
                } label: {
                    Text(isSubmitting ? "Salvando..." : "Salvar nova senha")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.cyan)
                }
                .disabled(isSubmitting || currentPassword.isEmpty || newPassword.count < 8)
            }
            .listRowBackground(AccountPalette.card)
        }

        if !manager.cloudSessions.isEmpty {
            Section("Dispositivos conectados (\(manager.cloudSessions.count))") {
                ForEach(manager.cloudSessions) { session in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(session.deviceName ?? session.devicePlatform.uppercased())
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.white)
                                if session.isCurrent == true {
                                    Text("Este aparelho")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.green)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.green.opacity(0.16), in: Capsule())
                                }
                            }
                            Text("\(session.devicePlatform.uppercased()) • Visto \(Self.shortDateLabel(session.lastSeenAt))")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.55))
                        }
                        Spacer()
                        if session.isCurrent != true {
                            Button(role: .destructive) {
                                Task {
                                    await manager.cloudRevokeSession(id: session.id)
                                }
                            } label: {
                                Text("Revogar")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    .listRowBackground(AccountPalette.card)
                }
            }
        }

        Section {
            Button(role: .destructive) {
                showLogoutConfirmation = true
            } label: {
                HStack {
                    Spacer()
                    Label("Sair da conta", systemImage: "rectangle.portrait.and.arrow.right")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                }
            }
            .listRowBackground(Color.red.opacity(0.14))
        }
    }

    private func submitChangePassword() {
        errorMessage = nil
        feedbackMessage = nil
        isSubmitting = true
        let cur = currentPassword
        let next = newPassword
        let revokeOthers = revokeOthersOnPasswordChange
        Task {
            defer { isSubmitting = false }
            do {
                try await manager.cloudChangePassword(
                    current: cur,
                    new: next,
                    revokeOthers: revokeOthers
                )
                currentPassword = ""
                newPassword = ""
                showChangePassword = false
                feedbackMessage = "Senha atualizada com sucesso."
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private static func shortDateLabel(_ isoString: String) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = formatter.date(from: isoString) ?? ISO8601DateFormatter().date(from: isoString)
        guard let date else { return isoString }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}
