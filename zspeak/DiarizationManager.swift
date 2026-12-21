import Foundation
import FluidAudio
import os

/// Segmento de fala com identificação do interlocutor
/// Abstração local desacoplada de `TimedSpeakerSegment` do FluidAudio
struct SpeakerSegment: Identifiable, Sendable, Equatable {
    let id = UUID()
    let speakerId: String        // Ex.: "Speaker 0", "Speaker 1"
    let startTimeSeconds: Double
    let endTimeSeconds: Double

    var durationSeconds: Double { endTimeSeconds - startTimeSeconds }

    static func == (lhs: SpeakerSegment, rhs: SpeakerSegment) -> Bool {
        lhs.speakerId == rhs.speakerId
            && lhs.startTimeSeconds == rhs.startTimeSeconds
            && lhs.endTimeSeconds == rhs.endTimeSeconds
    }
}

/// Wrapper para `OfflineDiarizerManager` do FluidAudio
/// - Baixa modelos sob demanda (~600 MB: pyannote segmentation + WeSpeaker + FBank + PLDA)
/// - Armazena em ~/Library/Application Support/zspeak/Models/diarizer/
/// - Idle timer descarrega o modelo após 120s sem uso (similar ao LLMCorrectionManager)
actor DiarizationManager {

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.zspeak",
        category: "DiarizationManager"
    )

    enum ModelState: Sendable, Equatable {
        case notReady
        case preparing(progress: Double)
        case ready
        case error(String)
    }

    enum DiarizerError: LocalizedError {
        case modelNotReady
        case preparationFailed(String)
        case processingFailed(String)

        var errorDescription: String? {
            switch self {
            case .modelNotReady:
                return "Modelo de diarização não está pronto."
            case .preparationFailed(let reason):
                return "Falha ao preparar modelos de diarização: \(reason)"
            case .processingFailed(let reason):
                return "Falha ao identificar interlocutores: \(reason)"
            }
        }
    }

    /// Backend injetável para testes unitários sem baixar/carregar modelos CoreML (~600 MB).
    struct Runner: Sendable {
        let process: @Sendable ([Float], (@Sendable (Int, Int) -> Void)?) async throws -> [SpeakerSegment]
    }

    struct Backend: Sendable {
        let loadModels: @Sendable (URL) async throws -> any Sendable
        let makeRunner: @Sendable (any Sendable, Int?) -> Runner

        private final class LiveManagerBox: @unchecked Sendable {
            let manager: OfflineDiarizerManager
            init(_ manager: OfflineDiarizerManager) {
                self.manager = manager
            }
        }

        static let live = Backend(
            loadModels: { directory in
                try await DiarizationManager.loadModelsWithFallback(directory: directory)
            },
            makeRunner: { rawModels, numSpeakers in
                guard let models = rawModels as? OfflineDiarizerModels else {
                    return Runner { _, _ in throw DiarizerError.modelNotReady }
                }
                let manager = OfflineDiarizerManager(config: DiarizationManager.makeConfig(numSpeakers: numSpeakers))
                manager.initialize(models: models)
                let box = LiveManagerBox(manager)
                return Runner { samples, progressCallback in
                    let result = try await box.manager.process(
                        audio: samples,
                        progressCallback: progressCallback
                    )
                    return DiarizationManager.mapSegments(result.segments)
                }
            }
        )
    }

    /// Diretório exclusivo do zspeak para modelos de diarização
    static let modelsDirectory: URL = {
        let base = SafePath.firstURL(for: .applicationSupportDirectory)
        return base.appendingPathComponent("zspeak", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
            .appendingPathComponent("diarizer", isDirectory: true)
    }()

    /// Tamanho total esperado dos modelos pyannote 3.1 + WeSpeaker + FBank + PLDA (~600 MB)
    /// Usado para calcular % de progresso baseado no tamanho em disco durante o download.
    static let expectedTotalBytes: Int64 = 600_000_000

    /// Tempo ocioso padrão antes de descarregar o manager (segundos)
    private static let defaultIdleTimeout: TimeInterval = 120

    private let idleTimeout: TimeInterval
    private let backend: Backend
    private(set) var modelState: ModelState = .notReady
    private var cachedModels: (any Sendable)?
    private var runner: Runner?
    private var prepareTask: Task<Void, Error>?
    private var idleTimer: Task<Void, Never>?
    private var idleTimerGeneration: UInt64 = 0
    private var modelsGeneration: UInt64 = 0
    /// Contador de diarizações ativas — impede descarregar os modelos durante reuniões longas.
    private(set) var activeDiarizeCount: Int = 0
    /// Última hint de numSpeakers usada para construir o runner (nil = auto)
    private var currentNumSpeakers: Int?

    init(idleTimeout: TimeInterval = DiarizationManager.defaultIdleTimeout, backend: Backend = .live) {
        self.idleTimeout = idleTimeout
        self.backend = backend
    }

    /// Carrega os modelos com 1 tentativa de fallback (limpeza de cache corrompido),
    /// reproduzindo o comportamento de `OfflineDiarizerManager.prepareModels(directory:)`.
    private static func loadModelsWithFallback(directory: URL) async throws -> OfflineDiarizerModels {
        do {
            return try await OfflineDiarizerModels.load(from: directory)
        } catch {
            Self.logger.error("Falha inicial ao carregar diarizer: \(error.localizedDescription, privacy: .public). Tentando fallback.")
            let repoDir = directory.appendingPathComponent(Repo.diarizer.folderName, isDirectory: true)
            try? FileManager.default.removeItem(at: repoDir)
            return try await OfflineDiarizerModels.load(from: directory)
        }
    }

    /// Config tunada do zspeak: threshold mais alto que o default 0.6 do pyannote/community
    /// para reduzir over-segmentation (uma pessoa fragmentada em vários speakers).
    /// minGapDurationSeconds maior funde segmentos consecutivos do mesmo speaker.
    /// Se `numSpeakers` for fornecido, é forçado e elimina ambiguidade.
    static func makeConfig(numSpeakers: Int? = nil) -> OfflineDiarizerConfig {
        let community = OfflineDiarizerConfig.Clustering.community
        return OfflineDiarizerConfig(
            clustering: OfflineDiarizerConfig.Clustering(
                threshold: 0.7,  // 0.6 default → 0.7 menos sensível, junta mais
                warmStartFa: community.warmStartFa,
                warmStartFb: community.warmStartFb,
                minSpeakers: nil,
                maxSpeakers: nil,
                numSpeakers: numSpeakers
            ),
            postProcessing: OfflineDiarizerConfig.PostProcessing(
                minGapDurationSeconds: 0.5,  // 0.1 default → 0.5 funde gaps curtos do mesmo speaker
                exclusiveSegments: true
            )
        )
    }

    /// Verifica se os modelos já estão baixados em disco (sem carregar na memória)
    nonisolated func areModelsDownloaded() -> Bool {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(at: Self.modelsDirectory, includingPropertiesForKeys: nil) else {
            return false
        }
        // Heurística simples: pasta existe e contém pelo menos um arquivo .mlmodelc ou .mlpackage
        return contents.contains { url in
            let ext = url.pathExtension.lowercased()
            return ext == "mlmodelc" || ext == "mlpackage"
        }
    }

    /// Tamanho total dos modelos de diarização em disco (bytes)
    nonisolated func modelsSizeOnDisk() -> Int64? {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: Self.modelsDirectory, includingPropertiesForKeys: [.fileSizeKey]) else {
            return nil
        }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    /// Baixa e carrega os modelos de diarização
    /// Primeira execução: ~600 MB de download + compilação CoreML (pode demorar 1-3 minutos)
    /// O `modelState` é atualizado para `.preparing(progress:)` em tempo real durante o download
    /// (polling do tamanho em disco vs `expectedTotalBytes`).
    func prepare() async throws {
        if runner != nil, cachedModels != nil, case .ready = modelState {
            refreshIdleTimer()
            return
        }

        if let existingTask = prepareTask {
            try await existingTask.value
            return
        }

        // Cria diretório se não existir
        try? FileManager.default.createDirectory(
            at: Self.modelsDirectory,
            withIntermediateDirectories: true
        )

        cancelIdleTimer()
        modelState = .preparing(progress: 0)
        Self.logger.info("Preparando modelos de diarização em \(Self.modelsDirectory.path, privacy: .public)")

        // Inicia task de polling do tamanho em disco para atualizar progresso
        let progressTask = startProgressPolling()
        let generation = modelsGeneration
        let loader = backend.loadModels
        let directory = Self.modelsDirectory

        let task = Task { [weak self] in
            defer { progressTask.cancel() }
            do {
                let loadedModels = try await loader(directory)
                guard let self else { throw CancellationError() }
                try await self.finishPrepare(models: loadedModels, generation: generation)
            } catch is CancellationError {
                await self?.clearPrepareTaskIfMatching(generation: generation, error: nil)
                throw CancellationError()
            } catch {
                let description = error.localizedDescription
                await self?.clearPrepareTaskIfMatching(generation: generation, error: description)
                Self.logger.error("Falha ao preparar diarizer: \(description, privacy: .public)")
                throw DiarizerError.preparationFailed(description)
            }
        }
        prepareTask = task
        try await task.value
    }

    private func finishPrepare(models: any Sendable, generation: UInt64) throws {
        guard generation == modelsGeneration else {
            throw CancellationError()
        }
        self.cachedModels = models
        self.runner = backend.makeRunner(models, currentNumSpeakers)
        self.modelState = .ready
        self.prepareTask = nil
        refreshIdleTimer()
        Self.logger.info("Modelos de diarização carregados")
    }

    private func clearPrepareTaskIfMatching(generation: UInt64, error: String?) {
        guard generation == modelsGeneration else { return }
        self.prepareTask = nil
        if let error {
            self.modelState = .error(error)
        } else if runner == nil {
            self.modelState = .notReady
        }
    }

    /// Inicia uma task que polla o tamanho do diretório a cada 500ms e atualiza modelState
    /// com o progresso baseado em `expectedTotalBytes`. Para automaticamente quando cancelada.
    private func startProgressPolling() -> Task<Void, Never> {
        Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let currentBytes = self.currentBytesOnDisk()
                let progress = Self.computeProgress(currentBytes: currentBytes)
                await self.updateProgress(progress)
                try? await Task.sleep(nanoseconds: 500_000_000) // 500ms
            }
        }
    }

    private func updateProgress(_ progress: Double) {
        // Só atualiza se ainda está em preparing (não sobrescreve .ready/.error vindos do prepare())
        if case .preparing = modelState {
            modelState = .preparing(progress: progress)
        }
    }

    /// Soma o tamanho de todos os arquivos no diretório de modelos.
    /// Versão nonisolated para uso em Task externa (mesma lógica de modelsSizeOnDisk).
    nonisolated private func currentBytesOnDisk() -> Int64 {
        return Self.directoryByteCount(Self.modelsDirectory)
    }

    /// Função pura para calcular tamanho total recursivamente
    nonisolated static func directoryByteCount(_ url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if values?.isRegularFile == true, let size = values?.fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    /// Função pura — calcula progresso 0.0-0.95 baseado em bytes baixados vs total esperado.
    /// Cap em 0.95 para deixar margem para a fase de compilação CoreML que vem depois.
    nonisolated static func computeProgress(currentBytes: Int64, expected: Int64 = expectedTotalBytes) -> Double {
        guard expected > 0 else { return 0 }
        let ratio = Double(currentBytes) / Double(expected)
        return min(0.95, max(0.0, ratio))
    }

    /// Diariza áudio PCM 16 kHz mono float32
    /// - Parameters:
    ///   - numSpeakers: se conhecido, força exatamente N speakers (elimina over-segmentation).
    ///     Se nil, deixa o clustering decidir automaticamente.
    ///   - progressCallback: callback opcional com `(chunksProcessed, totalChunks)` da segmentação.
    /// Retorna lista de segmentos ordenados por tempo de início.
    func diarize(
        samples: [Float],
        numSpeakers: Int? = nil,
        progressCallback: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws -> [SpeakerSegment] {
        activeDiarizeCount += 1
        cancelIdleTimer()
        defer {
            activeDiarizeCount = max(0, activeDiarizeCount - 1)
            if activeDiarizeCount == 0 && runner != nil && prepareTask == nil {
                refreshIdleTimer()
            }
        }

        if cachedModels == nil {
            try await prepare()
            // `prepare()` suspende o timer somente enquanto carrega; durante a
            // diarização em curso o contador ativo mantém o idleTimer desligado.
            cancelIdleTimer()
        }

        guard let models = cachedModels else {
            throw DiarizerError.modelNotReady
        }

        // Se a hint mudou, recria apenas o runner/config reutilizando os modelos em cache
        // (evita recarregar ~600 MB e recompilar CoreML).
        if numSpeakers != currentNumSpeakers || runner == nil {
            currentNumSpeakers = numSpeakers
            self.runner = backend.makeRunner(models, numSpeakers)
            self.modelState = .ready
            Self.logger.info("Diarizer reconfigurado com numSpeakers=\(numSpeakers.map(String.init) ?? "auto", privacy: .public) sem recarregar modelos")
        }

        guard let activeRunner = runner else {
            throw DiarizerError.modelNotReady
        }

        return try await performDiarization(
            runner: activeRunner,
            samples: samples,
            progressCallback: progressCallback
        )
    }

    /// Executa a diarização fora do isolamento do actor — o snapshot local de `runner`
    /// impede que uma reconfiguração concorrente de `numSpeakers` troque a instância em uso.
    nonisolated private func performDiarization(
        runner: Runner,
        samples: [Float],
        progressCallback: (@Sendable (Int, Int) -> Void)?
    ) async throws -> [SpeakerSegment] {
        do {
            return try await runner.process(samples, progressCallback)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw DiarizerError.processingFailed(error.localizedDescription)
        }
    }

    /// Remove modelos de diarização do disco
    func deleteModels() async throws {
        modelsGeneration &+= 1
        prepareTask?.cancel()
        prepareTask = nil
        // Descarrega modelos em cache antes de apagar
        self.cachedModels = nil
        self.runner = nil
        self.modelState = .notReady
        cancelIdleTimer()

        let fm = FileManager.default
        if fm.fileExists(atPath: Self.modelsDirectory.path) {
            try fm.removeItem(at: Self.modelsDirectory)
        }
    }

    /// Mapeia segmentos do FluidAudio para o tipo local, filtrando segmentos vazios
    /// e ordenando por `startTimeSeconds`. Função pura — testável sem carregar modelo.
    static func mapSegments(_ segments: [TimedSpeakerSegment]) -> [SpeakerSegment] {
        segments
            .filter { $0.endTimeSeconds > $0.startTimeSeconds }
            .sorted { $0.startTimeSeconds < $1.startTimeSeconds }
            .map {
                SpeakerSegment(
                    speakerId: $0.speakerId,
                    startTimeSeconds: Double($0.startTimeSeconds),
                    endTimeSeconds: Double($0.endTimeSeconds)
                )
            }
    }

    /// Extrai um slice de samples a partir de um range em segundos. Função pura — testável.
    static func slice(
        samples: [Float],
        from startSeconds: Double,
        to endSeconds: Double,
        sampleRate: Int = 16000,
        paddingSeconds: Double = 0
    ) -> [Float] {
        let totalSamples = samples.count
        let paddedStart = startSeconds - max(0, paddingSeconds)
        let paddedEnd = endSeconds + max(0, paddingSeconds)
        let startIdx = max(0, min(totalSamples, Int(paddedStart * Double(sampleRate))))
        let endIdx = max(startIdx, min(totalSamples, Int(paddedEnd * Double(sampleRate))))
        guard endIdx > startIdx else { return [] }
        return Array(samples[startIdx..<endIdx])
    }

    // MARK: - Idle timer

    private func cancelIdleTimer() {
        idleTimerGeneration &+= 1
        idleTimer?.cancel()
        idleTimer = nil
    }

    private func refreshIdleTimer() {
        cancelIdleTimer()
        guard activeDiarizeCount == 0, prepareTask == nil, runner != nil else { return }
        let generation = idleTimerGeneration
        let timeout = idleTimeout
        idleTimer = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(timeout))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.unload(generation: generation)
        }
    }

    private func unload(generation: UInt64) {
        guard generation == idleTimerGeneration,
              activeDiarizeCount == 0,
              prepareTask == nil,
              runner != nil else { return }
        Self.logger.info("Descarregando diarizer após idle timeout")
        idleTimer = nil
        runner = nil
        cachedModels = nil
        modelState = .notReady
    }
}
