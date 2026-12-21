import SwiftUI

/// Tela de gerenciamento de vocabulário customizado para context biasing.
///
/// Layout:
/// - Busca no topo filtra por termo ou alias
/// - Cada termo é um `DisclosureGroup`: colapsado mostra termo + qtd aliases + badge ativo/inativo
/// - Expandido mostra aliases editáveis, slider de peso (1–20), toggle e botão apagar
/// - Autosave debounced (300ms) persiste mudanças no store e reaplica vocabulário no modelo
/// - Empty state com CTA
struct VocabularyView: View {
    let appState: AppState
    @Bindable var store: VocabularyStore

    private enum ContextFilter: String, CaseIterable, Identifiable {
        case all
        case global
        case dev

        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: return "Todos contextos"
            case .global: return "Global"
            case .dev: return "Apps de dev"
            }
        }
    }

    private enum StatusFilter: String, CaseIterable, Identifiable {
        case all
        case enabled
        case disabled
        case warnings

        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: return "Todos"
            case .enabled: return "Ativos"
            case .disabled: return "Inativos"
            case .warnings: return "Alertas"
            }
        }
    }

    private struct AliasFocusTarget: Hashable {
        let entryID: UUID
        let index: Int
    }

    @State private var entryToDelete: VocabularyEntry?
    @State private var applyError: String?
    @State private var searchText: String = ""
    @State private var contextFilter: ContextFilter = .all
    @State private var statusFilter: StatusFilter = .all
    @State private var expandedIDs: Set<UUID> = []
    /// Modal de criação de termo — substitui o fluxo antigo que criava uma
    /// entrada vazia no fim da lista, fora da tela.
    @State private var showingNewTermSheet = false
    @State private var quickCorrectionDraft: String?
    @State private var customDevBundleIDs: [String] = FocusedAppContext.customDevBundleIDs()
    @State private var newDevBundleID: String = ""
    @State private var isDevAppsExpanded = false
    @FocusState private var focusedAlias: AliasFocusTarget?

    /// Token incrementado a cada mutação local das entries. Usado com `.task(id:)`
    /// para disparar um único debounce de 300ms por rajada de edições.
    @State private var autosaveToken: Int = 0
    /// Caches derivados para evitar varrer `entries`, normalizar busca e recalcular colisões PT-BR a cada render.
    @State private var cachedCollisionWarningsByID: [UUID: VocabularyCollisionWarning]
    @State private var cachedEnabledWarningCount: Int
    @State private var cachedFilteredEntryIDs: [UUID]

    private struct DerivedCache {
        let warningsByID: [UUID: VocabularyCollisionWarning]
        let enabledWarningCount: Int
        let filteredEntryIDs: [UUID]
    }

    init(appState: AppState, store: VocabularyStore, initialExpandedIDs: Set<UUID> = []) {
        self.appState = appState
        self.store = store
        _expandedIDs = State(initialValue: initialExpandedIDs)
        let initialCache = Self.computeDerivedCache(
            entries: store.entries,
            searchText: "",
            contextFilter: .all,
            statusFilter: .all
        )
        _cachedCollisionWarningsByID = State(initialValue: initialCache.warningsByID)
        _cachedEnabledWarningCount = State(initialValue: initialCache.enabledWarningCount)
        _cachedFilteredEntryIDs = State(initialValue: initialCache.filteredEntryIDs)
    }

    // MARK: - Body

    var body: some View {
        Form {
            if let saveError = store.lastSaveError {
                Section {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(ZSDesign.dangerAccent)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Falha ao salvar vocabulário")
                                .font(.callout.weight(.semibold))
                            Text(saveError)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                            Text("Verifique espaço em disco ou permissões antes de fechar o app.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Tentar novamente") {
                            store.save()
                        }
                        .controlSize(.small)
                    }
                    .accessibilityElement(children: .contain)
                }
            }

            if store.entries.isEmpty {
                emptyStateSection
            } else {
                addTermSection
                collisionWarningsBanner
                filtersSection

                ForEach(cachedFilteredEntryIDs, id: \.self) { entryID in
                    entrySection(for: entryID)
                }

                if !cachedFilteredEntryIDs.isEmpty && cachedFilteredEntryIDs.count < store.entries.count {
                    Section {
                        Text("Mostrando \(cachedFilteredEntryIDs.count) de \(store.entries.count) termos")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if cachedFilteredEntryIDs.isEmpty && (!searchText.isEmpty || contextFilter != .all || statusFilter != .all) {
                    Section {
                        ContentUnavailableView.search(text: searchText)
                    }
                }
            }

            customDevAppsSection

            if let applyError {
                Section {
                    Label(applyError, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .font(.callout)
                }
            }
        }
        .formStyle(.grouped)
        .zsAppSurface()
        .navigationTitle("Vocabulário")
        .navigationSubtitle("Termos, aliases, guarda PT-BR e apps de dev")
        .searchable(text: $searchText, placement: .toolbar, prompt: "Buscar termo ou alias (ignora acentos)")
        .toolbar {
            ToolbarItem {
                Button {
                    showingNewTermSheet = true
                } label: {
                    Label("Adicionar Termo", systemImage: "plus")
                }
            }
        }
        .sheet(isPresented: $showingNewTermSheet) {
            NewVocabularyTermSheet(vocabularyStore: store) { term, aliases, weight, context in
                addEntryFromSheet(term: term, aliases: aliases, weight: weight, context: context)
            }
        }
        .sheet(isPresented: .init(
            get: { quickCorrectionDraft != nil },
            set: { if !$0 { quickCorrectionDraft = nil } }
        )) {
            QuickVocabularyCorrectionSheet(
                sourceText: quickCorrectionDraft ?? "",
                suggestedContext: appState.isFocusedAppDevContext ? .dev : .global,
                vocabularyStore: store
            ) { alias, term, context in
                let aliases = alias.isEmpty ? [] : [alias]
                addEntryFromSheet(term: term, aliases: aliases, weight: 10, context: context)
            }
        }
        .onAppear {
            customDevBundleIDs = FocusedAppContext.customDevBundleIDs()
            consumePendingDraftIfNeeded()
            // Faxina de entradas em branco criadas pelo fluxo antigo (cliques
            // repetidos em "Adicionar termo" sem feedback visual).
            if store.removeEmptyEntries() > 0 {
                markEntriesMutated()
            } else {
                refreshDerivedCache()
            }
        }
        .onChange(of: appState.pendingVocabularyCorrectionDraft) { _, _ in
            consumePendingDraftIfNeeded()
        }
        .alert("Apagar termo?", isPresented: .init(
            get: { entryToDelete != nil },
            set: { if !$0 { entryToDelete = nil } }
        )) {
            Button("Cancelar", role: .cancel) { entryToDelete = nil }
            Button("Apagar", role: .destructive) {
                if let entry = entryToDelete {
                    store.deleteEntry(entry)
                    expandedIDs.remove(entry.id)
                    entryToDelete = nil
                    markEntriesMutated()
                }
            }
        } message: {
            Text("Esta ação não pode ser desfeita.")
        }
        .onChange(of: entriesRevisionToken) { _, _ in
            refreshDerivedCache()
        }
        .onChange(of: searchText) { _, _ in
            refreshDerivedCache()
        }
        .onChange(of: contextFilter) { _, _ in
            refreshDerivedCache()
        }
        .onChange(of: statusFilter) { _, _ in
            refreshDerivedCache()
        }
        .task(id: autosaveToken) {
            // Debounce: 300ms após última mutação antes de persistir e reaplicar.
            guard autosaveToken > 0 else { return }
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            await persistAndReapply()
        }
    }

    // MARK: - Sections

    @ViewBuilder
    private var emptyStateSection: some View {
        Section {
            ContentUnavailableView {
                Label("Nenhum termo", systemImage: "text.book.closed")
            } description: {
                Text("Adicione termos para melhorar a precisão da transcrição.")
            } actions: {
                Button {
                    showingNewTermSheet = true
                } label: {
                    Label("Adicionar termo", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    @ViewBuilder
    private var addTermSection: some View {
        Section {
            Button {
                showingNewTermSheet = true
            } label: {
                Label("Adicionar termo", systemImage: "plus.circle.fill")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
    }

    @ViewBuilder
    private var collisionWarningsBanner: some View {
        if cachedEnabledWarningCount > 0 {
            Section {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(cachedEnabledWarningCount) termo\(cachedEnabledWarningCount == 1 ? "" : "s") global\(cachedEnabledWarningCount == 1 ? "" : "is") com risco de colisão em PT-BR")
                            .font(.callout.weight(.semibold))
                        Text("Termos globais próximos de palavras comuns podem gerar falsos positivos. Considere movê-los para \"Apps de dev\".")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(statusFilter == .warnings ? "Mostrar todos" : "Ver alertas") {
                        statusFilter = statusFilter == .warnings ? .all : .warnings
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    @ViewBuilder
    private var filtersSection: some View {
        Section {
            HStack(spacing: 12) {
                Picker("Contexto", selection: $contextFilter) {
                    ForEach(ContextFilter.allCases) { filter in
                        Text(filter.title).tag(filter)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel("Filtrar por contexto")

                Picker("Status", selection: $statusFilter) {
                    ForEach(StatusFilter.allCases) { filter in
                        Text(filter.title).tag(filter)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel("Filtrar por status")
            }
        }
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
    }

    @ViewBuilder
    private var customDevAppsSection: some View {
        Section {
            DisclosureGroup(isExpanded: $isDevAppsExpanded) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("IDEs, terminais e apps de IA populares (Antigravity, Claude Desktop, ChatGPT, Cursor, Windsurf, VS Code, Xcode, Terminal) já são reconhecidos como \"Apps de dev\" automaticamente.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 8) {
                        if let currentApp = TextInserter.previousApp,
                           let bundleID = currentApp.bundleIdentifier,
                           !bundleID.isEmpty {
                            let appTitle = currentApp.localizedName ?? bundleID
                            Button {
                                if FocusedAppContext.addDevBundleID(bundleID) {
                                    customDevBundleIDs = FocusedAppContext.customDevBundleIDs()
                                }
                            } label: {
                                Label("Adicionar app atual (\(appTitle))", systemImage: "plus.app")
                            }
                            .controlSize(.small)
                            .disabled(FocusedAppContext.isDevApp(bundleID: bundleID, appName: currentApp.localizedName))
                        }
                        Spacer()
                    }

                    HStack(spacing: 8) {
                        TextField("Bundle ID (ex.: com.empresa.ide)", text: $newDevBundleID)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { addCustomDevBundleID() }
                        Button("Adicionar") {
                            addCustomDevBundleID()
                        }
                        .controlSize(.small)
                        .disabled(newDevBundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if customDevBundleIDs.isEmpty {
                        Text("Nenhum app customizado adicionado.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(customDevBundleIDs, id: \.self) { bundleID in
                            HStack {
                                Image(systemName: "terminal")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(bundleID)
                                    .font(.callout.monospaced())
                                Spacer()
                                Button(role: .destructive) {
                                    FocusedAppContext.removeDevBundleID(bundleID)
                                    customDevBundleIDs = FocusedAppContext.customDevBundleIDs()
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.borderless)
                                .help("Remover \(bundleID)")
                                .accessibilityLabel("Remover app \(bundleID)")
                            }
                        }
                    }
                }
                .padding(.vertical, 4)
            } label: {
                HStack(spacing: 8) {
                    ZSRowLabel(
                        "Apps de dev customizados",
                        systemImage: "terminal.fill",
                        color: .blue,
                        subtitle: "Define em quais apps o vocabulário .dev fica ativo"
                    )
                    Spacer()
                    if !customDevBundleIDs.isEmpty {
                        ZSStatusChip(text: "\(customDevBundleIDs.count)", tone: .info)
                    }
                }
            }
        } header: {
            Text("Contexto Apps de dev")
        }
    }

    private func addCustomDevBundleID() {
        let trimmed = newDevBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if FocusedAppContext.addDevBundleID(trimmed) {
            customDevBundleIDs = FocusedAppContext.customDevBundleIDs()
        }
        newDevBundleID = ""
    }

    private func consumePendingDraftIfNeeded() {
        guard let draft = appState.pendingVocabularyCorrectionDraft else { return }
        appState.pendingVocabularyCorrectionDraft = nil
        quickCorrectionDraft = draft
    }

    @ViewBuilder
    private func entrySection(for entryID: UUID) -> some View {
        if let entry = store.entries.first(where: { $0.id == entryID }) {
            let isExpanded = Binding<Bool>(
                get: { expandedIDs.contains(entryID) },
                set: { newValue in
                    if newValue { expandedIDs.insert(entryID) }
                    else { expandedIDs.remove(entryID) }
                }
            )

            Section {
                DisclosureGroup(isExpanded: isExpanded) {
                    expandedBody(for: entryID)
                } label: {
                    collapsedLabel(for: entry)
                }
            }
            .listRowBackground(
                isExpanded.wrappedValue
                    ? RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.accentColor.opacity(0.25), lineWidth: 1)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.clear))
                    : nil
            )
        }
    }

    private func bindingForEntry(_ entryID: UUID) -> Binding<VocabularyEntry>? {
        guard store.entries.contains(where: { $0.id == entryID }) else { return nil }
        return Binding(
            get: {
                store.entries.first(where: { $0.id == entryID })
                    ?? VocabularyEntry(id: entryID, term: "")
            },
            set: { updated in
                if let idx = store.entries.firstIndex(where: { $0.id == entryID }) {
                    store.entries[idx] = updated
                    markEntriesMutated()
                }
            }
        )
    }

    /// Row colapsada: termo, badge de contexto dev, alerta de colisão PT-BR,
    /// resumo (aliases · peso) e switch inline.
    @ViewBuilder
    private func collapsedLabel(for entry: VocabularyEntry) -> some View {
        let warning = entry.isEnabled ? cachedCollisionWarningsByID[entry.id] : nil
        let isEnabledBinding = Binding<Bool>(
            get: { store.entries.first(where: { $0.id == entry.id })?.isEnabled ?? entry.isEnabled },
            set: { newValue in
                if let idx = store.entries.firstIndex(where: { $0.id == entry.id }) {
                    store.entries[idx].isEnabled = newValue
                    markEntriesMutated()
                }
            }
        )

        HStack(spacing: 8) {
            Text(entry.term.isEmpty ? "(sem nome)" : entry.term)
                .font(.body.weight(.medium))
                .foregroundStyle(entry.term.isEmpty || !entry.isEnabled ? .secondary : .primary)
                .lineLimit(1)

            if entry.context == .dev {
                ZSStatusChip(text: "Dev", tone: .info, systemImage: "terminal")
            }

            if warning != nil {
                ZSStatusChip(text: "Colisão PT-BR", tone: .warning, systemImage: "exclamationmark.triangle.fill")
            }

            Spacer()

            Text(collapsedSummary(for: entry))
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle("", isOn: isEnabledBinding)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .accessibilityLabel(entry.isEnabled ? "Desativar termo" : "Ativar termo")
        }
    }

    private func collapsedSummary(for entry: VocabularyEntry) -> String {
        var parts: [String] = []
        if !entry.aliases.isEmpty {
            parts.append("\(entry.aliases.count) \(entry.aliases.count == 1 ? "alias" : "aliases")")
        }
        parts.append(String(format: "peso %.0f", entry.weight))
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func expandedBody(for entryID: UUID) -> some View {
        if let entryBinding = bindingForEntry(entryID) {
            let entry = entryBinding.wrappedValue
            let warning = cachedCollisionWarningsByID[entryID]

            VStack(alignment: .leading, spacing: 12) {
                if let warning {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(warning.reason)
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Button("Mover para Apps de dev") {
                                if let idx = store.entries.firstIndex(where: { $0.id == entryID }) {
                                    store.entries[idx].context = .dev
                                    markEntriesMutated()
                                }
                            }
                            .controlSize(.small)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .fill(Color.orange.opacity(0.12))
                    )
                }

                // Termo
                VStack(alignment: .leading, spacing: 4) {
                    Text("Termo")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Termo correto", text: entryBinding.term)
                        .textFieldStyle(.roundedBorder)
                }

                Divider()

                // Aliases (com ID estável por par entryID+offset e auto-foco no novo campo)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Aliases")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    let aliasPositions = Array(entry.aliases.indices)
                    ForEach(aliasPositions, id: \.self) { aliasIndex in
                        let aliasBinding = Binding<String>(
                            get: {
                                guard let current = store.entries.first(where: { $0.id == entryID }),
                                      aliasIndex < current.aliases.count else { return "" }
                                return current.aliases[aliasIndex]
                            },
                            set: { newValue in
                                guard let idx = store.entries.firstIndex(where: { $0.id == entryID }),
                                      aliasIndex < store.entries[idx].aliases.count else { return }
                                store.entries[idx].aliases[aliasIndex] = newValue
                                markEntriesMutated()
                            }
                        )
                        HStack {
                            TextField("Alias", text: aliasBinding)
                                .textFieldStyle(.roundedBorder)
                                .focused($focusedAlias, equals: AliasFocusTarget(entryID: entryID, index: aliasIndex))
                            Button {
                                guard let idx = store.entries.firstIndex(where: { $0.id == entryID }),
                                      aliasIndex < store.entries[idx].aliases.count else { return }
                                store.entries[idx].aliases.remove(at: aliasIndex)
                                markEntriesMutated()
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Remover alias \(aliasIndex + 1)")
                        }
                    }

                    Button {
                        guard let idx = store.entries.firstIndex(where: { $0.id == entryID }) else { return }
                        store.entries[idx].aliases.append("")
                        let newIndex = store.entries[idx].aliases.count - 1
                        markEntriesMutated()
                        Task { @MainActor in
                            focusedAlias = AliasFocusTarget(entryID: entryID, index: newIndex)
                        }
                    } label: {
                        Label("Adicionar alias", systemImage: "plus.circle")
                            .font(.callout)
                    }
                    .buttonStyle(.borderless)
                }

                Divider()

                // Peso via slider 1–20
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Peso")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(String(format: "%.0f", entry.weight))
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.primary)
                            .frame(minWidth: 24, alignment: .trailing)
                    }
                    Slider(
                        value: entryBinding.weight,
                        in: 1...20,
                        step: 1
                    )
                    Text("Valores maiores aumentam a probabilidade do modelo preferir este termo.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Divider()

                // Contexto: onde o termo participa (global ou só apps de dev)
                VStack(alignment: .leading, spacing: 4) {
                    Picker("Contexto", selection: entryBinding.context) {
                        ForEach(VocabularyEntryContext.allCases, id: \.self) { context in
                            Text(context.label).tag(context)
                        }
                    }
                    .pickerStyle(.segmented)
                    Text("Em \"Apps de dev\", o termo só é aplicado ditando em terminal, IDE ou app de IA.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Divider()

                HStack {
                    Spacer()
                    Button(role: .destructive) {
                        entryToDelete = entry
                    } label: {
                        Label("Apagar", systemImage: "trash")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.red)
                }
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: - Ações

    /// Token inteiro compacto para detectar alterações externas (ex.: Cloud Sync)
    /// sem alocar uma string gigante como o antigo `entriesFingerprint`.
    private var entriesRevisionToken: Int {
        var hasher = Hasher()
        hasher.combine(store.entries.count)
        for entry in store.entries {
            hasher.combine(entry.id)
            hasher.combine(entry.updatedAt)
        }
        return hasher.finalize()
    }

    private static func normalizeSearch(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "pt-BR"))
    }

    private func refreshDerivedCache() {
        let updated = Self.computeDerivedCache(
            entries: store.entries,
            searchText: searchText,
            contextFilter: contextFilter,
            statusFilter: statusFilter
        )
        cachedCollisionWarningsByID = updated.warningsByID
        cachedEnabledWarningCount = updated.enabledWarningCount
        cachedFilteredEntryIDs = updated.filteredEntryIDs
    }

    private func markEntriesMutated() {
        refreshDerivedCache()
        scheduleAutosave()
    }

    /// Calcula em uma única passada os alertas de colisão por UUID, contagem ativa e IDs filtrados.
    private static func computeDerivedCache(
        entries: [VocabularyEntry],
        searchText: String,
        contextFilter: ContextFilter,
        statusFilter: StatusFilter
    ) -> DerivedCache {
        let query = normalizeSearch(searchText.trimmingCharacters(in: .whitespacesAndNewlines))
        var warningsByID: [UUID: VocabularyCollisionWarning] = [:]
        var enabledWarningCount = 0
        var filteredIDs: [UUID] = []
        filteredIDs.reserveCapacity(entries.count)

        for entry in entries {
            let warning = PTBRVocabularyGuard.globalCollisionWarning(
                forTerm: entry.term,
                aliases: entry.aliases,
                context: entry.context
            )
            if let warning {
                warningsByID[entry.id] = warning
                if entry.isEnabled {
                    enabledWarningCount += 1
                }
            }

            switch contextFilter {
            case .all: break
            case .global: if entry.context != .global { continue }
            case .dev: if entry.context != .dev { continue }
            }

            switch statusFilter {
            case .all: break
            case .enabled: if !entry.isEnabled { continue }
            case .disabled: if entry.isEnabled { continue }
            case .warnings:
                guard entry.isEnabled, warning != nil else { continue }
            }

            if !query.isEmpty {
                let matchesTerm = normalizeSearch(entry.term).contains(query)
                let matchesAlias = entry.aliases.contains { normalizeSearch($0).contains(query) }
                guard matchesTerm || matchesAlias else { continue }
            }

            filteredIDs.append(entry.id)
        }

        return DerivedCache(
            warningsByID: warningsByID,
            enabledWarningCount: enabledWarningCount,
            filteredEntryIDs: filteredIDs
        )
    }

    /// Cria a entrada a partir do modal: entra no TOPO da lista (visível de
    /// imediato) e limpa a busca para o termo novo não nascer filtrado.
    private func addEntryFromSheet(
        term: String,
        aliases: [String],
        weight: Float,
        context: VocabularyEntryContext
    ) {
        searchText = ""
        store.addEntry(term: term, aliases: aliases, weight: weight, context: context, prepend: true)
        markEntriesMutated()
    }

    /// Dispara uma nova janela de debounce — `.task(id:)` reinicia com o token novo.
    private func scheduleAutosave() {
        autosaveToken &+= 1
    }

    /// Persiste no disco e reaplica o vocabulário no modelo (se estiver pronto).
    private func persistAndReapply() async {
        store.save()
        applyError = nil
        guard appState.isModelReady else { return }
        do {
            try await appState.applyVocabulary()
        } catch {
            applyError = error.localizedDescription
        }
    }
}

// MARK: - Modal de novo termo

/// Modal de criação de termo com todos os campos e validação: "Adicionar" só
/// habilita com termo preenchido — impossível criar entradas em branco.
struct NewVocabularyTermSheet: View {
    let vocabularyStore: VocabularyStore?
    /// Callback com (termo, aliases, peso, contexto) já validados/aparados.
    let onAdd: (String, [String], Float, VocabularyEntryContext) -> Void

    init(
        vocabularyStore: VocabularyStore? = nil,
        onAdd: @escaping (String, [String], Float, VocabularyEntryContext) -> Void
    ) {
        self.vocabularyStore = vocabularyStore
        self.onAdd = onAdd
    }

    @Environment(\.dismiss) private var dismiss

    @State private var term = ""
    @State private var aliasesText = ""
    @State private var weight: Float = 10
    @State private var entryContext: VocabularyEntryContext = .global

    private var trimmedTerm: String {
        term.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var liveCollisionWarning: VocabularyCollisionWarning? {
        guard !trimmedTerm.isEmpty else { return nil }
        return PTBRVocabularyGuard.globalCollisionWarning(
            forTerm: trimmedTerm,
            aliases: VocabularyStore.parseAliasesInput(aliasesText),
            context: entryContext
        )
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    ZSSettingsIcon(systemImage: "text.book.closed.fill", color: .teal, size: 32)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Novo termo")
                            .font(.headline)
                        Text("Entra no biasing do modelo e nas correções do texto transcrito.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 0)
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }

            Section {
                TextField("Termo", text: $term, prompt: Text("ex.: Kubernetes"))
                TextField("Aliases", text: $aliasesText, prompt: Text("erros comuns, separados por vírgula"))
            } footer: {
                Text("Aliases são variações que o modelo confunde — ex.: \"cuber netes, kubernets\". O texto transcrito é corrigido para o termo.")
            }

            Section {
                HStack {
                    Text("Peso")
                    Slider(value: $weight, in: 1...20, step: 1)
                    Text(String(format: "%.0f", weight))
                        .font(.callout.monospacedDigit())
                        .frame(minWidth: 24, alignment: .trailing)
                }

                Picker("Contexto", selection: $entryContext) {
                    ForEach(VocabularyEntryContext.allCases, id: \.self) { context in
                        Text(context.label).tag(context)
                    }
                }
                .pickerStyle(.segmented)

                if let warning = liveCollisionWarning {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(warning.reason)
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Button("Mudar para Apps de dev") {
                                entryContext = .dev
                            }
                            .controlSize(.small)
                        }
                    }
                }
            } footer: {
                Text("Em \"Apps de dev\", o termo só é aplicado ditando em terminal, IDE ou app de IA.")
            }

            Section {
                HStack {
                    Spacer()

                    Button("Cancelar", role: .cancel) {
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)

                    Button("Adicionar") {
                        onAdd(
                            trimmedTerm,
                            VocabularyStore.parseAliasesInput(aliasesText),
                            weight,
                            entryContext
                        )
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmedTerm.isEmpty)
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }
        }
        .formStyle(.grouped)
        .zsAppSurface()
        .frame(width: 440, height: 440)
    }
}
