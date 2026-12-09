import SwiftUI

private enum VocabPalette {
    static let background = Color(red: 0x09 / 255.0, green: 0x0D / 255.0, blue: 0x14 / 255.0)
    static let card = Color(red: 0x10 / 255.0, green: 0x17 / 255.0, blue: 0x22 / 255.0)
    static let cardElevated = Color(red: 0x14 / 255.0, green: 0x1D / 255.0, blue: 0x2B / 255.0)
    static let cardBorder = Color.white.opacity(0.08)
}

/// Gerenciador completo de vocabulário customizado no app iOS (CRUD + restauração de padrões).
struct VocabularyManagerView: View {
    @Environment(\.dismiss) private var dismiss
    let store: IOSVocabularyStore
    let startWithAddSheet: Bool

    @State private var searchText = ""
    @State private var showAddEditor = false
    @State private var editingEntry: IOSVocabularyEntry?
    @State private var restoreInfoMessage: String?

    init(store: IOSVocabularyStore, startWithAddSheet: Bool = false) {
        self.store = store
        self.startWithAddSheet = startWithAddSheet
    }

    private var filteredEntries: [IOSVocabularyEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return store.entries }
        return store.entries.filter { entry in
            entry.term.localizedCaseInsensitiveContains(query)
                || entry.aliases.contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if let restoreInfoMessage {
                    Section {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                            Text(restoreInfoMessage)
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.9))
                        }
                        .listRowBackground(Color.green.opacity(0.14))
                    }
                }

                Section {
                    ForEach(filteredEntries) { entry in
                        HStack(spacing: 12) {
                            Button {
                                editingEntry = entry
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(entry.term)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(entry.isEnabled ? .white : .white.opacity(0.45))

                                    if !entry.aliases.isEmpty {
                                        Text("Aliases: \(entry.aliases.joined(separator: ", "))")
                                            .font(.caption)
                                            .foregroundStyle(.white.opacity(0.58))
                                            .lineLimit(2)
                                    } else {
                                        Text("Sem aliases (apenas termo)")
                                            .font(.caption2)
                                            .foregroundStyle(.white.opacity(0.38))
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Toggle(
                                "",
                                isOn: Binding(
                                    get: { entry.isEnabled },
                                    set: { _ in store.toggleEntry(id: entry.id) }
                                )
                            )
                            .labelsHidden()
                            .tint(.blue)
                        }
                        .listRowBackground(VocabPalette.card)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                store.deleteEntry(id: entry.id)
                            } label: {
                                Label("Excluir", systemImage: "trash")
                            }
                        }
                    }
                } header: {
                    Text("\(store.activeCount) de \(store.entries.count) termos ativos")
                } footer: {
                    Text("Toque em um termo para editar ou adicione variações fonéticas separadas por vírgula (ex.: z peak → zspeak).")
                }
            }
            .scrollContentBackground(.hidden)
            .background(VocabPalette.background.ignoresSafeArea())
            .navigationTitle("Vocabulário")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "Buscar termo ou alias")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Fechar") {
                        dismiss()
                    }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Menu {
                        Button {
                            let added = store.restoreMissingDefaults()
                            restoreInfoMessage = added > 0
                                ? "\(added) termo(s) padrão restaurado(s)."
                                : "Todos os termos padrão já estão presentes."
                        } label: {
                            Label("Restaurar termos padrão", systemImage: "arrow.counterclockwise")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }

                    Button {
                        showAddEditor = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Adicionar termo")
                }
            }
            .onAppear {
                if startWithAddSheet {
                    showAddEditor = true
                }
            }
            .sheet(isPresented: $showAddEditor) {
                VocabularyEntryEditorSheet(
                    title: "Novo termo",
                    initialTerm: "",
                    initialAliases: "",
                    initialEnabled: true,
                    showEnabledToggle: false
                ) { term, aliasesText, _ in
                    store.addEntry(term: term, aliasesText: aliasesText, prepend: true)
                }
            }
            .sheet(item: $editingEntry) { entry in
                VocabularyEntryEditorSheet(
                    title: "Editar termo",
                    initialTerm: entry.term,
                    initialAliases: entry.aliases.joined(separator: ", "),
                    initialEnabled: entry.isEnabled,
                    showEnabledToggle: true
                ) { term, aliasesText, isEnabled in
                    store.updateEntry(id: entry.id, term: term, aliasesText: aliasesText, isEnabled: isEnabled)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

private struct VocabularyEntryEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let showEnabledToggle: Bool
    let onSave: (String, String, Bool) -> Void

    @State private var term: String
    @State private var aliasesText: String
    @State private var isEnabled: Bool

    init(
        title: String,
        initialTerm: String,
        initialAliases: String,
        initialEnabled: Bool,
        showEnabledToggle: Bool,
        onSave: @escaping (String, String, Bool) -> Void
    ) {
        self.title = title
        self.showEnabledToggle = showEnabledToggle
        self.onSave = onSave
        _term = State(initialValue: initialTerm)
        _aliasesText = State(initialValue: initialAliases)
        _isEnabled = State(initialValue: initialEnabled)
    }

    private var canSave: Bool {
        !term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Termo final") {
                    TextField("Ex.: zspeak, Kubernetes, git pull", text: $term)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                .listRowBackground(VocabPalette.card)

                Section {
                    TextField("Ex.: z peak, z speak, zespik", text: $aliasesText, axis: .vertical)
                        .lineLimit(2...4)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Como o modelo pode ouvir (aliases)")
                } footer: {
                    Text("Separe múltiplas variações por vírgula. Cada alias será substituído automaticamente pelo termo final.")
                }
                .listRowBackground(VocabPalette.card)

                if showEnabledToggle {
                    Section {
                        Toggle("Termo ativo", isOn: $isEnabled)
                            .tint(.blue)
                    }
                    .listRowBackground(VocabPalette.card)
                }
            }
            .scrollContentBackground(.hidden)
            .background(VocabPalette.background.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancelar") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Salvar") {
                        onSave(term, aliasesText, isEnabled)
                        dismiss()
                    }
                    .disabled(!canSave)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
