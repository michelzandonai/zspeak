import SwiftUI
import AVFoundation
import UniformTypeIdentifiers

/// Delegate para resetar o estado do player quando o áudio da fixture termina.
private final class BenchmarkAudioPlayerDelegate: NSObject, AVAudioPlayerDelegate, @unchecked Sendable {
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

/// Tela de benchmark de transcrição — compara transcrições com ground truth
struct BenchmarkView: View {
    let appState: AppState
    @Bindable var store: BenchmarkStore
    let historyStore: TranscriptionStore

    @State private var isRunning = false
    @State private var runningFixtureId: UUID?
    @State private var fixtureToDelete: BenchmarkFixture?
    @State private var audioPlayer: AVAudioPlayer?
    @State private var audioPlayerDelegate: BenchmarkAudioPlayerDelegate?
    @State private var playingFixtureId: UUID?
    @State private var isLoadingFixtures = true
    /// Cache de arquivos de áudio existentes — computado uma vez por render, evita `fileExists` por linha.
    @State private var availableAudioFiles: Set<String> = []
    @State private var orphanStats: (count: Int, totalBytes: Int64) = (0, 0)
    @State private var maintenanceFeedback: String?

    // MARK: - Estado de execução em lote
    @State private var runAllTask: Task<Void, Never>?
    @State private var runAllProgress: Double = 0
    @State private var runAllCurrent: Int = 0
    @State private var runAllTotal: Int = 0

    // MARK: - Erros por fixture
    @State private var errorsById: [UUID: String] = [:]
    /// Erro do último import de WAV externo (formato não suportado etc.).
    @State private var importError: String?

    // MARK: - Filtros
    @State private var showOnlyHighError = false
    @State private var showOnlyReviewed = false
    // Editar não deve salvar o texto pela metade nem fazer a linha sumir sob um filtro.
    @State private var referenceDrafts: [UUID: String] = [:]

    init(
        appState: AppState,
        store: BenchmarkStore,
        historyStore: TranscriptionStore,
        initialIsLoadingFixtures: Bool = true
    ) {
        self.appState = appState
        self.store = store
        self.historyStore = historyStore
        _isLoadingFixtures = State(initialValue: initialIsLoadingFixtures)
    }

    private var visibleFixtures: [BenchmarkFixture] {
        store.visibleFixtures(onlyReviewed: showOnlyReviewed, highErrorOnly: showOnlyHighError)
    }

    private var runnableFixtures: [BenchmarkFixture] {
        visibleFixtures.filter { referenceDrafts[$0.id] == nil }
    }

    private var aggregateMetrics: AggregateMetrics? {
        let scored = store.scoredFixtures(in: visibleFixtures, editing: Set(referenceDrafts.keys))
        let evaluated = scored.compactMap(\.lastResult)
        guard !evaluated.isEmpty else { return nil }

        let avgAcc = evaluated.map(\.accuracyScore).reduce(0, +) / Double(evaluated.count)

        let wers = evaluated.compactMap(\.wordErrorRate)
        let avgWer = wers.isEmpty ? nil : wers.reduce(0, +) / Double(wers.count)

        let cers = evaluated.compactMap(\.characterErrorRate)
        let avgCer = cers.isEmpty ? nil : cers.reduce(0, +) / Double(cers.count)

        let avgLatency = evaluated.map(\.latency).reduce(0, +) / Double(evaluated.count)
        let sortedLatencies = evaluated.map(\.latency).sorted()
        let p95Latency = percentile(sortedLatencies, percentile: 0.95)
        let maxLatency = sortedLatencies.last ?? 0

        let realtimeFactors = scored.compactMap { fixture -> Double? in
            guard let result = fixture.lastResult, fixture.duration > 0 else { return nil }
            return result.latency / fixture.duration
        }
        let avgRealtimeFactor = realtimeFactors.isEmpty
            ? nil
            : realtimeFactors.reduce(0, +) / Double(realtimeFactors.count)

        let slowCount = scored.filter { fixture in
            guard let result = fixture.lastResult else { return false }
            return isSlowResult(result, duration: fixture.duration)
        }.count

        return AggregateMetrics(
            count: evaluated.count,
            averageAccuracy: avgAcc,
            averageWER: avgWer,
            averageCER: avgCer,
            averageLatency: avgLatency,
            p95Latency: p95Latency,
            maxLatency: maxLatency,
            averageRealtimeFactor: avgRealtimeFactor,
            slowCount: slowCount
        )
    }

    var body: some View {
        Form {
            if let saveError = store.lastSaveError {
                Section {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(ZSDesign.dangerAccent)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Falha ao salvar benchmarks")
                                .font(.callout.weight(.semibold))
                            Text(saveError)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                            Text("Verifique espaço em disco e permissões. A próxima alteração tentará gravar novamente.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .accessibilityElement(children: .combine)
                }
            }

            if isLoadingFixtures {
                ContentUnavailableView {
                    Label("Carregando benchmarks…", systemImage: "hourglass")
                } description: {
                    ProgressView()
                }
            } else if store.fixtures.isEmpty {
                ContentUnavailableView {
                    Label("Nenhuma fixture", systemImage: "gauge.with.needle")
                } description: {
                    Text("Importe WAVs ou use transcrições do histórico para criar fixtures de benchmark.")
                } actions: {
                    Menu {
                        Button {
                            importWAV()
                        } label: {
                            Label("Importar WAV…", systemImage: "square.and.arrow.down")
                        }
                        Button {
                            store.importFromHistory(historyStore: historyStore)
                            availableAudioFiles = store.availableAudioFileNames()
                        } label: {
                            Label("Importar do Histórico", systemImage: "clock.arrow.circlepath")
                        }
                        Button {
                            importRecentHistory(limit: 20)
                        } label: {
                            Label("Importar últimas 20", systemImage: "clock.badge")
                        }
                    } label: {
                        Label("Adicionar fixture", systemImage: "plus.circle.fill")
                    }
                    .menuStyle(.borderedButton)
                    .controlSize(.large)
                }
            } else {
                Section {
                    HStack(alignment: .center, spacing: 10) {
                        Text("O resumo usa apenas os textos revisados que aparecem na lista. Você pode transcrever os pendentes para conferir o resultado.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            store.importFromHistory(historyStore: historyStore, markAsReviewed: false)
                            refreshDiskMetadata()
                            maintenanceFeedback = "Importação manual do histórico concluída."
                        } label: {
                            Label("Importar do Histórico", systemImage: "clock.arrow.circlepath")
                        }
                        .controlSize(.small)
                        .disabled(isRunning)
                    }
                }

                if let maintenanceFeedback {
                    Section {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(ZSDesign.successAccent)
                            Text(maintenanceFeedback)
                                .font(.callout)
                            Spacer()
                            Button {
                                self.maintenanceFeedback = nil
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

                if orphanStats.count > 0 {
                    Section {
                        HStack(spacing: 10) {
                            Image(systemName: "internaldrive.fill.badge.exclamationmark")
                                .foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(orphanStats.count) áudio\(orphanStats.count == 1 ? "" : "s") órfão\(orphanStats.count == 1 ? "" : "s") em disco (\(ByteCountFormatter.string(fromByteCount: orphanStats.totalBytes, countStyle: .file)))")
                                    .font(.callout.weight(.medium))
                                Text("WAVs em benchmarks/audio não referenciados por nenhuma fixture.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Limpar áudios órfãos", role: .destructive) {
                                cleanupOrphanAudioFiles()
                            }
                            .controlSize(.small)
                            .disabled(isRunning)
                        }
                    }
                }

                // Grid agregado no topo — só aparece se há resultados
                if let metrics = aggregateMetrics {
                    Section {
                        aggregateGrid(metrics)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    } header: {
                        HStack {
                            Text("Resumo das referências revisadas")
                            Spacer()
                            Text("\(metrics.count) \(metrics.count == 1 ? "amostra avaliada" : "amostras avaliadas")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                // Progresso global quando rodando "Transcrever Todos"
                if isRunning && runAllTotal > 0 {
                    Section {
                        runAllProgressView
                    }
                }

                // Filtros
                Section {
                    Toggle("Mostrar só fixtures revisadas (\(store.reviewedFixtures.count)/\(store.fixtures.count))", isOn: $showOnlyReviewed)
                    if showOnlyHighError || store.fixtures.contains(where: { $0.lastResult != nil }) {
                        Toggle("Mostrar só fixtures com erro > 10%", isOn: $showOnlyHighError)
                    }
                }

                if visibleFixtures.isEmpty {
                    Section {
                        ContentUnavailableView(
                            showOnlyHighError ? "Nenhum resultado com erro alto" : "Nenhuma referência revisada",
                            systemImage: "checkmark.seal.fill",
                            description: Text(
                                showOnlyHighError
                                    ? "Nenhum resultado selecionado tem mais de 10% de erro. Desative o filtro para ver as demais amostras."
                                    : "Desative o filtro e confira o texto esperado antes de marcar a referência como revisada."
                            )
                        )
                    }
                } else {
                    ForEach(visibleFixtures) { fixture in
                        Section {
                            fixtureRow(fixture)
                        } header: {
                            fixtureHeader(fixture)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .zsAppSurface()
        .navigationTitle("Benchmark")
        .navigationSubtitle("Acurácia, WER, CER, revisão de gabarito e latência locais")
        .task {
            await store.loadFixturesAsync()
            refreshDiskMetadata()
            isLoadingFixtures = false
        }
        .onChange(of: store.fixtures.count) {
            refreshDiskMetadata()
        }
        .onDisappear {
            stopAudio()
            runAllTask?.cancel()
        }
        .toolbar {
            ToolbarItemGroup {
                // Ações secundárias agrupadas em Menu "+ Adicionar"
                Menu {
                    Button {
                        importWAV()
                    } label: {
                        Label("Importar WAV…", systemImage: "square.and.arrow.down")
                    }
                    Button {
                        store.importFromHistory(historyStore: historyStore)
                        availableAudioFiles = store.availableAudioFileNames()
                    } label: {
                        Label("Importar do Histórico", systemImage: "clock.arrow.circlepath")
                    }
                    Button {
                        importRecentHistory(limit: 20)
                    } label: {
                        Label("Importar últimas 20", systemImage: "clock.badge")
                    }
                    Button {
                        runRecentHistory(limit: 20)
                    } label: {
                        Label("Importar e rodar últimas 20", systemImage: "clock.badge.play")
                    }
                    Divider()
                    Button(role: .destructive) {
                        cleanupOrphanAudioFiles()
                    } label: {
                        Label("Limpar áudios órfãos", systemImage: "trash.slash")
                    }
                } label: {
                    Label("Adicionar", systemImage: "plus")
                }
                .help("Adicionar fixture (importar WAV ou do histórico)")
                .disabled(isRunning)

                // Ação primária isolada: Transcrever Todos / Parar
                Button {
                    if isRunning {
                        runAllTask?.cancel()
                    } else {
                        runAll()
                    }
                } label: {
                    if isRunning {
                        Label("Parar", systemImage: "stop.fill")
                    } else {
                        Label("Transcrever visíveis", systemImage: "play.fill")
                    }
                }
                .help(isRunning ? "Parar transcrição em lote" : "Transcrever as amostras visíveis, exceto as que estão em edição")
                .keyboardShortcut(isRunning ? .cancelAction : .defaultAction)
                .disabled(!isRunning && runnableFixtures.isEmpty)

                Button {
                    runRecentHistory(limit: 20)
                } label: {
                    Label("Últimas 20", systemImage: "clock.badge.play")
                }
                .help("Importar e transcrever as últimas 20 transcrições locais com áudio")
                .disabled(isRunning)
            }
        }
        .alert("Apagar fixture?", isPresented: .init(
            get: { fixtureToDelete != nil },
            set: { if !$0 { fixtureToDelete = nil } }
        )) {
            Button("Cancelar", role: .cancel) { fixtureToDelete = nil }
            Button("Apagar", role: .destructive) {
                if let fixture = fixtureToDelete {
                    store.deleteFixture(fixture)
                    referenceDrafts.removeValue(forKey: fixture.id)
                    errorsById.removeValue(forKey: fixture.id)
                    fixtureToDelete = nil
                }
            }
        } message: {
            Text("Esta ação não pode ser desfeita.")
        }
        .alert("Falha ao importar WAV", isPresented: .init(
            get: { importError != nil },
            set: { if !$0 { importError = nil } }
        )) {
            Button("OK", role: .cancel) { importError = nil }
        } message: {
            Text(importError ?? "")
        }
    }

    // MARK: - Card agregado

    private struct AggregateMetrics {
        let count: Int
        let averageAccuracy: Double
        let averageWER: Double?
        let averageCER: Double?
        let averageLatency: TimeInterval
        let p95Latency: TimeInterval
        let maxLatency: TimeInterval
        let averageRealtimeFactor: Double?
        let slowCount: Int
    }

    @ViewBuilder
    private func aggregateGrid(_ metrics: AggregateMetrics) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 10)], spacing: 10) {
            ZSMetricTile(
                title: "Acurácia média",
                value: String(format: "%.0f%%", metrics.averageAccuracy * 100),
                systemImage: "checkmark.seal.fill",
                color: accuracyColor(metrics.averageAccuracy)
            )

            if let wer = metrics.averageWER {
                ZSMetricTile(
                    title: "WER médio",
                    value: String(format: "%.1f%%", wer * 100),
                    systemImage: "textformat.abc",
                    color: errorRateColor(wer)
                )
            }

            if let cer = metrics.averageCER {
                ZSMetricTile(
                    title: "CER médio",
                    value: String(format: "%.1f%%", cer * 100),
                    systemImage: "character.cursor.ibeam",
                    color: errorRateColor(cer)
                )
            }

            ZSMetricTile(
                title: "Latência média",
                value: String(format: "%.0fms", metrics.averageLatency * 1000),
                systemImage: "timer",
                color: .gray
            )

            ZSMetricTile(
                title: "P95 latência",
                value: String(format: "%.0fms", metrics.p95Latency * 1000),
                systemImage: "timer.circle.fill",
                color: latencyColor(metrics.p95Latency)
            )

            ZSMetricTile(
                title: "Pior caso",
                value: String(format: "%.0fms", metrics.maxLatency * 1000),
                systemImage: "exclamationmark.triangle.fill",
                color: latencyColor(metrics.maxLatency)
            )

            if let rtf = metrics.averageRealtimeFactor {
                ZSMetricTile(
                    title: "RTF médio",
                    value: String(format: "%.2fx", rtf),
                    systemImage: "waveform.path.ecg",
                    color: realtimeFactorColor(rtf)
                )
            }

            ZSMetricTile(
                title: "Casos lentos",
                value: "\(metrics.slowCount)",
                systemImage: "tortoise.fill",
                color: metrics.slowCount == 0 ? .green : .orange
            )
        }
    }

    // MARK: - Progresso global

    @ViewBuilder
    private var runAllProgressView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(
                    "Transcrevendo fixture \(runAllCurrent) de \(runAllTotal)",
                    systemImage: "waveform.badge.magnifyingglass"
                )
                .font(.subheadline.weight(.medium))
                Spacer()
                Text(String(format: "%.0f%%", runAllProgress * 100))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: runAllProgress)
                .progressViewStyle(.linear)
        }
    }

    // MARK: - Linha de cada fixture

    /// Header da section de cada fixture: dot de status colorido pelo WER do
    /// último resultado + resumo compacto à direita.
    @ViewBuilder
    private func fixtureHeader(_ fixture: BenchmarkFixture) -> some View {
        let editing = referenceDrafts[fixture.id] != nil
        let reviewed = !editing && store.isReviewed(fixture)
        HStack(spacing: 6) {
            Circle()
                .fill(fixtureStatusColor(fixture))
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)

            Text(isNameRedundant(fixture) ? "Fixture" : fixture.name)
                .lineLimit(1)
                .truncationMode(.tail)

            ZSStatusChip(
                text: editing ? "Em edição" : (reviewed ? "Revisado" : "Pendente"),
                tone: reviewed ? .success : .warning,
                systemImage: reviewed ? "checkmark.seal.fill" : "clock"
            )

            Spacer()

            if let result = fixture.lastResult, !editing {
                Text(reviewed
                    ? String(format: "Acc %.0f%% · %.0fms", result.accuracyScore * 100, result.latency * 1000)
                    : String(format: "%.0fms · fora do resumo", result.latency * 1000))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else {
                Text("Não avaliada")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Verde/amarelo/vermelho pelo erro do último resultado; cinza sem resultado.
    private func fixtureStatusColor(_ fixture: BenchmarkFixture) -> Color {
        guard referenceDrafts[fixture.id] == nil, store.isReviewed(fixture),
              let result = fixture.lastResult else { return Color(nsColor: .tertiaryLabelColor) }
        let errorRate = result.wordErrorRate ?? (1 - result.accuracyScore)
        return errorRateColor(errorRate)
    }

    private func confirmReference(_ fixture: BenchmarkFixture) {
        let text = referenceDrafts[fixture.id] ?? fixture.expectedText
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        store.markReviewed(fixtureID: fixture.id, expectedText: text)
        referenceDrafts.removeValue(forKey: fixture.id)
        maintenanceFeedback = text != fixture.expectedText && fixture.lastResult != nil
            ? "Referência atualizada. Transcreva novamente para calcular a nova pontuação."
            : "Referência revisada e salva."
    }

    @ViewBuilder
    private func fixtureRow(_ fixture: BenchmarkFixture) -> some View {
        let reviewed = store.isReviewed(fixture)
        let editing = referenceDrafts[fixture.id] != nil
        let reference = Binding<String>(
            get: { referenceDrafts[fixture.id] ?? fixture.expectedText },
            set: { text in referenceDrafts[fixture.id] = text == fixture.expectedText ? nil : text }
        )
        VStack(alignment: .leading, spacing: 6) {
            TextField("Texto esperado (gabarito)", text: reference, axis: .vertical)
                .lineLimit(1...4)
                .onSubmit { confirmReference(fixture) }

            HStack(spacing: 8) {
                if !reviewed || editing {
                    Button {
                        confirmReference(fixture)
                    } label: {
                        Label(reviewed ? "Salvar gabarito" : "Marcar como revisado", systemImage: "checkmark.seal.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(reference.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if editing {
                    Button("Descartar edição") { referenceDrafts.removeValue(forKey: fixture.id) }
                } else if reviewed {
                    Button("Marcar pendente") { store.setReviewed(false, for: fixture.id) }
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .controlSize(.small)
        }
        .disabled(isRunning)

        // Metadados
        HStack(spacing: 12) {
            if fixture.duration > 0 {
                Label(String(format: "%.1fs", fixture.duration), systemImage: "waveform")
            }
            Label(fixture.audioFileName, systemImage: "doc.fill")
        }
        .font(.caption)
        .foregroundStyle(.secondary)

        // Último resultado
        if let result = fixture.lastResult, !editing {
            resultSection(result, duration: fixture.duration, reviewed: reviewed)
        }

        // Mensagem de erro (se runBenchmark falhou)
        if let errorMessage = errorsById[fixture.id] {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Erro ao transcrever")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.red)
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            .accessibilityElement(children: .combine)
        }

        // Ações
        HStack(spacing: 8) {
            if availableAudioFiles.contains(fixture.audioFileName) {
                Button {
                    if playingFixtureId == fixture.id {
                        stopAudio()
                    } else {
                        playAudio(for: fixture)
                    }
                } label: {
                    Label(
                        playingFixtureId == fixture.id ? "Parar" : "Ouvir",
                        systemImage: playingFixtureId == fixture.id ? "stop.fill" : "speaker.wave.2.fill"
                    )
                }
                .accessibilityLabel(playingFixtureId == fixture.id ? "Parar áudio de \(fixture.name)" : "Ouvir áudio de \(fixture.name)")
            }

            Button {
                runSingle(fixture)
            } label: {
                if runningFixtureId == fixture.id {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Label(reviewed ? "Transcrever e comparar" : "Transcrever para revisar", systemImage: "waveform.badge.magnifyingglass")
                }
            }
            .disabled(isRunning || editing)
            .accessibilityLabel(
                runningFixtureId == fixture.id
                    ? "Transcrevendo \(fixture.name)"
                    : (reviewed ? "Transcrever e comparar \(fixture.name)" : "Transcrever \(fixture.name) para revisar")
            )

            Spacer()

            Button(role: .destructive) {
                fixtureToDelete = fixture
            } label: {
                Label("Apagar", systemImage: "trash")
            }
            .disabled(isRunning)
            .accessibilityLabel("Apagar fixture \(fixture.name)")
        }
        .buttonStyle(.borderless)
    }

    // MARK: - Resultado

    @ViewBuilder
    private func resultSection(_ result: BenchmarkResult, duration: TimeInterval, reviewed: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(result.transcribedText)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(
                    Color.primary.opacity(0.04),
                    in: RoundedRectangle(cornerRadius: ZSDesign.compactRadius, style: .continuous)
                )

            HStack(spacing: 12) {
                if isSlowResult(result, duration: duration) {
                    Label("Lento", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
                if reviewed {
                    Label(String(format: "Acc %.0f%%", result.accuracyScore * 100), systemImage: "checkmark.seal")
                        .foregroundStyle(accuracyColor(result.accuracyScore))
                }
                if reviewed, let wer = result.wordErrorRate {
                    Label(String(format: "WER %.0f%%", wer * 100), systemImage: "textformat.abc")
                        .foregroundStyle(errorRateColor(wer))
                }
                if reviewed, let cer = result.characterErrorRate {
                    Label(String(format: "CER %.0f%%", cer * 100), systemImage: "character.cursor.ibeam")
                        .foregroundStyle(errorRateColor(cer))
                }
                Label(String(format: "%.0fms", result.latency * 1000), systemImage: "timer")
                    .foregroundStyle(latencyColor(result.latency))
                if let rtf = realtimeFactor(result: result, duration: duration) {
                    Label(String(format: "RTF %.2fx", rtf), systemImage: "waveform.path.ecg")
                        .foregroundStyle(realtimeFactorColor(rtf))
                }
            }
            .font(.caption)
        }
    }

    /// Heurística: nome é redundante quando é um prefixo do texto esperado
    /// (ou o texto esperado é prefixo do nome). É o caso típico das fixtures
    /// importadas do histórico, onde o nome foi gerado cortando a frase.
    private func isNameRedundant(_ fixture: BenchmarkFixture) -> Bool {
        let name = fixture.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let expected = fixture.expectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !expected.isEmpty else { return false }
        return expected.hasPrefix(name) || name.hasPrefix(expected)
    }

    private func accuracyColor(_ value: Double) -> Color {
        if value > 0.9 { return .green }
        if value > 0.7 { return .yellow }
        return .red
    }

    private func errorRateColor(_ value: Double) -> Color {
        if value < 0.1 { return .green }
        if value < 0.3 { return .yellow }
        return .red
    }

    private func latencyColor(_ value: TimeInterval) -> Color {
        if value < 1.0 { return .green }
        if value < 2.5 { return .yellow }
        return .orange
    }

    private func realtimeFactorColor(_ value: Double) -> Color {
        if value < 0.35 { return .green }
        if value < 0.8 { return .yellow }
        return .orange
    }

    private func realtimeFactor(result: BenchmarkResult, duration: TimeInterval) -> Double? {
        guard duration > 0 else { return nil }
        return result.latency / duration
    }

    private func isSlowResult(_ result: BenchmarkResult, duration: TimeInterval) -> Bool {
        if result.latency > 2.5 { return true }
        guard let rtf = realtimeFactor(result: result, duration: duration) else { return false }
        return rtf > 0.8
    }

    /// Percentil com interpolação linear entre ranks. O nearest-rank anterior
    /// (`rounded(.up)`) fazia P95 ≡ máximo para qualquer n ≤ 20 — o card "P95"
    /// duplicava o "Pior caso" no fluxo padrão de 20 fixtures.
    private func percentile(_ sortedValues: [Double], percentile: Double) -> Double {
        guard !sortedValues.isEmpty else { return 0 }
        let clamped = min(1, max(0, percentile))
        let position = Double(sortedValues.count - 1) * clamped
        let lower = Int(position.rounded(.down))
        let upper = min(lower + 1, sortedValues.count - 1)
        let fraction = position - Double(lower)
        return sortedValues[lower] + (sortedValues[upper] - sortedValues[lower]) * fraction
    }

    // MARK: - Player de áudio

    private func playAudio(for fixture: BenchmarkFixture) {
        guard let url = store.audioURL(for: fixture) else { return }
        stopAudio()
        guard let player = try? AVAudioPlayer(contentsOf: url) else { return }
        let targetID = fixture.id
        let delegate = BenchmarkAudioPlayerDelegate {
            Task { @MainActor in
                if playingFixtureId == targetID {
                    stopAudio()
                }
            }
        }
        player.delegate = delegate
        audioPlayerDelegate = delegate
        audioPlayer = player
        playingFixtureId = fixture.id
        if !player.play() {
            stopAudio()
        }
    }

    private func stopAudio() {
        audioPlayer?.delegate = nil
        audioPlayer?.stop()
        audioPlayer = nil
        audioPlayerDelegate = nil
        playingFixtureId = nil
    }

    private func refreshDiskMetadata() {
        availableAudioFiles = store.availableAudioFileNames()
        orphanStats = store.orphanAudioFilesStats()
    }

    private func cleanupOrphanAudioFiles() {
        let removed = store.cleanupOrphanAudioFiles()
        refreshDiskMetadata()
        if removed > 0 {
            maintenanceFeedback = "\(removed) áudio\(removed == 1 ? "" : "s") órfão\(removed == 1 ? "" : "s") removido\(removed == 1 ? "" : "s")."
        } else {
            maintenanceFeedback = "Nenhum áudio órfão encontrado em disco."
        }
    }

    // MARK: - Ações

    private func runSingle(_ fixture: BenchmarkFixture) {
        Task {
            isRunning = true
            runningFixtureId = fixture.id
            errorsById.removeValue(forKey: fixture.id)
            do {
                try await store.runBenchmark(fixture: fixture) { samples in
                    try await appState.transcribe(samples)
                }
            } catch {
                errorsById[fixture.id] = error.localizedDescription
            }
            runningFixtureId = nil
            isRunning = false
        }
    }

    private func runAll() {
        runFixtures(runnableFixtures)
    }

    private func importRecentHistory(limit: Int) {
        store.importFromHistory(historyStore: historyStore, limit: limit)
        availableAudioFiles = store.availableAudioFileNames()
    }

    private func runRecentHistory(limit: Int) {
        let recentAudioFileNames = Set(
            historyStore.records
                .filter { $0.sourceRecordID == nil }
                .sorted { $0.timestamp > $1.timestamp }
                .compactMap(\.audioFileName)
                .prefix(limit)
        )
        importRecentHistory(limit: limit)

        let fixturesSnapshot = runnableFixtures.filter {
            recentAudioFileNames.contains($0.audioFileName)
        }
        if fixturesSnapshot.isEmpty {
            maintenanceFeedback = "Nenhuma das últimas amostras está disponível com os filtros atuais."
        } else {
            runFixtures(fixturesSnapshot)
        }
    }

    private func runFixtures(_ fixturesSnapshot: [BenchmarkFixture]) {
        guard !fixturesSnapshot.isEmpty else { return }

        runAllCurrent = 0
        runAllTotal = fixturesSnapshot.count
        runAllProgress = 0

        runAllTask = Task {
            isRunning = true
            defer {
                isRunning = false
                runningFixtureId = nil
                runAllTask = nil
            }

            for (idx, fixture) in fixturesSnapshot.enumerated() {
                if Task.isCancelled { break }

                runAllCurrent = idx + 1
                runAllProgress = Double(idx) / Double(fixturesSnapshot.count)
                runningFixtureId = fixture.id
                errorsById.removeValue(forKey: fixture.id)

                do {
                    try await store.runBenchmark(fixture: fixture) { samples in
                        try await appState.transcribe(samples)
                    }
                } catch is CancellationError {
                    break
                } catch {
                    errorsById[fixture.id] = error.localizedDescription
                }
            }

            if !Task.isCancelled {
                runAllProgress = 1
            }
        }
    }

    private func importWAV() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.wav]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            do {
                // Valida o WAV ANTES de criar a fixture: formato errado
                // (44,1 kHz, estéreo, float) agora falha com mensagem clara em
                // vez de virar lixo silencioso que corrompe o agregado.
                let samples = try BenchmarkStore.decodeWAV(Data(contentsOf: url))
                let fileName = try store.importWAV(from: url)
                store.addFixture(
                    name: url.deletingPathExtension().lastPathComponent,
                    expectedText: "",
                    audioFileName: fileName,
                    // Duração derivada dos samples — com 0, o RTF nunca era
                    // calculado para WAV importado manualmente.
                    duration: Double(samples.count) / 16_000.0,
                    isReviewed: false
                )
            } catch {
                importError = error.localizedDescription
            }
        }
    }
}
