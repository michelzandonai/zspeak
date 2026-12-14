import SwiftUI
import AVFoundation

/// Delegate para resetar o estado de reprodução assim que o `AVAudioPlayer` termina.
private final class HistoryAudioPlayerDelegate: NSObject, AVAudioPlayerDelegate, @unchecked Sendable {
    let onFinish: @Sendable () -> Void

    init(onFinish: @escaping @Sendable () -> Void) {
        self.onFinish = onFinish
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        onFinish()
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        onFinish()
    }
}

/// Tela de histórico de transcrições
struct HistoryView: View {
    let store: TranscriptionStore

    @Environment(AppState.self) private var appState: AppState?
    @Environment(VocabularyStore.self) private var vocabularyStore: VocabularyStore?
    @Environment(BenchmarkStore.self) private var benchmarkStore: BenchmarkStore?

    @State private var audioPlayer: AVAudioPlayer?
    @State private var audioPlayerDelegate: HistoryAudioPlayerDelegate?
    @State private var playingRecordId: UUID?
    @State private var expandedRecordId: UUID?
    @State private var recordToDelete: TranscriptionRecord?
    @State private var hoveredRecordId: UUID?
    @State private var copiedRecordId: UUID?
    @State private var retranscribingRecordId: UUID?
    @State private var feedbackMessage: String?
    @State private var feedbackIsError: Bool = false
    @State private var recordForVocabularyCorrection: TranscriptionRecord?
    @State private var recordForBenchmarkPromotion: TranscriptionRecord?
    @State private var searchText: String = ""
    @State private var originFilter: OriginFilter = .all
    // Paginação: carrega em blocos para não travar a UI com históricos grandes
    @State private var visibleCount: Int = 50

    private enum OriginFilter: String, CaseIterable, Identifiable {
        case all
        case local
        case mobile
        case file

        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: return "Todas"
            case .local: return "Computador"
            case .mobile: return "Mobile"
            case .file: return "Arquivos"
            }
        }
    }

    private let pageSize: Int = 50

    // MARK: - Agrupamento

    /// Grupos fixos, na ordem de exibição. Usado como chave estável das sections.
    private enum DateGroup: Int, CaseIterable, Identifiable {
        case today = 0
        case yesterday
        case thisWeek
        case older

        var id: Int { rawValue }

        var title: String {
            switch self {
            case .today: return "Hoje"
            case .yesterday: return "Ontem"
            case .thisWeek: return "Esta semana"
            case .older: return "Mais antigos"
            }
        }

        static func classify(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> DateGroup {
            if calendar.isDateInToday(date) { return .today }
            if calendar.isDateInYesterday(date) { return .yesterday }
            // "Esta semana" = últimos 7 dias (não semana do calendário), excluindo hoje/ontem já tratados.
            if let sevenDaysAgo = calendar.date(byAdding: .day, value: -7, to: now),
               date >= sevenDaysAgo {
                return .thisWeek
            }
            return .older
        }
    }

    // MARK: - Filtragem + agrupamento derivados

    /// Normaliza string para busca diacritic-insensitive + case-insensitive.
    private func normalize(_ s: String) -> String {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "pt-BR"))
    }

    /// Registros após aplicar origem e busca (inclui texto, app destino e dispositivo).
    /// Mantém ordem original (mais recente primeiro).
    private var filteredRecords: [TranscriptionRecord] {
        let byOrigin = store.records.filter { record in
            switch originFilter {
            case .all: return true
            case .local: return record.origin == .local
            case .mobile: return record.origin == .mobile
            case .file: return record.origin == .file
            }
        }
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return byOrigin }
        let needle = normalize(q)
        return byOrigin.filter {
            normalize($0.text).contains(needle)
                || ($0.targetAppName.map { normalize($0).contains(needle) } ?? false)
                || ($0.deviceName.map { normalize($0).contains(needle) } ?? false)
        }
    }

    private func groupedVisibleRecords(_ filtered: [TranscriptionRecord]) -> [(group: DateGroup, records: [TranscriptionRecord])] {
        var buckets: [DateGroup: [TranscriptionRecord]] = [:]
        for r in filtered.prefix(visibleCount) {
            buckets[DateGroup.classify(r.timestamp), default: []].append(r)
        }
        return DateGroup.allCases.compactMap { g in
            guard let records = buckets[g], !records.isEmpty else { return nil }
            return (g, records)
        }
    }

    // MARK: - Body

    var body: some View {
        Form {
            if store.requiresRecovery {
                Section {
                    Label("Histórico protegido", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    Text("Não foi possível abrir o índice. Os arquivos foram preservados. Novos textos ficam apenas nesta sessão. Copie-os antes de fechar o app e recupere o índice antes de reabrir.")
                    Button("Abrir pasta do histórico") { NSWorkspace.shared.open(store.historyDirectory) }
                }
            }
            if store.records.isEmpty && !store.requiresRecovery {
                emptyState
            } else {
                statsSection

                if let feedbackMessage {
                    Section {
                        HStack(spacing: 8) {
                            Image(systemName: feedbackIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                .foregroundStyle(feedbackIsError ? Color.orange : ZSDesign.successAccent)
                            Text(feedbackMessage)
                                .font(.callout)
                                .foregroundStyle(.primary)
                            Spacer()
                            Button {
                                self.feedbackMessage = nil
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Section {
                    Picker("Origem", selection: $originFilter) {
                        ForEach(OriginFilter.allCases) { filter in
                            Text(filter.title).tag(filter)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)

                let filtered = filteredRecords
                let filteredTotal = filtered.count

                if filteredTotal == 0 {
                    Section {
                        ContentUnavailableView.search(text: searchText)
                    }
                } else {
                    ForEach(groupedVisibleRecords(filtered), id: \.group.id) { bucket in
                        Section {
                            ForEach(bucket.records) { record in
                                recordRow(record)
                                    .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8))
                            }
                        } header: {
                            Text(bucket.group.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                    }

                    // Rodapé de paginação: só aparece se houver mais pra mostrar
                    // OU se já estivermos mostrando tudo acima de pageSize (feedback "Mostrando todos")
                    paginationFooter(filteredTotal: filteredTotal)
                }
            }

            HistoryRetentionSection(store: store)
        }
        .formStyle(.grouped)
        .zsAppSurface()
        .navigationTitle("Histórico")
        .navigationSubtitle("Transcrições recentes com áudio, app destino e ações rápidas")
        .searchable(text: $searchText, placement: .toolbar, prompt: "Buscar texto, app ou dispositivo")
        .onDisappear { stopAudio() }
        .onChange(of: store.records.count) { _, newCount in
            // Mantém o contador saudável se o usuário apagar itens
            if visibleCount > newCount {
                visibleCount = max(pageSize, newCount)
            }
        }
        .onChange(of: originFilter) { _, _ in visibleCount = pageSize }
        .onChange(of: searchText) { _, _ in
            // Reset paginação ao mudar busca; hover e expansão seguem vivos.
            visibleCount = pageSize
        }
        .sheet(item: $recordForVocabularyCorrection) { record in
            if let vocabularyStore {
                QuickVocabularyCorrectionSheet(
                    sourceText: record.text,
                    suggestedContext: FocusedAppContext.categories(
                        forBundleID: nil,
                        appName: record.targetAppName
                    ).contains(.dev) ? .dev : .global,
                    vocabularyStore: vocabularyStore
                ) { alias, term, context in
                    applyVocabularyCorrection(alias: alias, term: term, context: context)
                }
            }
        }
        .sheet(item: $recordForBenchmarkPromotion) { record in
            PromoteToBenchmarkSheet(record: record) { reviewedExpectedText, fixtureName in
                promoteRecordToBenchmark(
                    record: record,
                    reviewedExpectedText: reviewedExpectedText,
                    fixtureName: fixtureName
                )
            }
        }
        .alert("Apagar transcrição?", isPresented: .init(
            get: { recordToDelete != nil },
            set: { if !$0 { recordToDelete = nil } }
        )) {
            Button("Cancelar", role: .cancel) { recordToDelete = nil }
            Button("Apagar", role: .destructive) {
                if let record = recordToDelete {
                    stopAudio()
                    store.deleteRecord(record)
                    recordToDelete = nil
                }
            }
        } message: {
            Text("Esta ação não pode ser desfeita.")
        }
    }

    // MARK: - Empty state

    private var emptyState: some View {
        ContentUnavailableView(
            "Nenhuma transcrição",
            systemImage: "text.bubble",
            description: Text(
                "Pressione a tecla de ativação (⌘ direito, por padrão) para começar a falar. " +
                "Cada transcrição ficará salva aqui com áudio e metadados."
            )
        )
    }

    // MARK: - Resumo

    /// Grid de métricas rápidas do histórico: volume total, tempo falado e
    /// atividade de hoje.
    @ViewBuilder
    private var statsSection: some View {
        Section {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
                ZSMetricTile(
                    title: "Transcrições",
                    value: "\(store.records.count)",
                    systemImage: "text.bubble.fill",
                    tone: .info
                )
                ZSMetricTile(
                    title: "Tempo falado",
                    value: formattedTotalDuration,
                    systemImage: "waveform",
                    tone: .accent
                )
                ZSMetricTile(
                    title: "Hoje",
                    value: "\(todayCount)",
                    systemImage: "sun.max.fill",
                    tone: .warning
                )
                ZSMetricTile(
                    title: "Mobile",
                    value: "\(mobileCount)",
                    systemImage: "iphone",
                    tone: .success
                )
            }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        }
    }

    private var todayCount: Int {
        store.records.filter { Calendar.current.isDateInToday($0.timestamp) }.count
    }

    private var mobileCount: Int {
        store.records.filter { $0.origin == .mobile }.count
    }

    /// Duração somada de todas as gravações, em formato humano curto.
    private var formattedTotalDuration: String {
        let total = store.records.reduce(0) { $0 + $1.duration }
        if total < 60 { return String(format: "%.0fs", total) }
        let minutes = Int(total) / 60
        if minutes < 60 { return "\(minutes) min" }
        return "\(minutes / 60)h \(minutes % 60)min"
    }

    // MARK: - Rodapé de paginação

    @ViewBuilder
    private func paginationFooter(filteredTotal: Int) -> some View {
        let shown = min(visibleCount, filteredTotal)
        // Esconde se a lista cabe inteira dentro de uma página
        if filteredTotal > pageSize {
            Section {
                HStack {
                    if shown < filteredTotal {
                        let next = min(pageSize, filteredTotal - shown)
                        Button("Mostrar próximos \(next)") {
                            visibleCount += pageSize
                        }
                        .buttonStyle(.borderless)
                        Spacer()
                    } else {
                        Text("Mostrando todos (\(filteredTotal))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                }
            }
        }
    }

    // MARK: - Linha compacta de cada registro

    @ViewBuilder
    private func recordRow(_ record: TranscriptionRecord) -> some View {
        let isExpanded = expandedRecordId == record.id
        let isHovered = hoveredRecordId == record.id
        let isPlaying = playingRecordId == record.id

        HStack(alignment: .top, spacing: 10) {
            // Play/stop circular em destaque quando o registro tem áudio
            if record.audioFileName != nil {
                Button {
                    if isPlaying {
                        stopAudio()
                    } else {
                        playAudio(for: record)
                    }
                } label: {
                    Image(systemName: isPlaying ? "stop.circle.fill" : "play.circle.fill")
                        .font(.system(size: 26))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(isPlaying ? Color.red : Color.accentColor)
                }
                .buttonStyle(.plain)
                .help(isPlaying ? "Parar áudio" : "Ouvir áudio")
                .accessibilityLabel(isPlaying ? "Parar áudio" : "Ouvir áudio")
            } else {
                Image(systemName: "text.alignleft")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .frame(width: 26, height: 26)
            }

            VStack(alignment: .leading, spacing: 4) {
                // Texto principal selecionável (clique duplo ou botão expande)
                Text(record.text)
                    .lineLimit(isExpanded ? nil : 3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            expandedRecordId = isExpanded ? nil : record.id
                        }
                    }

                if record.text.count > 140 {
                    Button(isExpanded ? "Mostrar menos" : "Mostrar tudo") {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            expandedRecordId = isExpanded ? nil : record.id
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(ZSDesign.accent)
                }

                // Badge "Corrigido de" — caption2, opacidade 0.7
                if let sourceID = record.sourceRecordID,
                   let original = store.recordsByID[sourceID] {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.uturn.backward")
                        Text("Corrigido de: \(original.text.prefix(40))\(original.text.count > 40 ? "…" : "")")
                            .lineLimit(1)
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .opacity(0.7)
                }

                // Metadata + ações na mesma linha compacta
                HStack(spacing: 8) {
                    metadataLine(record)
                    Spacer(minLength: 8)
                    actionButtons(record)
                        .opacity(isHovered ? 1 : 0.55)
                }
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 4)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isHovered ? Color.primary.opacity(0.06) : Color.clear)
        )
        .overlay(alignment: .bottom) {
            // Separador sutil; não aparece no hover pra reforçar o destaque
            Divider().opacity(isHovered ? 0 : 0.4)
        }
        .onHover { hovering in
            hoveredRecordId = hovering ? record.id : (hoveredRecordId == record.id ? nil : hoveredRecordId)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel(for: record))
    }

    // MARK: - Metadata compacta

    @ViewBuilder
    private func metadataLine(_ record: TranscriptionRecord) -> some View {
        HStack(spacing: 10) {
            if record.origin == .mobile {
                Label(record.deviceName ?? "Mobile", systemImage: "iphone")
                    .foregroundStyle(ZSDesign.accent)
                    .lineLimit(1)
            } else if record.origin == .file {
                Label("Arquivo", systemImage: "waveform.badge.plus")
                    .foregroundStyle(ZSDesign.successAccent)
                    .lineLimit(1)
            }
            Label(formattedTimestamp(record.timestamp), systemImage: "clock")
            Label(String(format: "%.1fs", record.duration), systemImage: "waveform")
            if let app = record.targetAppName {
                Label(app, systemImage: "app")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }

    // MARK: - Botões de ação

    @ViewBuilder
    private func actionButtons(_ record: TranscriptionRecord) -> some View {
        let isCopied = copiedRecordId == record.id
        let isRetranscribing = retranscribingRecordId == record.id

        HStack(spacing: 8) {
            Button {
                copyRecordText(record)
            } label: {
                if isCopied {
                    Label("Copiado", systemImage: "checkmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ZSDesign.successAccent)
                } else {
                    Image(systemName: "doc.on.doc")
                }
            }
            .help("Copiar texto")
            .accessibilityLabel("Copiar texto da transcrição")

            if vocabularyStore != nil {
                Button {
                    recordForVocabularyCorrection = record
                } label: {
                    Image(systemName: "text.book.closed")
                }
                .help("Corrigir no Vocabulário")
                .accessibilityLabel("Corrigir termo no vocabulário")
            }

            if record.audioFileName != nil, appState != nil {
                Button {
                    retranscribeRecord(record)
                } label: {
                    if isRetranscribing {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(retranscribingRecordId != nil)
                .help("Re-transcrever com vocabulário atual")
                .accessibilityLabel("Re-transcrever áudio salvo")
            }

            if let appState {
                Button {
                    applyLLMToRecord(record, using: appState)
                } label: {
                    Image(systemName: "sparkles")
                }
                .disabled(appState.isApplyingPrompt)
                .help("Aplicar prompt LLM (copia resultado para o clipboard)")
                .accessibilityLabel("Aplicar prompt LLM nesta transcrição")
            }

            if record.audioFileName != nil, benchmarkStore != nil {
                Button {
                    recordForBenchmarkPromotion = record
                } label: {
                    Image(systemName: "gauge.with.needle")
                }
                .help("Promover para Benchmark (com revisão do gabarito)")
                .accessibilityLabel("Promover transcrição para benchmark")
            }

            Button(role: .destructive) {
                recordToDelete = record
            } label: {
                Image(systemName: "trash")
            }
            .help("Apagar transcrição")
            .accessibilityLabel("Apagar transcrição")
        }
        .buttonStyle(.borderless)
        .font(.callout)
    }

    // MARK: - Ações de produtividade

    private func copyRecordText(_ record: TranscriptionRecord) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(record.text, forType: .string)
        copiedRecordId = record.id
        let targetID = record.id
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.6))
            if copiedRecordId == targetID {
                copiedRecordId = nil
            }
        }
    }

    private func applyVocabularyCorrection(alias: String, term: String, context: VocabularyEntryContext) {
        guard let vocabularyStore else { return }
        let aliases = alias.isEmpty ? [] : [alias]
        vocabularyStore.addEntry(term: term, aliases: aliases, context: context, prepend: true)
        showFeedback("Vocabulário atualizado: \(alias.isEmpty ? term : "\"\(alias)\" → \"\(term)\"")", isError: false)
        Task {
            try? await appState?.applyVocabulary()
        }
    }

    private func retranscribeRecord(_ record: TranscriptionRecord) {
        guard let appState, retranscribingRecordId == nil else { return }
        retranscribingRecordId = record.id
        Task { @MainActor in
            defer { retranscribingRecordId = nil }
            do {
                let updated = try await appState.retranscribeHistoryRecord(record)
                showFeedback("Re-transcrito e copiado (\(updated.count) chars).", isError: false)
            } catch {
                showFeedback("Falha ao re-transcrever: \(ErrorMapper.friendlyMessage(for: error))", isError: true)
            }
        }
    }

    private func applyLLMToRecord(_ record: TranscriptionRecord, using appState: AppState) {
        // Usa `applyPromptToFileText`: nunca chama `replaceLastPaste` (apenas copia ao clipboard).
        appState.applyPromptToFileText(record.text, sourceRecordID: record.id)
        showFeedback("Aplicando prompt LLM… o resultado será copiado ao clipboard e salvo no histórico.", isError: false)
    }

    private func promoteRecordToBenchmark(
        record: TranscriptionRecord,
        reviewedExpectedText: String,
        fixtureName: String
    ) {
        guard let benchmarkStore else { return }
        let promoted = benchmarkStore.promoteFromHistory(
            record: record,
            historyStore: store,
            reviewedExpectedText: reviewedExpectedText,
            name: fixtureName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : fixtureName
        )
        if promoted != nil {
            showFeedback("Fixture revisada adicionada ao Benchmark.", isError: false)
        } else {
            showFeedback("Não foi possível promover para Benchmark (WAV ausente).", isError: true)
        }
    }

    private func showFeedback(_ message: String, isError: Bool) {
        feedbackMessage = message
        feedbackIsError = isError
    }

    // MARK: - Player de áudio

    private func playAudio(for record: TranscriptionRecord) {
        guard let url = store.audioURL(for: record) else { return }
        stopAudio()
        guard let player = try? AVAudioPlayer(contentsOf: url) else { return }
        let targetID = record.id
        let delegate = HistoryAudioPlayerDelegate {
            Task { @MainActor in
                if playingRecordId == targetID {
                    stopAudio()
                }
            }
        }
        player.delegate = delegate
        audioPlayerDelegate = delegate
        audioPlayer = player
        playingRecordId = record.id
        if !player.play() {
            stopAudio()
        }
    }

    private func stopAudio() {
        audioPlayer?.delegate = nil
        audioPlayer?.stop()
        audioPlayer = nil
        audioPlayerDelegate = nil
        playingRecordId = nil
    }

    // MARK: - Formatação

    private func formattedTimestamp(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "pt-BR")
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    private func accessibilityLabel(for record: TranscriptionRecord) -> String {
        let snippet = record.text.count > 120
            ? "\(record.text.prefix(120))…"
            : record.text
        let app = record.targetAppName.map { ", em \($0)" } ?? ""
        return "Transcrição de \(formattedTimestamp(record.timestamp)), " +
               "\(String(format: "%.1f", record.duration)) segundos\(app). \(snippet)"
    }
}

// MARK: - Sheet rápida: Corrigir no Vocabulário (1 clique)

/// Fluxo rápido "alias errado → termo correto" com merge automático em `VocabularyStore.addEntry`
/// e alerta de colisão PT-BR ao vivo para entradas `.global`.
struct QuickVocabularyCorrectionSheet: View {
    let sourceText: String
    let suggestedContext: VocabularyEntryContext
    let vocabularyStore: VocabularyStore
    let onSave: (_ alias: String, _ term: String, _ context: VocabularyEntryContext) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var wrongText: String = ""
    @State private var correctTerm: String = ""
    @State private var context: VocabularyEntryContext

    init(
        sourceText: String,
        suggestedContext: VocabularyEntryContext = .global,
        vocabularyStore: VocabularyStore,
        onSave: @escaping (_ alias: String, _ term: String, _ context: VocabularyEntryContext) -> Void
    ) {
        self.sourceText = sourceText
        self.suggestedContext = suggestedContext
        self.vocabularyStore = vocabularyStore
        self.onSave = onSave
        _context = State(initialValue: suggestedContext)
    }

    private var trimmedAlias: String { wrongText.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedTerm: String { correctTerm.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var warning: VocabularyCollisionWarning? {
        guard !trimmedTerm.isEmpty else { return nil }
        return vocabularyStore.collisionWarning(
            for: trimmedTerm,
            aliases: trimmedAlias.isEmpty ? [] : [trimmedAlias],
            context: context
        )
    }

    private var existingMatch: VocabularyEntry? {
        guard !trimmedTerm.isEmpty else { return nil }
        let key = PTBRVocabularyGuard.normalized(trimmedTerm)
        return vocabularyStore.entries.first {
            PTBRVocabularyGuard.normalized($0.term) == key
        }
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    ZSSettingsIcon(systemImage: "text.book.closed.fill", color: .teal, size: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Corrigir no Vocabulário")
                            .font(.headline)
                        Text("Se o termo já existir, o novo alias será mesclado sem duplicar.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }

            if !sourceText.isEmpty {
                Section("Trecho da transcrição (selecione para copiar)") {
                    Text(sourceText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(4)
                }
            }

            Section {
                TextField("Como veio errado (alias)", text: $wrongText, prompt: Text("ex.: WeSpeaker ou Clot Code"))
                TextField("Como deveria ser (termo)", text: $correctTerm, prompt: Text("ex.: zspeak ou Claude Code"))
            } footer: {
                if let match = existingMatch {
                    Text("O termo \"\(match.term)\" já existe — o alias será mesclado automaticamente.")
                        .foregroundStyle(ZSDesign.successAccent)
                } else {
                    Text("Informe o trecho reconhecido errado e a grafia correta desejada.")
                }
            }

            Section {
                Picker("Contexto", selection: $context) {
                    ForEach(VocabularyEntryContext.allCases, id: \.self) { item in
                        Text(item.label).tag(item)
                    }
                }
                .pickerStyle(.segmented)

                if let warning {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(warning.reason)
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Button("Usar em Apps de dev") {
                                context = .dev
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }

            Section {
                HStack {
                    Spacer()
                    Button("Cancelar", role: .cancel) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    Button("Salvar correção") {
                        onSave(trimmedAlias, trimmedTerm, context)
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
        .frame(width: 460, height: 460)
    }
}

// MARK: - Sheet de promoção para Benchmark com revisão obrigatória do gabarito

private struct PromoteToBenchmarkSheet: View {
    let record: TranscriptionRecord
    let onConfirm: (_ reviewedExpectedText: String, _ name: String) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var fixtureName: String
    @State private var expectedText: String
    @State private var confirmedReview: Bool = false

    init(
        record: TranscriptionRecord,
        onConfirm: @escaping (_ reviewedExpectedText: String, _ name: String) -> Void
    ) {
        self.record = record
        self.onConfirm = onConfirm
        let defaultName = String(record.text.prefix(40))
        _fixtureName = State(initialValue: defaultName)
        _expectedText = State(initialValue: record.text)
    }

    private var canPromote: Bool {
        confirmedReview && !expectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    ZSSettingsIcon(systemImage: "gauge.with.needle", color: .orange, size: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Promover para Benchmark")
                            .font(.headline)
                        Text("Revise e corrija o texto esperado antes de gravá-lo como gabarito.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }

            Section("Nome da fixture") {
                TextField("Nome", text: $fixtureName)
            }

            Section("Texto esperado (gabarito revisado)") {
                TextEditor(text: $expectedText)
                    .font(.body)
                    .frame(minHeight: 110)

                Toggle("Confirmo que revisei o texto esperado acima", isOn: $confirmedReview)
            }

            Section {
                HStack {
                    Spacer()
                    Button("Cancelar", role: .cancel) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    Button("Promover como Revisada") {
                        onConfirm(
                            expectedText.trimmingCharacters(in: .whitespacesAndNewlines),
                            fixtureName
                        )
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canPromote)
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }
        }
        .formStyle(.grouped)
        .zsAppSurface()
        .frame(width: 480, height: 420)
    }
}

/// Mantém a seleção anterior até haver confirmação dos itens que sairão do Mac.
struct HistoryRetentionSection: View {
    let store: TranscriptionStore?
    var inGeneral = false
    @AppStorage(TranscriptionStoreRetention.limitKey) private var texts = TranscriptionStoreRetention.defaultLimit
    @AppStorage(TranscriptionStoreRetention.audioLimitKey) private var audio = TranscriptionStoreRetention.defaultAudioLimit
    @State private var pending: TranscriptionStore.RetentionChange?
    @State private var historyChanged = false

    var body: some View {
        Section {
            Picker(selection: Binding(get: { texts }, set: { propose(text: $0) })) {
                ForEach(TranscriptionStoreRetention.options, id: \.self) { value in
                    Text(TranscriptionStoreRetention.label(for: value)).tag(value)
                }
            } label: {
                ZSRowLabel(inGeneral ? "Histórico de texto" : "Manter histórico de texto",
                           systemImage: inGeneral ? "text.bubble.fill" : "internaldrive.fill",
                           color: inGeneral ? .cyan : .gray)
            }
            Picker(selection: Binding(get: { audio }, set: { propose(audio: $0) })) {
                ForEach(TranscriptionStoreRetention.audioOptions, id: \.self) { value in
                    Text(TranscriptionStoreRetention.audioLabel(for: value)).tag(value)
                }
            } label: {
                ZSRowLabel(inGeneral ? "Áudios WAV salvos" : "Manter áudios WAV",
                           systemImage: "waveform.circle.fill", color: .purple)
            }
            if let limit = store?.pendingRemoteRetention {
                Text("Outro aparelho alterou o limite para \(limit) textos. O histórico deste Mac foi mantido.")
                HStack {
                    Button("Revisar alteração") { propose(text: limit) }
                    Button("Manter limite atual") { store?.dismissRemoteRetention() }
                }
            }
            if historyChanged {
                Text("O histórico mudou. Escolha o limite novamente para revisar os itens afetados.")
                    .foregroundStyle(.orange)
            }
        } header: {
            Text(inGeneral ? "Retenção e armazenamento" : "Retenção")
        } footer: {
            Text("Reduzir o histórico de texto também remove os áudios associados. O limite de áudio preserva os textos.")
        }
        .disabled(store == nil || store?.requiresRecovery == true)
        .alert("Reduzir o histórico deste Mac?", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), presenting: pending) { choice in
            Button("Cancelar", role: .cancel) {}
            Button("Apagar itens", role: .destructive) {
                historyChanged = store?.confirmRetention(choice) != true
            }
        } message: { choice in
            Text("Serão removidos \(choice.textIDs.count) registros de texto e \(choice.audioNames.count) arquivos de áudio deste Mac. A remoção não pode ser desfeita.")
        }
    }

    private func propose(text: Int? = nil, audio: Int? = nil) {
        guard let store else { return }
        historyChanged = false
        let choice = store.retentionImpact(text: text, audio: audio)
        if choice.requiresConfirmation { pending = choice }
        else { store.confirmRetention(choice) }
    }
}
