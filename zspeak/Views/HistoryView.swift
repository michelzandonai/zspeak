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
    // Caches derivados para evitar varrer/normalizar o histórico inteiro a cada render.
    @State private var cachedMetrics: CachedMetrics
    @State private var cachedFilteredTotal: Int
    @State private var cachedGroups: [(group: DateGroup, records: [TranscriptionRecord])]

    struct CachedMetrics: Equatable {
        let totalCount: Int
        let todayCount: Int
        let mobileCount: Int
        let formattedTotalDuration: String
    }

    init(store: TranscriptionStore) {
        self.store = store
        let initialMetrics = Self.computeMetrics(records: store.records)
        let initialFiltered = Self.filterRecords(store.records, originFilter: .all, searchText: "")
        let initialGroups = Self.groupRecords(initialFiltered, visibleCount: 50)
        _cachedMetrics = State(initialValue: initialMetrics)
        _cachedFilteredTotal = State(initialValue: initialFiltered.count)
        _cachedGroups = State(initialValue: initialGroups)
    }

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
    private static func normalize(_ s: String) -> String {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "pt-BR"))
    }

    /// Token compacto para invalidar caches em adições, exclusões ou edições externas.
    private var recordsRevisionToken: Int {
        var hasher = Hasher()
        hasher.combine(store.records.count)
        for record in store.records {
            hasher.combine(record.id)
            hasher.combine(record.updatedAt)
            hasher.combine(record.text.count)
            hasher.combine(record.audioFileName)
        }
        return hasher.finalize()
    }

    private func refreshDerivedCache(includeMetrics: Bool = true) {
        if includeMetrics {
            cachedMetrics = Self.computeMetrics(records: store.records)
        }
        let filtered = Self.filterRecords(store.records, originFilter: originFilter, searchText: searchText)
        cachedFilteredTotal = filtered.count
        cachedGroups = Self.groupRecords(filtered, visibleCount: visibleCount)
    }

    /// Calcula métricas globais em uma única passada sobre `records`.
    private static func computeMetrics(records: [TranscriptionRecord], calendar: Calendar = .current) -> CachedMetrics {
        var today = 0
        var mobile = 0
        var totalDuration: TimeInterval = 0
        for record in records {
            if calendar.isDateInToday(record.timestamp) { today += 1 }
            if record.origin == .mobile { mobile += 1 }
            totalDuration += record.duration
        }
        return CachedMetrics(
            totalCount: records.count,
            todayCount: today,
            mobileCount: mobile,
            formattedTotalDuration: formatTotalDuration(totalDuration)
        )
    }

    /// Registros após aplicar origem e busca (inclui texto, app destino e dispositivo).
    /// Mantém ordem original (mais recente primeiro).
    private static func filterRecords(
        _ records: [TranscriptionRecord],
        originFilter: OriginFilter,
        searchText: String
    ) -> [TranscriptionRecord] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let needle = q.isEmpty ? nil : normalize(q)
        return records.filter { record in
            switch originFilter {
            case .all: break
            case .local: if record.origin != .local { return false }
            case .mobile: if record.origin != .mobile { return false }
            case .file: if record.origin != .file { return false }
            }
            guard let needle else { return true }
            return normalize(record.text).contains(needle)
                || (record.targetAppName.map { normalize($0).contains(needle) } ?? false)
                || (record.deviceName.map { normalize($0).contains(needle) } ?? false)
        }
    }

    private static func groupRecords(
        _ filtered: [TranscriptionRecord],
        visibleCount: Int,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [(group: DateGroup, records: [TranscriptionRecord])] {
        var buckets: [DateGroup: [TranscriptionRecord]] = [:]
        for r in filtered.prefix(visibleCount) {
            buckets[DateGroup.classify(r.timestamp, now: now, calendar: calendar), default: []].append(r)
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
                            .accessibilityLabel("Fechar aviso")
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

                if cachedFilteredTotal == 0 {
                    Section {
                        ContentUnavailableView.search(text: searchText)
                    }
                } else {
                    ForEach(cachedGroups, id: \.group.id) { bucket in
                        Section {
                            ForEach(bucket.records) { record in
                                let originalText = record.sourceRecordID.flatMap { store.recordsByID[$0]?.text }
                                HistoryRecordRow(
                                    record: record,
                                    originalText: originalText,
                                    isExpanded: expandedRecordId == record.id,
                                    isPlaying: playingRecordId == record.id,
                                    isCopied: copiedRecordId == record.id,
                                    isRetranscribing: retranscribingRecordId == record.id,
                                    isAnyRetranscribing: retranscribingRecordId != nil,
                                    canCorrectVocabulary: vocabularyStore != nil,
                                    canRetranscribe: record.audioFileName != nil && appState != nil,
                                    canApplyLLM: appState != nil,
                                    isApplyingPrompt: appState?.isApplyingPrompt ?? false,
                                    canPromoteToBenchmark: record.audioFileName != nil && benchmarkStore != nil,
                                    onTogglePlay: {
                                        if playingRecordId == record.id {
                                            stopAudio()
                                        } else {
                                            playAudio(for: record)
                                        }
                                    },
                                    onToggleExpand: {
                                        withAnimation(.easeInOut(duration: 0.15)) {
                                            expandedRecordId = expandedRecordId == record.id ? nil : record.id
                                        }
                                    },
                                    onCopy: { copyRecordText(record) },
                                    onCorrectVocabulary: { recordForVocabularyCorrection = record },
                                    onRetranscribe: { retranscribeRecord(record) },
                                    onApplyLLM: {
                                        if let appState {
                                            applyLLMToRecord(record, using: appState)
                                        }
                                    },
                                    onPromoteToBenchmark: { recordForBenchmarkPromotion = record },
                                    onDelete: { recordToDelete = record }
                                )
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
                    paginationFooter(filteredTotal: cachedFilteredTotal)
                }
            }

            HistoryRetentionSection(store: store)
        }
        .formStyle(.grouped)
        .zsAppSurface()
        .navigationTitle("Histórico")
        .navigationSubtitle("Transcrições recentes com áudio, app destino e ações rápidas")
        .searchable(text: $searchText, placement: .toolbar, prompt: "Buscar texto, app ou dispositivo")
        .onAppear {
            refreshDerivedCache()
        }
        .onDisappear { stopAudio() }
        .onChange(of: recordsRevisionToken) { _, _ in
            // Mantém o contador saudável se o usuário apagar itens
            if visibleCount > store.records.count {
                visibleCount = max(pageSize, store.records.count)
            }
            refreshDerivedCache()
        }
        .onChange(of: originFilter) { _, _ in
            visibleCount = pageSize
            refreshDerivedCache(includeMetrics: false)
        }
        .onChange(of: searchText) { _, _ in
            // Reset paginação ao mudar busca; expansão segue viva.
            visibleCount = pageSize
            refreshDerivedCache(includeMetrics: false)
        }
        .onChange(of: visibleCount) { _, _ in
            refreshDerivedCache(includeMetrics: false)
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
                    value: "\(cachedMetrics.totalCount)",
                    systemImage: "text.bubble.fill",
                    tone: .info
                )
                ZSMetricTile(
                    title: "Tempo falado",
                    value: cachedMetrics.formattedTotalDuration,
                    systemImage: "waveform",
                    tone: .accent
                )
                ZSMetricTile(
                    title: "Hoje",
                    value: "\(cachedMetrics.todayCount)",
                    systemImage: "sun.max.fill",
                    tone: .warning
                )
                ZSMetricTile(
                    title: "Mobile",
                    value: "\(cachedMetrics.mobileCount)",
                    systemImage: "iphone",
                    tone: .success
                )
            }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        }
    }

    /// Duração somada de todas as gravações, em formato humano curto.
    private static func formatTotalDuration(_ total: TimeInterval) -> String {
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

}

// MARK: - Linha isolada de histórico (evita re-render global no hover)

private struct HistoryRecordRow: View {
    let record: TranscriptionRecord
    let originalText: String?
    let isExpanded: Bool
    let isPlaying: Bool
    let isCopied: Bool
    let isRetranscribing: Bool
    let isAnyRetranscribing: Bool
    let canCorrectVocabulary: Bool
    let canRetranscribe: Bool
    let canApplyLLM: Bool
    let isApplyingPrompt: Bool
    let canPromoteToBenchmark: Bool
    let onTogglePlay: () -> Void
    let onToggleExpand: () -> Void
    let onCopy: () -> Void
    let onCorrectVocabulary: () -> Void
    let onRetranscribe: () -> Void
    let onApplyLLM: () -> Void
    let onPromoteToBenchmark: () -> Void
    let onDelete: () -> Void

    @State private var isHovered = false

    private static let relativeDateFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "pt-BR")
        formatter.unitsStyle = .short
        return formatter
    }()

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if record.audioFileName != nil {
                Button(action: onTogglePlay) {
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
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(record.text)
                    .lineLimit(isExpanded ? nil : 3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2, perform: onToggleExpand)

                if record.text.count > 140 {
                    Button(isExpanded ? "Mostrar menos" : "Mostrar tudo", action: onToggleExpand)
                        .buttonStyle(.plain)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(ZSDesign.accent)
                }

                if let originalText {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.uturn.backward")
                            .accessibilityHidden(true)
                        Text("Corrigido de: \(originalText.prefix(40))\(originalText.count > 40 ? "…" : "")")
                            .lineLimit(1)
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .opacity(0.7)
                }

                HStack(spacing: 8) {
                    metadataLine
                    Spacer(minLength: 8)
                    actionButtons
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
            Divider().opacity(isHovered ? 0 : 0.4)
        }
        .onHover { hovering in
            isHovered = hovering
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(rowAccessibilityLabel)
    }

    private var metadataLine: some View {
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

    private var actionButtons: some View {
        HStack(spacing: 8) {
            Button(action: onCopy) {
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

            if canCorrectVocabulary {
                Button(action: onCorrectVocabulary) {
                    Image(systemName: "text.book.closed")
                }
                .help("Corrigir no Vocabulário")
                .accessibilityLabel("Corrigir termo no vocabulário")
            }

            if canRetranscribe {
                Button(action: onRetranscribe) {
                    if isRetranscribing {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(isAnyRetranscribing)
                .help("Re-transcrever com vocabulário atual")
                .accessibilityLabel("Re-transcrever áudio salvo")
            }

            if canApplyLLM {
                Button(action: onApplyLLM) {
                    Image(systemName: "sparkles")
                }
                .disabled(isApplyingPrompt)
                .help("Aplicar prompt LLM (copia resultado para o clipboard)")
                .accessibilityLabel("Aplicar prompt LLM nesta transcrição")
            }

            if canPromoteToBenchmark {
                Button(action: onPromoteToBenchmark) {
                    Image(systemName: "gauge.with.needle")
                }
                .help("Promover para Benchmark (com revisão do gabarito)")
                .accessibilityLabel("Promover transcrição para benchmark")
            }

            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")
            }
            .help("Apagar transcrição")
            .accessibilityLabel("Apagar transcrição")
        }
        .buttonStyle(.borderless)
        .font(.callout)
    }

    private func formattedTimestamp(_ date: Date) -> String {
        Self.relativeDateFormatter.localizedString(for: date, relativeTo: Date())
    }

    private var rowAccessibilityLabel: String {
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
