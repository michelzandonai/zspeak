import SwiftUI
import UniformTypeIdentifiers
import AppKit

/// Tela de transcrição de arquivo de áudio.
///
/// Estados: `initial` (drop zone) → `processing` (progresso) → `result` (texto/segmentos).
///
/// Decomposição (issue #27): o corpo principal orquestra o fluxo e delega cada
/// bloco para uma sub-view `private struct` coesa — `AudioFileDropZone`,
/// `AudioFileProcessingView`, `AudioFileResultView`, `DiarizerStatusSection`,
/// `SpeakersPanel`, `MeetingSegmentRow`, `AudioFileErrorView`. O `@State` fica
/// neste nível porque várias propriedades são orquestração (task, fileName,
/// recordID) e o fluxo síncrono entre elas é mais claro no owner do que num
/// `ObservableObject` separado.
struct AudioFileView: View {
    let appState: AppState
    let store: TranscriptionStore

    @AppStorage("filesLocalOnly") private var filesLocalOnly = false
    @State private var mode: AudioFileTranscriber.Mode = .plain
    @State private var isDropTargeted: Bool = false
    @State private var diarizerState: DiarizationManager.ModelState = .notReady
    @State private var isPreparingDiarizer: Bool = false
    /// Hint do número de interlocutores: nil = automático, ou 2/3/4/5/6
    @State private var numSpeakersHint: Int? = nil
    @State private var speakerNames: [String: String] = [:]
    /// Item da fila cujo resultado está aberto embaixo da lista.
    @State private var selectedItemID: UUID?
    @StateObject private var speakerPlayer = SpeakerAudioPlayer()

    /// Lista da pasta de downloads: é por onde o usuário pega os áudios que
    /// acabou de baixar, sem abrir janela de arquivo.
    @State private var scanner: RecentAudioScanner
    @State private var selectedRecent: Set<URL> = []

    /// Qual fonte está em foco. As abas são as DUAS ORIGENS de arquivo, não os
    /// modos de transcrição: é assim que o usuário pensa o fluxo.
    @State private var source: FileSource
    /// Liga um arquivo da pasta ao item que ele virou na fila, para a linha da
    /// pasta mostrar progresso e resultado sem duplicar a lista.
    @State private var jobsByURL: [URL: UUID] = [:]
    /// Linhas abertas mostrando o texto embaixo.
    @State private var expandedRows: Set<String>
    /// Banner temporário de feedback quando o texto é copiado para o clipboard.
    @State private var copiedBannerMessage: String?
    @State private var copiedBannerTask: Task<Void, Never>?

    /// Itens injetados só para preview/snapshot — em produção fica vazio e a
    /// tela lê a fila real do `AppState`.
    private let previewItems: [FileTranscriptionQueue.Item]

    init(
        appState: AppState,
        store: TranscriptionStore,
        initialMode: AudioFileTranscriber.Mode = .plain,
        initialDropTargeted: Bool = false,
        initialDiarizerState: DiarizationManager.ModelState = .notReady,
        initialPreparingDiarizer: Bool = false,
        initialNumSpeakersHint: Int? = nil,
        initialSpeakerNames: [String: String] = [:],
        previewItems: [FileTranscriptionQueue.Item] = [],
        initialSelectedItemID: UUID? = nil,
        previewFolderEntries: [RecentAudioScanner.Entry]? = nil,
        initialSource: FileSource? = nil,
        initialExpandedRows: Set<String> = []
    ) {
        self.appState = appState
        self.store = store
        self.previewItems = previewItems
        _mode = State(initialValue: initialMode)
        _isDropTargeted = State(initialValue: initialDropTargeted)
        _diarizerState = State(initialValue: initialDiarizerState)
        _isPreparingDiarizer = State(initialValue: initialPreparingDiarizer)
        _numSpeakersHint = State(initialValue: initialNumSpeakersHint)
        _speakerNames = State(initialValue: initialSpeakerNames)
        _selectedItemID = State(initialValue: initialSelectedItemID ?? previewItems.first { $0.status == .done }?.id)
        _speakerPlayer = StateObject(wrappedValue: SpeakerAudioPlayer())
        _scanner = State(initialValue: previewFolderEntries.map { RecentAudioScanner(previewEntries: $0) }
            ?? RecentAudioScanner())
        // Com itens injetados o padrão é "Anexados": é o que o snapshot mostra.
        _source = State(initialValue: initialSource ?? (previewItems.isEmpty ? .folder : .attached))
        _expandedRows = State(initialValue: initialExpandedRows)
    }

    private var queue: FileTranscriptionQueue { appState.fileQueue }

    private var items: [FileTranscriptionQueue.Item] {
        previewItems.isEmpty ? queue.items : previewItems
    }

    private var selectedItem: FileTranscriptionQueue.Item? {
        guard let selectedItemID else { return nil }
        return items.first { $0.id == selectedItemID }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                AudioFileHeader()
                Toggle(isOn: $filesLocalOnly) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Somente neste Mac")
                            .font(.callout.weight(.medium))
                        Text(Self.privacyDescription(
                            localOnly: filesLocalOnly,
                            authenticated: appState.cloudSyncManager?.isAuthenticated == true
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.switch)
                .accessibilityHint("Aplica-se às próximas importações, inclusive pelo Finder.")

                FileSourceTabs(
                    source: $source,
                    folderCount: scanner.entries.count,
                    attachedCount: attachedItems.count
                )

                if let banner = copiedBannerMessage ?? appState.fileQueueCopiedNotice {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(ZSDesign.successAccent)
                        Text(banner)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.primary)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: ZSDesign.compactRadius, style: .continuous)
                            .fill(ZSDesign.successAccent.opacity(0.14))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: ZSDesign.compactRadius, style: .continuous)
                            .strokeBorder(ZSDesign.successAccent.opacity(0.36), lineWidth: 0.7)
                    )
                }

                ZSSectionCard {
                    sourceToolbar

                    if mode == .meeting {
                        Divider()
                        DiarizerStatusSection(
                            diarizerState: diarizerState,
                            isPreparingDiarizer: isPreparingDiarizer,
                            onPrepare: prepareDiarizer
                        )
                        SpeakersHintPicker(
                            numSpeakersHint: $numSpeakersHint,
                            isDisabled: queue.isRunning
                        )
                    }

                    Divider()

                    switch source {
                    case .folder:
                        folderRows
                    case .attached:
                        attachedRows
                    }
                }

                if Self.shouldShowDetailSection(
                    items: items,
                    selectedItem: selectedItem,
                    mode: mode
                ) {
                    detailSection
                }
            }
            .padding(ZSDesign.pagePadding)
        }
        .zsAppSurface()
        .navigationTitle("Transcrever Arquivo")
        .onAppear {
            scanner.refresh()
            scanner.startWatching()
            // Se a janela foi aberta pelo Finder ("Serviços" / "Abrir com") com itens
            // anexados já na fila, alterna imediatamente para a aba "Anexados".
            if previewItems.isEmpty && !attachedItems.isEmpty {
                source = .attached
            }
        }
        .onDisappear {
            scanner.stopWatching()
            copiedBannerTask?.cancel()
        }
        // Drop na janela inteira: com a fila já preenchida não sobra área de
        // drop zone, e arrastar mais um lote é a ação mais comum aqui.
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
        .task(id: mode) {
            if mode == .meeting && previewItems.isEmpty {
                await refreshDiarizerState()
            }
        }
        .onChange(of: attachedItems.count) { oldCount, newCount in
            // Recebeu arquivo via Finder ("Serviços" / "Abrir com") ou drop: muda para "Anexados".
            if newCount > oldCount {
                source = .attached
            }
        }
        .onChange(of: queue.doneCount) { _, _ in
            // Em lote, mostra sempre o resultado mais recente — o usuário
            // acompanha a fila andando sem precisar clicar em cada linha.
            if let last = queue.items.last(where: { $0.status == .done }) {
                select(itemID: last.id)
            }
        }
    }

    /// Exibe `detailSection` para progresso de item único, erro selecionado ou resultado de reunião.
    static func shouldShowDetailSection(
        items: [FileTranscriptionQueue.Item],
        selectedItem: FileTranscriptionQueue.Item?,
        mode: AudioFileTranscriber.Mode
    ) -> Bool {
        if items.count == 1, let only = items.first, only.status.isRunning {
            return true
        }
        let effectiveSelected = selectedItem ?? (items.count == 1 ? items.first : nil)
        if let selected = effectiveSelected {
            if case .failed = selected.status { return true }
            if mode == .meeting,
               selected.status == .done,
               let segments = selected.result?.segments,
               !segments.isEmpty {
                return true
            }
        }
        return false
    }

    /// Detalhe do item selecionado: progresso (quando é o único da fila),
    /// resultado, ou erro.
    @ViewBuilder
    private var detailSection: some View {
        if items.count == 1, let only = items.first, only.status.isRunning {
            AudioFileProcessingView(
                phase: only.phase ?? .loadingSamples,
                diarizationProgress: only.diarizationProgress,
                fileName: only.fileName,
                onCancel: { queue.cancel(itemID: only.id) }
            )
        } else if let selected = selectedItem ?? (items.count == 1 ? items.first : nil) {
            switch selected.status {
            case .done:
                if let result = selected.result {
                    AudioFileResultView(
                        result: result,
                        speakerNames: $speakerNames,
                        currentRecordID: selected.recordID,
                        appState: appState,
                        speakerPlayer: speakerPlayer,
                        onRetryMissing: { retryMissing(selected) },
                        onTranscribeAnother: openFilePicker
                    )
                }
            case .failed(let message):
                AudioFileErrorView(
                    message: message,
                    onRetry: { retry(selected) }
                )
            case .pending, .running, .cancelled:
                EmptyView()
            }
        }
    }

    static func privacyDescription(localOnly: Bool, authenticated: Bool) -> String {
        if localOnly {
            return "As próximas importações ficam fora da sincronização, inclusive se você conectar uma conta depois."
        }
        return authenticated
            ? "As próximas transcrições entram no histórico sincronizado com a sua conta."
            : "Se você entrar em uma conta, os textos importados poderão ser sincronizados com a nuvem."
    }

    /// Texto humano da fase atual — compartilhado pelas linhas e pelo painel
    /// grande de progresso (arquivo único).
    static func phaseDescription(
        _ phase: FileTranscriptionPhase,
        diarizationProgress: AudioFileTranscriber.DiarizationProgress? = nil
    ) -> String {
        switch phase {
        case .transcoding(let progress):
            if let progress {
                return "Convertendo formato de áudio... (\(Int(progress * 100))%)"
            }
            return "Convertendo formato de áudio..."
        case .loadingSamples:
            return "Carregando áudio..."
        case .diarizing(let elapsed, let estimated):
            let sub = AudioFileTranscriber.diarizingSubphase(elapsed: elapsed, estimated: estimated)
            if let diarizationProgress, diarizationProgress.totalChunks > 0 {
                let processed = min(max(0, diarizationProgress.chunksProcessed), diarizationProgress.totalChunks)
                return "\(sub) \(processed)/\(diarizationProgress.totalChunks) · \(Int(elapsed))s de ~\(Int(estimated))s estimados"
            }
            return "\(sub) \(Int(elapsed))s de ~\(Int(estimated))s estimados"
        case .transcribing(let current, let total):
            if total > 1 {
                return "Transcrevendo \(current) de \(total)..."
            }
            return "Transcrevendo..."
        }
    }

    /// Progresso 0.0-1.0 da fase atual, ou nil se indeterminado.
    static func phaseProgress(
        _ phase: FileTranscriptionPhase,
        diarizationProgress: AudioFileTranscriber.DiarizationProgress? = nil
    ) -> Double? {
        switch phase {
        case .transcoding(let progress):
            return progress
        case .diarizing:
            guard let diarizationProgress, diarizationProgress.totalChunks > 0 else { return nil }
            return min(max(0, Double(diarizationProgress.chunksProcessed) / Double(diarizationProgress.totalChunks)), 1.0)
        case .transcribing(let current, let total):
            guard total > 0 else { return nil }
            return Double(current) / Double(total)
        case .loadingSamples:
            return nil
        }
    }

    // Uma nova tentativa pode reforçar a proteção do arquivo, nunca removê-la.
    static func keepLocal(preference: Bool, previous: Bool) -> Bool {
        preference || previous
    }

    // MARK: - Ações

    private func select(itemID: UUID) {
        guard selectedItemID != itemID else { return }
        speakerPlayer.stop()
        selectedItemID = itemID
        speakerNames = Self.defaultSpeakerNames(for: items.first { $0.id == itemID }?.result)
    }

    /// Nomes iniciais dos interlocutores (id → id) para o painel renderizar.
    private static func defaultSpeakerNames(for result: FileTranscriptionResult?) -> [String: String] {
        guard let segments = result?.segments else { return [:] }
        var names: [String: String] = [:]
        for id in Set(segments.map(\.speakerId)) { names[id] = id }
        return names
    }

    /// Reenfileira um item. O arquivo de origem continua em disco justamente
    /// para isto — os temporários da fila só são apagados ao sair da lista.
    private func retry(_ item: FileTranscriptionQueue.Item) {
        let ids = queue.enqueue(
            urls: [item.url], mode: item.mode, numSpeakers: item.numSpeakers,
            localOnly: Self.keepLocal(preference: filesLocalOnly, previous: item.localOnly)
        )
        if let first = ids.first { select(itemID: first) }
    }

    private func retryMissing(_ item: FileTranscriptionQueue.Item) {
        guard !queue.isRunning,
              let id = queue.retryMissingSegments(itemID: item.id, localOnly: filesLocalOnly) else { return }
        // A nova tentativa aparece em Anexados. O original continua acessível
        // na aba de origem mesmo se a fonte sumir ou a repetição falhar.
        let previousNames = selectedItemID == item.id ? speakerNames : [:]
        source = .attached
        select(itemID: id)
        speakerNames = previousNames
        expandedRows.insert(id.uuidString)
    }

    private func clearFinished() {
        let removedSelection = selectedItem?.status.isFinished ?? false
        let removedIDs = Set(queue.items.filter { $0.status.isFinished }.map(\.id))
        queue.clearFinished()
        jobsByURL = jobsByURL.filter { !removedIDs.contains($0.value) }
        if removedSelection {
            selectedItemID = nil
            speakerNames = [:]
            speakerPlayer.stop()
        }
    }

    private func copyAll() {
        let text = queue.combinedText
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        showCopiedBanner("Copiado para o clipboard")
    }

    private func showCopiedBanner(_ message: String) {
        copiedBannerTask?.cancel()
        copiedBannerMessage = message
        copiedBannerTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.8))
            guard !Task.isCancelled else { return }
            copiedBannerMessage = nil
        }
    }

    // MARK: - Diarizer lifecycle

    private func refreshDiarizerState() async {
        guard let diarizer = appState.diarizationManager else {
            diarizerState = .error("A identificação de vozes está indisponível. Reabra o app ou use Texto corrido.")
            return
        }
        diarizerState = await diarizer.modelState
    }

    /// Polling do modelState do diarizer enquanto está em .preparing — atualiza
    /// UI a cada 400ms.
    ///
    /// Nota (issue #27): `DiarizationManager` é um `actor` hoje, sem API
    /// `@Observable` exposta. Quando evoluirmos o manager para expor
    /// `modelState` como stream observável (AsyncSequence ou @Observable),
    /// este polling pode ser substituído por `for await state in ...`.
    private func startDiarizerStatePolling() {
        Task {
            while isPreparingDiarizer {
                await refreshDiarizerState()
                try? await Task.sleep(nanoseconds: 400_000_000) // 400ms
            }
            // Atualização final ao sair do loop
            await refreshDiarizerState()
        }
    }

    private func prepareDiarizer() {
        guard let diarizer = appState.diarizationManager else { return }
        isPreparingDiarizer = true
        diarizerState = .preparing(progress: 0)
        startDiarizerStatePolling()
        Task {
            do {
                try await diarizer.prepare()
                diarizerState = .ready
            } catch {
                diarizerState = .error(error.localizedDescription)
            }
            isPreparingDiarizer = false
        }
    }

    // MARK: - File handling

    // MARK: - Fontes e linhas

    /// Itens da fila que NÃO vieram da lista da pasta — ou seja, o que o
    /// usuário anexou pelo seletor, arrastando ou pelo Finder.
    private var attachedItems: [FileTranscriptionQueue.Item] {
        let fromFolder = Set(jobsByURL.values)
        return items.filter { !fromFolder.contains($0.id) }
    }

    private var hasFinishedQueueItems: Bool {
        items.contains { $0.status.isFinished }
    }

    private var hasDoneQueueItems: Bool {
        items.contains { $0.status == .done }
    }

    @ViewBuilder
    private var sourceToolbar: some View {
        HStack(spacing: 10) {
            if source == .folder {
                Text(scanner.folderURL.lastPathComponent)
                    .font(.caption)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.secondary.opacity(0.15)))
                    .foregroundStyle(.secondary)
                Button("Atualizar") { scanner.refresh() }
                    .controlSize(.small)
                Button("Trocar pasta", action: chooseWatchedFolder)
                    .controlSize(.small)
                Button("Abrir no Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([scanner.folderURL])
                }
                .controlSize(.small)
                if hasDoneQueueItems {
                    Button("Copiar tudo", action: copyAll).controlSize(.small)
                }
                if hasFinishedQueueItems {
                    Button("Limpar concluídos", action: clearFinished).controlSize(.small)
                }
            } else {
                Button("Adicionar arquivos...", action: openFilePicker)
                    .controlSize(.small)
                if !attachedItems.isEmpty {
                    Button("Copiar tudo", action: copyAll)
                        .controlSize(.small)
                        .disabled(!hasDoneQueueItems)
                    Button("Limpar concluídos", action: clearFinished)
                        .controlSize(.small)
                        .disabled(!hasFinishedQueueItems)
                }
            }

            Spacer()

            Picker("Modo", selection: $mode) {
                Text("Texto corrido").tag(AudioFileTranscriber.Mode.plain)
                Text("Reunião").tag(AudioFileTranscriber.Mode.meeting)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("Modo de transcrição")
            .frame(width: 210)
            .disabled(queue.isRunning)
        }
    }

    @ViewBuilder
    private var folderRows: some View {
        if let problem = scanner.lastScanFailed {
            Label(problem, systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.orange)
        } else if scanner.entries.isEmpty {
            Text("Nenhum áudio nesta pasta ainda. Baixe um áudio e ele aparece aqui sozinho.")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else {
            VStack(spacing: 0) {
                ForEach(scanner.entries) { entry in
                    let linkedItem = jobsByURL[entry.url].flatMap { id in items.first { $0.id == id } }
                    FileRow(
                        title: entry.fileName,
                        subtitle: "\(RecentAudioScanner.arrivalLabel(for: entry.arrivedAt)) · \(RecentAudioScanner.sizeLabel(entry.sizeBytes))",
                        item: linkedItem,
                        isSelected: selectedRecent.contains(entry.url),
                        isActiveDetail: linkedItem != nil && linkedItem?.id == selectedItemID,
                        hasMeetingDetail: mode == .meeting && linkedItem?.id == selectedItemID,
                        isExpanded: expandedRows.contains(entry.url.path),
                        showsSelection: true,
                        onToggleSelection: { toggleRecent(entry.url) },
                        onSelectItem: {
                            if let id = linkedItem?.id {
                                select(itemID: id)
                            }
                        },
                        onTranscribe: { enqueueRecent([entry.url]) },
                        onRetryMissing: { if let linkedItem { retryMissing(linkedItem) } },
                        isQueueRunning: queue.isRunning,
                        onToggleExpanded: {
                            if let id = linkedItem?.id {
                                select(itemID: id)
                            }
                            toggleExpanded(entry.url.path)
                        },
                        onCopyText: { text in
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(text, forType: .string)
                            showCopiedBanner("Copiado para o clipboard")
                        },
                        onCancel: { cancelJob(for: entry.url) }
                    )
                    if entry.id != scanner.entries.last?.id { Divider().opacity(0.4) }
                }
            }

            if !selectedRecent.isEmpty {
                Divider()
                HStack {
                    Text("\(selectedRecent.count) selecionado\(selectedRecent.count == 1 ? "" : "s")")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Transcrever selecionados") { enqueueRecent(Array(selectedRecent)) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            }
        }
    }

    @ViewBuilder
    private var attachedRows: some View {
        if attachedItems.isEmpty {
            AudioFileDropZone(isDropTargeted: isDropTargeted, onPickFiles: openFilePicker)
        } else {
            VStack(spacing: 0) {
                ForEach(attachedItems) { item in
                    FileRow(
                        title: item.fileName,
                        subtitle: item.phase.map {
                            Self.phaseDescription($0, diarizationProgress: item.diarizationProgress)
                        } ?? "Anexado",
                        item: item,
                        isSelected: false,
                        isActiveDetail: item.id == selectedItemID,
                        hasMeetingDetail: mode == .meeting && item.id == selectedItemID,
                        isExpanded: expandedRows.contains(item.id.uuidString),
                        showsSelection: false,
                        onToggleSelection: {},
                        onSelectItem: { select(itemID: item.id) },
                        onTranscribe: { retry(item) },
                        onRetryMissing: { retryMissing(item) },
                        isQueueRunning: queue.isRunning,
                        onToggleExpanded: {
                            select(itemID: item.id)
                            toggleExpanded(item.id.uuidString)
                        },
                        onCopyText: { text in
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(text, forType: .string)
                            showCopiedBanner("Copiado para o clipboard")
                        },
                        onCancel: { queue.cancel(itemID: item.id) }
                    )
                    if item.id != attachedItems.last?.id { Divider().opacity(0.4) }
                }
            }
        }
    }

    private func toggleExpanded(_ key: String) {
        if expandedRows.contains(key) {
            expandedRows.remove(key)
        } else {
            expandedRows.insert(key)
        }
    }

    private func cancelJob(for url: URL) {
        guard let id = jobsByURL[url] else { return }
        queue.cancel(itemID: id)
    }

    // MARK: - Áudios recentes da pasta

    private func toggleRecent(_ url: URL) {
        if selectedRecent.contains(url) {
            selectedRecent.remove(url)
        } else {
            selectedRecent.insert(url)
        }
    }

    /// Enfileira preservando a ordem da lista (mais novo primeiro) — enfileirar
    /// na ordem do `Set` faria o lote sair embaralhado.
    private func enqueueRecent(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let chosen = Set(urls)
        let ordered = scanner.entries.map(\.url).filter { chosen.contains($0) }
        let finalOrder = ordered.isEmpty ? urls : ordered

        // Preserva a proteção individual mesmo se o lote contiver uma mistura
        // de arquivos locais e sincronizáveis. Agrupa trechos sem reordenar.
        let previousLocal = Set(queue.items.filter(\.localOnly).map(\.id))
        let jobs = finalOrder.map { url in
            let previous = jobsByURL[url].map { previousLocal.contains($0) } ?? false
            return (url, Self.keepLocal(preference: filesLocalOnly, previous: previous))
        }
        for url in finalOrder {
            if let previous = jobsByURL[url] { queue.remove(itemID: previous) }
        }

        var pending = jobs[...]
        while let first = pending.first {
            let batch = pending.prefix { $0.1 == first.1 }
            let urls = batch.map { $0.0 }
            let ids = queue.enqueue(urls: urls, mode: mode, numSpeakers: numSpeakersHint, localOnly: first.1)
            for (url, id) in zip(urls, ids) {
                jobsByURL[url] = id
                expandedRows.insert(url.path)
            }
            pending = pending.dropFirst(batch.count)
        }
        selectedRecent.subtract(chosen)
    }

    private func chooseWatchedFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Monitorar"
        panel.message = "Escolha a pasta onde seus áudios são baixados."
        panel.directoryURL = scanner.folderURL

        if panel.runModal() == .OK, let url = panel.url {
            scanner.folderURL = url
            selectedRecent.removeAll()
        }
    }

    private func openFilePicker() {
        let panel = NSOpenPanel()
        // Seleção múltipla: o caso real é baixar vários áudios do WhatsApp de
        // uma vez e transcrever o lote inteiro.
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.prompt = "Transcrever"
        panel.message = "Selecione um ou mais arquivos de áudio ou vídeo."

        // Permite todos os formatos aceitáveis + audio genérico (fallback)
        var types: [UTType] = [.audio]
        for ext in AudioFileTranscriber.supportedExtensions {
            if let ut = UTType(filenameExtension: ext) {
                types.append(ut)
            }
        }
        panel.allowedContentTypes = types

        if panel.runModal() == .OK, !panel.urls.isEmpty {
            enqueue(urls: panel.urls)
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard !providers.isEmpty else { return false }

        // `loadObject` resolve cada provider por callback e fora de ordem; o
        // coletor junta tudo e só então enfileira, preservando a ordem em que
        // os arquivos foram arrastados.
        let collector = DroppedURLCollector(expected: providers.count) { urls in
            enqueue(urls: urls)
        }
        for (index, provider) in providers.enumerated() {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                Task { @MainActor in
                    collector.set(url, at: index)
                }
            }
        }
        return true
    }

    private func enqueue(urls: [URL]) {
        guard !urls.isEmpty else { return }
        source = .attached
        let ids = queue.enqueue(urls: urls, mode: mode, numSpeakers: numSpeakersHint, localOnly: filesLocalOnly)
        // Foca o primeiro item novo para o detalhe não continuar preso num
        // resultado antigo enquanto o lote roda.
        if let first = ids.first {
            select(itemID: first)
        }
    }
}

/// Junta URLs resolvidas de forma assíncrona por vários `NSItemProvider`,
/// preservando a ordem original, e dispara o callback quando o último chega.
@MainActor
private final class DroppedURLCollector {
    private var urls: [URL?]
    private var remaining: Int
    private let onComplete: ([URL]) -> Void

    init(expected: Int, onComplete: @escaping ([URL]) -> Void) {
        self.urls = Array(repeating: nil, count: expected)
        self.remaining = expected
        self.onComplete = onComplete
    }

    func set(_ url: URL?, at index: Int) {
        guard index < urls.count, remaining > 0 else { return }
        urls[index] = url
        remaining -= 1
        guard remaining == 0 else { return }
        onComplete(urls.compactMap { $0 })
    }
}

// MARK: - Header

private struct AudioFileHeader: View {
    var body: some View {
        ZSPageHeader(
            title: "Transcrever arquivo de áudio",
            subtitle: "O áudio de arquivos e reuniões é processado neste Mac. A sincronização do histórico inclui apenas o texto e seus dados de identificação.",
            systemImage: "waveform.badge.plus",
            tone: .accent
        ) {
            VStack(alignment: .trailing, spacing: 6) {
                ZSStatusChip(text: "Áudio local", tone: .success, systemImage: "lock.fill")
                Text("WAV · MP3 · M4A · FLAC · OPUS")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

// MARK: - Drop zone

private struct AudioFileDropZone: View {
    /// Só visual: o `onDrop` fica na janela inteira (ver `AudioFileView.body`).
    let isDropTargeted: Bool
    let onPickFiles: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "waveform.badge.plus")
                .font(.system(size: 44, weight: .semibold))
                .foregroundStyle(isDropTargeted ? Color.accentColor : .secondary)
                .frame(width: 68, height: 68)
                .background(
                    RoundedRectangle(cornerRadius: ZSDesign.radius)
                        .fill((isDropTargeted ? Color.accentColor : Color.secondary).opacity(0.10))
                )

            Text("Arraste os arquivos de áudio aqui")
                .font(.title3.weight(.semibold))

            Text("Pode soltar vários de uma vez — eles entram numa fila e são transcritos em sequência.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            Button(action: onPickFiles) {
                Label("Selecionar arquivos...", systemImage: "folder")
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, minHeight: 240)
        .padding(24)
        .background(
            RoundedRectangle(cornerRadius: ZSDesign.radius)
                .fill(isDropTargeted ? Color.accentColor.opacity(0.10) : ZSDesign.cardBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: ZSDesign.radius)
                .strokeBorder(
                    isDropTargeted ? Color.accentColor : ZSDesign.hairline,
                    style: StrokeStyle(lineWidth: 2, dash: [8])
                )
        )
        .animation(.easeInOut(duration: 0.16), value: isDropTargeted)
    }
}

// MARK: - Helpers de fase

private func zsFormatDuration(_ seconds: Double) -> String {
    let total = Int(seconds.rounded())
    return String(format: "%d:%02d", total / 60, total % 60)
}

// MARK: - Processing

private struct AudioFileProcessingView: View {
    let phase: FileTranscriptionPhase
    var diarizationProgress: AudioFileTranscriber.DiarizationProgress? = nil
    let fileName: String
    let onCancel: () -> Void

    var body: some View {
        ZSSectionCard {
            VStack(spacing: 18) {
                ZSIconBadge(systemImage: "waveform.badge.magnifyingglass", tone: .accent)

                VStack(spacing: 5) {
                    Text(phaseDescription)
                        .font(.headline)
                        .multilineTextAlignment(.center)

                    if !fileName.isEmpty {
                        Text(fileName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                if let progress = phaseProgress {
                    VStack(spacing: 7) {
                        ProgressView(value: progress, total: 1.0)
                            .progressViewStyle(.linear)
                            .frame(maxWidth: 420)
                        Text("\(Int(progress * 100))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .controlSize(.large)
                }

                Button(role: .destructive, action: onCancel) {
                    Label("Cancelar", systemImage: "xmark.circle")
                }
                .padding(.top, 2)
            }
            .frame(maxWidth: .infinity, minHeight: 260)
        }
    }

    /// Progresso 0.0-1.0 da fase atual, ou nil se indeterminado
    private var phaseProgress: Double? {
        AudioFileView.phaseProgress(phase, diarizationProgress: diarizationProgress)
    }

    private var phaseDescription: String {
        AudioFileView.phaseDescription(phase, diarizationProgress: diarizationProgress)
    }
}

// MARK: - Result

private struct AudioFileResultView: View {
    let result: FileTranscriptionResult
    @Binding var speakerNames: [String: String]
    let currentRecordID: UUID?
    let appState: AppState
    @ObservedObject var speakerPlayer: SpeakerAudioPlayer
    let onRetryMissing: () -> Void
    let onTranscribeAnother: () -> Void

    var body: some View {
        ZSSectionCard {
            HStack(alignment: .center, spacing: 12) {
                ZSIconBadge(systemImage: result.segments?.isEmpty == false ? "person.2.wave.2" : "text.alignleft", tone: .success)

                VStack(alignment: .leading, spacing: 3) {
                    Text(result.sourceFileName)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack(spacing: 8) {
                        ZSStatusChip(text: String(format: "%.1fs", result.durationSeconds), tone: .neutral, systemImage: "clock")
                        ZSStatusChip(text: (result.segments?.count).map { "\($0) segmentos" } ?? "Texto corrido", tone: .info)
                    }
                }
                Spacer()
                Button(action: onTranscribeAnother) {
                    Label("Transcrever outro", systemImage: "arrow.counterclockwise")
                }
            }

            if !result.failedSegments.isEmpty {
                let intervals = result.failedSegments.map { interval in
                    "\(AudioFileTranscriber.formatTimestamp(interval.lowerBound)) a \(AudioFileTranscriber.formatTimestamp(interval.upperBound))"
                }.joined(separator: ", ")
                Label("Transcrição parcial. Faltou transcrever de \(intervals).", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(ZSDesign.warningAccent)
                    .fixedSize(horizontal: false, vertical: true)
                if result.meetingRecovery != nil {
                    Button("Repetir apenas os trechos que falharam", action: onRetryMissing)
                        .disabled(appState.fileQueue.isRunning)
                }
            }

            if let segments = result.segments, !segments.isEmpty {
                SpeakersPanel(
                    result: result,
                    segments: segments,
                    speakerNames: $speakerNames,
                    currentRecordID: currentRecordID,
                    appState: appState,
                    speakerPlayer: speakerPlayer
                )
            }

            HStack(spacing: 8) {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(result.exportedText(speakerNames: speakerNames), forType: .string)
                } label: {
                    Label("Copiar", systemImage: "doc.on.doc")
                }

                Button {
                    saveTxt(result: result, speakerNames: speakerNames)
                } label: {
                    Label("Baixar .txt", systemImage: "square.and.arrow.down")
                }

                if !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button {
                        let sourceText = result.exportedText(speakerNames: speakerNames)
                        appState.applyPromptToFileText(sourceText, sourceRecordID: currentRecordID)
                    } label: {
                        Label("Aplicar prompt LLM", systemImage: "sparkles")
                    }
                    .disabled(appState.isApplyingPrompt)
                    .help("Aplica o prompt ativo sobre o texto deste arquivo e copia o resultado para o clipboard")
                }
                Spacer()
            }

            Divider()

            if let segments = result.segments, !segments.isEmpty {
                MeetingResultView(segments: segments, speakerNames: speakerNames)
            } else {
                PlainResultView(text: result.text)
            }
        }
    }

    private func saveTxt(result: FileTranscriptionResult, speakerNames: [String: String]) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = URL(fileURLWithPath: result.sourceFileName)
            .deletingPathExtension()
            .lastPathComponent + ".txt"
        panel.canCreateDirectories = true

        if panel.runModal() == .OK, let url = panel.url {
            try? result.exportedText(speakerNames: speakerNames).write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

// MARK: - Speakers panel (modo Reunião)

private struct SpeakersPanel: View {
    let result: FileTranscriptionResult
    let segments: [TranscribedSegment]
    @Binding var speakerNames: [String: String]
    let currentRecordID: UUID?
    let appState: AppState
    @ObservedObject var speakerPlayer: SpeakerAudioPlayer

    var body: some View {
        let speakerIds = Array(Set(segments.map(\.speakerId))).sorted()
        VStack(alignment: .leading, spacing: 10) {
            Label("Interlocutores", systemImage: "person.2.fill")
                .font(.subheadline.weight(.semibold))
            VStack(spacing: 6) {
                ForEach(speakerIds, id: \.self) { speakerId in
                    SpeakerRow(
                        speakerId: speakerId,
                        result: result,
                        segments: segments,
                        speakerNames: $speakerNames,
                        currentRecordID: currentRecordID,
                        appState: appState,
                        speakerPlayer: speakerPlayer
                    )
                }
            }
            .padding(10)
            .background(ZSDesign.raisedBackground, in: RoundedRectangle(cornerRadius: ZSDesign.compactRadius))
            .overlay(
                RoundedRectangle(cornerRadius: ZSDesign.compactRadius)
                    .strokeBorder(ZSDesign.hairline)
            )
        }
    }
}

private struct SpeakerRow: View {
    let speakerId: String
    let result: FileTranscriptionResult
    let segments: [TranscribedSegment]
    @Binding var speakerNames: [String: String]
    let currentRecordID: UUID?
    let appState: AppState
    @ObservedObject var speakerPlayer: SpeakerAudioPlayer

    var body: some View {
        let isPlaying = speakerPlayer.playingSpeakerId == speakerId
        let nameBinding = Binding<String>(
            get: { speakerNames[speakerId] ?? speakerId },
            set: { newValue in
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                speakerNames[speakerId] = trimmed.isEmpty ? speakerId : trimmed
                if let id = currentRecordID {
                    appState.updateSpeakerNames(recordID: id, names: speakerNames)
                }
            }
        )
        HStack(spacing: 8) {
            Button {
                if isPlaying {
                    speakerPlayer.stop()
                } else {
                    let snippet = result.speakerPreviews[speakerId] ?? SpeakerSnippetBuilder.buildSnippet(
                        samples: result.samples,
                        segments: segments,
                        speakerId: speakerId
                    )
                    if !snippet.isEmpty {
                        speakerPlayer.play(samples: snippet, for: speakerId)
                    }
                }
            } label: {
                Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.title3)
                    .foregroundStyle(colorForSpeaker(speakerId))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isPlaying ? "Parar amostra de voz" : "Ouvir amostra de voz de \(nameBinding.wrappedValue)")

            TextField(speakerId, text: nameBinding)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 220)
                .accessibilityLabel("Nome do interlocutor \(speakerId)")

            Spacer()
        }
    }
}

// MARK: - Plain + Meeting views

private struct PlainResultView: View {
    let text: String

    var body: some View {
        ScrollView {
            Text(text)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .frame(minHeight: 280)
        .background(ZSDesign.raisedBackground, in: RoundedRectangle(cornerRadius: ZSDesign.radius))
        .overlay(
            RoundedRectangle(cornerRadius: ZSDesign.radius)
                .strokeBorder(ZSDesign.hairline)
        )
    }
}

private struct MeetingResultView: View {
    let segments: [TranscribedSegment]
    let speakerNames: [String: String]

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(segments) { segment in
                    MeetingSegmentRow(segment: segment, speakerNames: speakerNames)
                }
            }
            .padding()
        }
        .frame(minHeight: 280)
        .background(ZSDesign.raisedBackground, in: RoundedRectangle(cornerRadius: ZSDesign.radius))
        .overlay(
            RoundedRectangle(cornerRadius: ZSDesign.radius)
                .strokeBorder(ZSDesign.hairline)
        )
    }
}

private struct MeetingSegmentRow: View {
    let segment: TranscribedSegment
    let speakerNames: [String: String]

    var body: some View {
        let displayName = speakerNames[segment.speakerId] ?? segment.speakerId
        HStack(alignment: .top, spacing: 12) {
            // Badge colorida do speaker
            Text(displayName)
                .font(.caption)
                .fontWeight(.semibold)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(colorForSpeaker(segment.speakerId).opacity(0.16), in: Capsule())
                .foregroundStyle(colorForSpeaker(segment.speakerId))
                .frame(minWidth: 80, alignment: .leading)

            VStack(alignment: .leading, spacing: 2) {
                Text(AudioFileTranscriber.formatTimestamp(segment.startTimeSeconds))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .monospaced()

                Text(segment.text)
                    .textSelection(.enabled)
            }

            Spacer()
        }
    }
}

// MARK: - Error state

private struct AudioFileErrorView: View {
    let message: String
    let onRetry: () -> Void

    var body: some View {
        ZSSectionCard {
            VStack(spacing: 14) {
                ZSIconBadge(systemImage: "exclamationmark.triangle.fill", tone: .warning)
                Text("Não foi possível transcrever")
                    .font(.headline)
                Text(message)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Button(action: onRetry) {
                    Label("Tentar de novo", systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, minHeight: 240)
        }
    }
}

// MARK: - Speakers hint picker

private struct SpeakersHintPicker: View {
    @Binding var numSpeakersHint: Int?
    let isDisabled: Bool

    var body: some View {
        HStack(spacing: 8) {
            Text("Interlocutores:")
                .font(.caption)
                .foregroundStyle(.secondary)
            Picker("", selection: $numSpeakersHint) {
                Text("Automático").tag(Int?.none)
                Text("2").tag(Int?.some(2))
                Text("3").tag(Int?.some(3))
                Text("4").tag(Int?.some(4))
                Text("5").tag(Int?.some(5))
                Text("6").tag(Int?.some(6))
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("Número de interlocutores")
            .disabled(isDisabled)
        }
    }
}

// MARK: - Diarizer status

private struct DiarizerStatusSection: View {
    let diarizerState: DiarizationManager.ModelState
    let isPreparingDiarizer: Bool
    let onPrepare: () -> Void

    var body: some View {
        switch diarizerState {
        case .ready:
            Label("Modelos de diarização prontos", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .font(.caption)

        case .preparing(let progress):
            VStack(alignment: .leading, spacing: 6) {
                Label("Preparando modelos de diarização...", systemImage: "arrow.down.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.blue)
                ProgressView(value: progress, total: 1.0)
                    .progressViewStyle(.linear)
                    .frame(maxWidth: 360)
                Text(Self.diarizerProgressText(progress))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .monospaced()
            }

        case .notReady:
            VStack(alignment: .leading, spacing: 6) {
                Label("Modo Reunião precisa baixar modelos de diarização (~600 MB)", systemImage: "arrow.down.circle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Button(action: onPrepare) {
                    if isPreparingDiarizer {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text("Iniciando download...")
                        }
                    } else {
                        Text("Baixar modelos agora")
                    }
                }
                .disabled(isPreparingDiarizer)
            }

        case .error(let message):
            Label("Erro: \(message)", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .font(.caption)
        }
    }

    /// Texto descritivo do progresso de download (ex.: "243 MB de ~600 MB · 40%")
    private static func diarizerProgressText(_ progress: Double) -> String {
        let totalMB = DiarizationManager.expectedTotalBytes / 1_000_000
        let currentMB = Int64(Double(totalMB) * progress)
        let pct = Int(progress * 100)
        return "\(currentMB) MB de ~\(totalMB) MB · \(pct)%"
    }
}

// MARK: - Helpers compartilhados

/// Cores estáveis por speakerId (hash-based).
private func colorForSpeaker(_ speakerId: String) -> Color {
    let palette: [Color] = [.blue, .green, .orange, .purple, .pink, .teal, .red, .indigo]
    // hashValue muda entre execuções. O mesmo interlocutor deve manter a cor.
    let index = speakerId.utf8.reduce(0) { ($0 * 31 + Int($1)) % palette.count }
    return palette[index]
}


/// De onde vêm os arquivos. São as abas da tela porque é assim que o fluxo do
/// usuário se divide: o que caiu na pasta de downloads e o que ele anexou.
enum FileSource: String, CaseIterable, Identifiable {
    case folder
    case attached

    var id: String { rawValue }

    var title: String {
        switch self {
        case .folder: "Na pasta"
        case .attached: "Anexados"
        }
    }

    var icon: String {
        switch self {
        case .folder: "folder.fill"
        case .attached: "paperclip"
        }
    }
}

private struct FileSourceTabs: View {
    @Binding var source: FileSource
    let folderCount: Int
    let attachedCount: Int

    var body: some View {
        HStack(spacing: 8) {
            ForEach(FileSource.allCases) { candidate in
                let isActive = candidate == source
                let itemCount = count(for: candidate)
                Button {
                    source = candidate
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: candidate.icon)
                            .accessibilityHidden(true)
                        Text(candidate.title)
                        Text("\(itemCount)")
                            .font(.caption.monospacedDigit())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.primary.opacity(isActive ? 0.18 : 0.10)))
                    }
                    .font(.callout.weight(isActive ? .semibold : .regular))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(isActive ? ZSDesign.accent.opacity(0.22) : Color.secondary.opacity(0.10))
                    )
                    .foregroundStyle(isActive ? Color.primary : Color.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(candidate.title), \(itemCount) \(itemCount == 1 ? "item" : "itens")")
                .accessibilityAddTraits(isActive ? .isSelected : [])
                .accessibilityHint(isActive ? "Aba selecionada" : "Alterna para a aba \(candidate.title)")
            }
            Spacer()
        }
    }

    private func count(for source: FileSource) -> Int {
        switch source {
        case .folder: folderCount
        case .attached: attachedCount
        }
    }
}

/// Linha de arquivo com o texto aparecendo embaixo, tipo dropdown.
///
/// A fonte do resultado é pequena de propósito: o pedido é caber bastante
/// transcrição na tela sem precisar abrir outra janela.
private struct FileRow: View {
    let title: String
    let subtitle: String
    let item: FileTranscriptionQueue.Item?
    let isSelected: Bool
    let isActiveDetail: Bool
    let hasMeetingDetail: Bool
    let isExpanded: Bool
    let showsSelection: Bool
    let onToggleSelection: () -> Void
    let onSelectItem: () -> Void
    let onTranscribe: () -> Void
    let onRetryMissing: () -> Void
    let isQueueRunning: Bool
    let onToggleExpanded: () -> Void
    let onCopyText: (String) -> Void
    let onCancel: () -> Void

    private var hasResult: Bool { !(item?.result?.text ?? "").isEmpty }

    private var isRunning: Bool {
        switch item?.status {
        case .pending, .running: true
        default: false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                if showsSelection {
                    Button(action: onToggleSelection) {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(isSelected ? ZSDesign.accent : Color.secondary)
                            .imageScale(.large)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isSelected ? "Desmarcar \(title)" : "Selecionar \(title)")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.callout.weight(isActiveDetail ? .semibold : .regular))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(statusLine)
                        .font(.caption)
                        .foregroundStyle(statusColor)
                    if item?.localOnly == true {
                        Label("Somente neste Mac", systemImage: "lock.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if item?.result?.failedSegments.isEmpty == false {
                        Label("Transcrição parcial", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(ZSDesign.warningAccent)
                    }
                }

                Spacer()

                if isRunning {
                    ProgressView().controlSize(.small)
                    Button("Cancelar", action: onCancel).controlSize(.small)
                } else if hasResult {
                    Button(action: onToggleExpanded) {
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    }
                    .buttonStyle(.plain)
                    .help(isExpanded ? "Recolher" : "Ver transcrição")
                    .accessibilityLabel(isExpanded ? "Recolher transcrição de \(title)" : "Expandir transcrição de \(title)")
                    Button("Transcrever de novo", action: onTranscribe).controlSize(.small)
                } else {
                    Button("Transcrever", action: onTranscribe).controlSize(.small)
                }
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 4)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isActiveDetail ? ZSDesign.accent.opacity(0.10) : Color.clear)
            )
            .contentShape(Rectangle())
            .onTapGesture {
                if item != nil {
                    onSelectItem()
                }
                if hasResult {
                    onToggleExpanded()
                } else if showsSelection {
                    onToggleSelection()
                }
            }

            if !hasMeetingDetail, let result = item?.result, !result.failedSegments.isEmpty, result.meetingRecovery != nil {
                Button("Repetir apenas os trechos que falharam", action: onRetryMissing)
                    .controlSize(.small)
                    .disabled(isQueueRunning)
                    .padding(.bottom, 6)
            }

            if isExpanded, let text = item?.result?.text, !text.isEmpty {
                resultBlock(text)
            }
        }
    }

    private var statusLine: String {
        switch item?.status {
        case .failed(let message): message
        case .cancelled: "Cancelado"
        case .running:
            item?.phase.map {
                AudioFileView.phaseDescription($0, diarizationProgress: item?.diarizationProgress)
            } ?? "Transcrevendo..."
        case .pending: "Na fila"
        default: subtitle
        }
    }

    private var statusColor: Color {
        switch item?.status {
        case .failed: .red
        case .cancelled: .orange
        default: .secondary
        }
    }

    @ViewBuilder
    private func resultBlock(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(text)
                .font(.system(size: 11))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8) {
                Text("\(text.count) caracteres")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Copiar") {
                    onCopyText(text)
                }
                .controlSize(.small)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.10)))
        .padding(.bottom, 8)
    }
}
