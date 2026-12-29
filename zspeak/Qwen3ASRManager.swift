import Foundation
import Hub
import MLX
import MLXLMCommon
import os

/// Wrapper controlado para atravessar fronteiras de concorrência sob isolamento do ator `Qwen3ASRManager`.
private struct Qwen3ModelBox: @unchecked Sendable {
    let model: Qwen3ASRModel
}

/// Gerencia download, cache em disco, carga em memória e inferência local do Qwen3-ASR 1.7B via MLX Swift.
///
/// O cache fica isolado em `~/Library/Caches/zspeak-asr/models` para nunca colidir com
/// `LLMCorrectionManager` (`~/Library/Caches/models`).
actor Qwen3ASRManager {
    private static let logger = Logger(subsystem: "com.zspeak", category: "Qwen3ASRManager")

    static let missingMetallibMessage =
        "Qwen3-ASR 1.7B indisponível: o app foi gerado sem os shaders do MLX. Instale o Metal Toolchain e gere o app novamente."

    typealias ModelLoader = @Sendable (
        _ repoID: String,
        _ hubDownloadBase: URL,
        _ onProgress: @escaping @Sendable (LLMDownloadProgressSnapshot) -> Void
    ) async throws -> Qwen3ASRModel

    typealias StateChangeHandler = @Sendable (
        _ sequence: UInt64,
        _ state: ASRModelState,
        _ progress: LLMDownloadProgressSnapshot?
    ) -> Void

    private let repoID: String
    /// Diretório raiz onde ficam os repositórios ASR (`.../zspeak-asr/models`).
    private let cacheBaseDirectory: URL
    /// Diretório pai passado ao `HubApi(downloadBase:)` — sempre garante que
    /// `hub.localRepoLocation(repo)` coincida 1:1 com `validatedCacheDirectory()`.
    private let hubDownloadBase: URL
    private let runtimeResourceValidator: @Sendable () throws -> Void
    private let modelLoader: ModelLoader
    private var isInferenceBusy = false
    private var inferenceWaiters: [CheckedContinuation<Void, Never>] = []

    private(set) var modelState: ASRModelState = .notDownloaded
    private var loadedModel: Qwen3ASRModel?
    private var downloadProgress: LLMDownloadProgressSnapshot?
    private var activeDownloadTask: Task<Void, Error>?
    private var activeLoadTask: Task<Void, Error>?
    private var downloadGeneration: UInt64 = 0
    private var loadGeneration: UInt64 = 0
    private var stateSequence: UInt64 = 0

    /// Observador opcional disparado em ordem monotônica sempre que estado ou progresso mudam.
    private var onStateChange: StateChangeHandler?

    /// Diretório isolado exclusivo de modelos ASR MLX (`~/Library/Caches/zspeak-asr/models`).
    static func defaultModelCacheBaseDirectory() -> URL {
        SafePath.firstURL(for: .cachesDirectory)
            .appendingPathComponent("zspeak-asr", isDirectory: true)
            .appendingPathComponent("models", isDirectory: true)
    }

    private static func normalizedCacheDirectories(from requestedBase: URL) -> (modelsBase: URL, hubBase: URL) {
        let standardized = requestedBase.standardizedFileURL
        if standardized.lastPathComponent == "models" {
            return (modelsBase: standardized, hubBase: standardized.deletingLastPathComponent())
        }
        return (
            modelsBase: standardized.appendingPathComponent("models", isDirectory: true),
            hubBase: standardized
        )
    }

    private static func defaultRuntimeResourceValidator() throws {
        guard MLXRuntimeResources.loadableMetallibURL() != nil else {
            throw Qwen3ASRError.runtimeUnavailable(Self.missingMetallibMessage)
        }
    }

    private static let defaultModelLoader: ModelLoader = { repoID, hubDownloadBase, onProgress in
        let hub = HubApi(downloadBase: hubDownloadBase)
        let repo = Hub.Repo(id: repoID)
        let localDir = hub.localRepoLocation(repo)
        let patterns = ["*.safetensors", "*.json", "*.txt", "*.jinja"]

        let modelDirectory: URL
        if Qwen3ASRManager.hasCompleteModelFiles(at: localDir) {
            // Cache completo já existe em disco: carrega 100% offline sem consultar a rede.
            modelDirectory = localDir
        } else {
            modelDirectory = try await hub.snapshot(
                from: repo,
                revision: "main",
                matching: patterns
            ) { progress in
                let snapshot = LLMDownloadProgressSnapshot(
                    fraction: progress.fractionCompleted,
                    completedBytes: progress.completedUnitCount,
                    totalBytes: progress.totalUnitCount
                )
                onProgress(snapshot)
            }
        }

        try Task.checkCancellation()
        return try await Qwen3ASRModel.loadFromDirectory(modelDirectory, hub: hub)
    }

    init(
        repoID: String = ASRModelOption.qwen3ASR1_7BRepoID,
        cacheBaseDirectory: URL? = nil,
        runtimeResourceValidator: (@Sendable () throws -> Void)? = nil,
        modelLoader: ModelLoader? = nil
    ) {
        let dirs = Self.normalizedCacheDirectories(
            from: cacheBaseDirectory ?? Self.defaultModelCacheBaseDirectory()
        )
        self.repoID = repoID
        self.cacheBaseDirectory = dirs.modelsBase
        self.hubDownloadBase = dirs.hubBase
        self.runtimeResourceValidator = runtimeResourceValidator ?? Self.defaultRuntimeResourceValidator
        self.modelLoader = modelLoader ?? Self.defaultModelLoader
        self.modelState = Self.cachedState(for: repoID, cacheBaseDirectory: self.cacheBaseDirectory)
    }

    func setOnStateChange(_ handler: StateChangeHandler?) {
        onStateChange = handler
        stateSequence &+= 1
        handler?(stateSequence, modelState, downloadProgress)
    }

    private func updateState(
        _ newState: ASRModelState,
        progress: LLMDownloadProgressSnapshot? = nil
    ) {
        stateSequence &+= 1
        modelState = newState
        downloadProgress = progress
        onStateChange?(stateSequence, newState, progress)
    }

    func downloadProgressSnapshot() -> LLMDownloadProgressSnapshot? {
        downloadProgress
    }

    func isDownloadedOnDisk() -> Bool {
        guard let dir = validatedCacheDirectory() else { return false }
        return Self.hasCompleteModelFiles(at: dir)
    }

    func modelSizeOnDisk() -> Int64? {
        guard let dir = validatedCacheDirectory(),
              FileManager.default.fileExists(atPath: dir.path)
        else {
            return nil
        }
        return Self.directorySizeBytes(at: dir)
    }

    // MARK: - Download / Load / Unload / Delete

    func downloadModel() async throws {
        if let existing = activeDownloadTask {
            let expectedGeneration = downloadGeneration
            try await withTaskCancellationHandler {
                try await existing.value
            } onCancel: {
                // Cancelar um aguardador não cancela o download compartilhado;
                // cancelamento explícito passa por `cancelDownloadAndCleanup()`.
            }
            guard expectedGeneration == downloadGeneration,
                  case .ready = modelState,
                  loadedModel != nil
            else {
                throw CancellationError()
            }
            return
        }

        let recoveringFromError: Bool
        switch modelState {
        case .ready where loadedModel != nil:
            return
        case .ready, .downloaded, .loading:
            try await loadModel()
            return
        case .downloading:
            return
        case .notDownloaded:
            recoveringFromError = false
        case .error:
            recoveringFromError = true
        }

        try runtimeResourceValidator()
        guard validatedCacheDirectory() != nil else {
            throw Qwen3ASRError.invalidRepositoryID(repoID)
        }

        // Ao tentar novamente após erro (ex.: cache corrompido ou truncado), limpa
        // o diretório local antes de baixar para impedir loop permanente no ramo offline.
        if recoveringFromError {
            try? cleanupCacheDirectory()
        }

        let hubBase = hubDownloadBase
        let repo = repoID
        let loader = modelLoader
        downloadGeneration &+= 1
        let generation = downloadGeneration

        Self.logger.info("Iniciando download do Qwen3-ASR 1.7B (\(repo, privacy: .public))")
        updateState(
            .downloading(progress: 0),
            progress: LLMDownloadProgressSnapshot(fraction: 0, completedBytes: nil, totalBytes: nil)
        )

        let progressCallback: @Sendable (LLMDownloadProgressSnapshot) -> Void = { [weak self] snapshot in
            Task { [weak self] in
                await self?.applyDownloadProgress(snapshot, generation: generation)
            }
        }

        // A tarefa compartilhada comita `loadedModel` e `.ready` no ator ANTES de
        // encerrar, garantindo que todos os aguardadores coalescidos acordem com o
        // estado final já publicado, independente da ordem de escalonamento.
        let task = Task<Void, Error> {
            do {
                let loaded = try await loader(repo, hubBase, progressCallback)
                try self.finishDownload(box: Qwen3ModelBox(model: loaded), generation: generation)
            } catch is CancellationError {
                self.handleDownloadCancellation(generation: generation)
                throw CancellationError()
            } catch {
                try self.handleDownloadFailure(error, generation: generation)
                throw error
            }
        }
        activeDownloadTask = task

        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }

        guard generation == downloadGeneration,
              case .ready = modelState,
              loadedModel != nil
        else {
            throw CancellationError()
        }
    }

    private func finishDownload(box: Qwen3ModelBox, generation: UInt64) throws {
        guard generation == downloadGeneration else {
            throw CancellationError()
        }
        try Task.checkCancellation()
        activeDownloadTask = nil
        loadedModel = box.model
        updateState(.ready, progress: nil)
        Self.logger.info("Qwen3-ASR 1.7B baixado e pronto para transcrição")
    }

    private func handleDownloadCancellation(generation: UInt64) {
        guard generation == downloadGeneration else { return }
        activeDownloadTask = nil
        loadedModel = nil
        try? cleanupCacheDirectory()
        updateState(.notDownloaded, progress: nil)
        Self.logger.info("Download do Qwen3-ASR 1.7B cancelado")
    }

    private func handleDownloadFailure(_ error: Error, generation: UInt64) throws {
        guard generation == downloadGeneration else {
            throw CancellationError()
        }
        activeDownloadTask = nil
        if Task.isCancelled {
            loadedModel = nil
            try? cleanupCacheDirectory()
            updateState(.notDownloaded, progress: nil)
            throw CancellationError()
        }
        updateState(.error(error.localizedDescription), progress: nil)
        Self.logger.error("Erro ao baixar Qwen3-ASR 1.7B: \(error.localizedDescription, privacy: .public)")
    }

    func cancelDownloadAndCleanup() async throws {
        // Cancela e invalida gerações ANTES de adquirir `inferenceLock` para nunca
        // inverter a ordem das travas com `transcribe()` ou `loadModel()`.
        downloadGeneration &+= 1
        let downloadTask = activeDownloadTask
        activeDownloadTask = nil
        downloadTask?.cancel()

        loadGeneration &+= 1
        let loadTask = activeLoadTask
        activeLoadTask = nil
        loadTask?.cancel()

        await acquireInferenceLock()
        defer { releaseInferenceLock() }

        // Aguarda encerramento cooperativo antes de limpar o diretório,
        // evitando que escritas tardias do snapshot recriem arquivos órfãos.
        if let downloadTask {
            _ = try? await downloadTask.value
        }
        if let loadTask {
            _ = try? await loadTask.value
        }

        let hadLoadedModel = loadedModel != nil
        loadedModel = nil
        clearMetalCacheIfSafe(hadLoadedModel: hadLoadedModel)
        try cleanupCacheDirectory()
        updateState(.notDownloaded, progress: nil)
    }

    func loadModel() async throws {
        if case .ready = modelState, loadedModel != nil { return }

        if let existingDownload = activeDownloadTask {
            let expectedGeneration = downloadGeneration
            try await existingDownload.value
            try Task.checkCancellation()
            guard expectedGeneration == downloadGeneration,
                  case .ready = modelState,
                  loadedModel != nil
            else {
                throw CancellationError()
            }
            return
        }

        if let existingLoad = activeLoadTask {
            let expectedGeneration = loadGeneration
            try await existingLoad.value
            try Task.checkCancellation()
            guard expectedGeneration == loadGeneration,
                  case .ready = modelState,
                  loadedModel != nil
            else {
                throw CancellationError()
            }
            return
        }

        try runtimeResourceValidator()
        guard let cacheDir = validatedCacheDirectory(),
              Self.hasCompleteModelFiles(at: cacheDir)
        else {
            updateState(.notDownloaded, progress: nil)
            throw Qwen3ASRError.incompleteModelFiles("Baixe o Qwen3-ASR 1.7B antes de ativá-lo.")
        }

        let hubBase = hubDownloadBase
        let repo = repoID
        let loader = modelLoader
        loadGeneration &+= 1
        let generation = loadGeneration

        Self.logger.info("Carregando Qwen3-ASR 1.7B em memória")
        updateState(.loading, progress: nil)

        let task = Task<Void, Error> {
            do {
                let loaded = try await loader(repo, hubBase) { _ in }
                try self.finishLoad(box: Qwen3ModelBox(model: loaded), generation: generation)
            } catch is CancellationError {
                self.handleLoadCancellation(generation: generation)
                throw CancellationError()
            } catch {
                try self.handleLoadFailure(error, generation: generation)
                throw error
            }
        }
        activeLoadTask = task

        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }

        guard generation == loadGeneration,
              case .ready = modelState,
              loadedModel != nil
        else {
            throw CancellationError()
        }
    }

    private func finishLoad(box: Qwen3ModelBox, generation: UInt64) throws {
        guard generation == loadGeneration else {
            throw CancellationError()
        }
        try Task.checkCancellation()
        activeLoadTask = nil
        loadedModel = box.model
        updateState(.ready, progress: nil)
        Self.logger.info("Qwen3-ASR 1.7B carregado em memória")
    }

    private func handleLoadCancellation(generation: UInt64) {
        guard generation == loadGeneration else { return }
        activeLoadTask = nil
        let fallback = Self.cachedState(for: repoID, cacheBaseDirectory: cacheBaseDirectory)
        updateState(fallback, progress: nil)
    }

    private func handleLoadFailure(_ error: Error, generation: UInt64) throws {
        guard generation == loadGeneration else {
            throw CancellationError()
        }
        activeLoadTask = nil
        if Task.isCancelled {
            let fallback = Self.cachedState(for: repoID, cacheBaseDirectory: cacheBaseDirectory)
            updateState(fallback, progress: nil)
            throw CancellationError()
        }
        updateState(.error(error.localizedDescription), progress: nil)
        Self.logger.error("Erro ao carregar Qwen3-ASR 1.7B: \(error.localizedDescription, privacy: .public)")
    }

    func unloadModel() async {
        // Invalida e cancela carga pendente antes de adquirir `inferenceLock`.
        loadGeneration &+= 1
        let loadTask = activeLoadTask
        activeLoadTask = nil
        loadTask?.cancel()

        await acquireInferenceLock()
        defer { releaseInferenceLock() }

        let hadLoadedModel = loadedModel != nil
        loadedModel = nil
        clearMetalCacheIfSafe(hadLoadedModel: hadLoadedModel)

        switch modelState {
        case .ready, .loading:
            updateState(
                Self.cachedState(for: repoID, cacheBaseDirectory: cacheBaseDirectory),
                progress: nil
            )
        case .notDownloaded, .downloading, .downloaded, .error:
            break
        }
        Self.logger.info("Qwen3-ASR 1.7B descarregado da memória")
    }

    func deleteModel() async throws {
        // Invalida e cancela operações em voo ANTES de adquirir `inferenceLock`.
        downloadGeneration &+= 1
        let downloadTask = activeDownloadTask
        activeDownloadTask = nil
        downloadTask?.cancel()

        loadGeneration &+= 1
        let loadTask = activeLoadTask
        activeLoadTask = nil
        loadTask?.cancel()

        await acquireInferenceLock()
        defer { releaseInferenceLock() }

        if let downloadTask {
            _ = try? await downloadTask.value
        }
        if let loadTask {
            _ = try? await loadTask.value
        }

        let hadLoadedModel = loadedModel != nil
        loadedModel = nil
        clearMetalCacheIfSafe(hadLoadedModel: hadLoadedModel)
        try cleanupCacheDirectory()
        updateState(.notDownloaded, progress: nil)
        Self.logger.info("Cache local do Qwen3-ASR 1.7B removido")
    }

    private func clearMetalCacheIfSafe(hadLoadedModel: Bool) {
        guard hadLoadedModel, MLXRuntimeResources.loadableMetallibURL() != nil else { return }
        Memory.clearCache()
    }

    // MARK: - Inferência

    /// Garante que o modelo está carregado fora do `inferenceLock` para eliminar
    /// qualquer risco de inversão de trava com cancelamento, unload ou exclusão.
    private func ensureModelLoadedForTranscription() async throws {
        if case .ready = modelState, loadedModel != nil { return }

        switch modelState {
        case .downloaded, .loading, .ready:
            try await loadModel()
        case .downloading:
            if let downloadTask = activeDownloadTask {
                let expectedGeneration = downloadGeneration
                try await downloadTask.value
                try Task.checkCancellation()
                guard expectedGeneration == downloadGeneration,
                      case .ready = modelState,
                      loadedModel != nil
                else {
                    throw CancellationError()
                }
            } else {
                throw Qwen3ASRError.incompleteModelFiles("Qwen3-ASR 1.7B ainda está sendo baixado.")
            }
        case .notDownloaded, .error:
            throw Qwen3ASRError.incompleteModelFiles("Qwen3-ASR 1.7B não está baixado.")
        }
    }

    func transcribe(
        samples: [Float],
        vocabularyTerms: [String] = [],
        language: String? = "Portuguese",
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> String {
        if loadedModel == nil {
            try await ensureModelLoadedForTranscription()
        }

        await acquireInferenceLock()
        defer { releaseInferenceLock() }

        guard case .ready = modelState, let model = loadedModel else {
            throw Qwen3ASRError.incompleteModelFiles("Qwen3-ASR 1.7B não está carregado.")
        }

        try Task.checkCancellation()
        let context = Qwen3ASRContextBuilder.buildContext(vocabularyTerms: vocabularyTerms)
        let modelBox = Qwen3ModelBox(model: model)

        // Executa fora do executor do actor (sem travar UI/estado), propagando
        // cancelamento cooperativo e mantendo serialização exclusiva via `acquireInferenceLock()`.
        let worker = Task.detached(priority: .userInitiated) {
            try modelBox.model.transcribe(
                samples: samples,
                context: context,
                language: language,
                onProgress: onProgress
            )
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private func acquireInferenceLock() async {
        if !isInferenceBusy {
            isInferenceBusy = true
            return
        }
        await withCheckedContinuation { continuation in
            inferenceWaiters.append(continuation)
        }
    }

    private func releaseInferenceLock() {
        if !inferenceWaiters.isEmpty {
            let next = inferenceWaiters.removeFirst()
            next.resume()
        } else {
            isInferenceBusy = false
        }
    }

    // MARK: - Helpers de cache e validação

    private func applyDownloadProgress(_ snapshot: LLMDownloadProgressSnapshot, generation: UInt64) {
        guard generation == downloadGeneration, activeDownloadTask != nil else { return }
        guard case .downloading = modelState else { return }
        updateState(.downloading(progress: snapshot.fraction), progress: snapshot)
    }

    private func validatedCacheDirectory() -> URL? {
        LLMCorrectionManager.validatedModelCacheDirectory(
            for: repoID,
            cacheBaseDirectory: cacheBaseDirectory
        )
    }

    private func cleanupCacheDirectory() throws {
        guard let dir = validatedCacheDirectory() else {
            throw Qwen3ASRError.invalidRepositoryID(repoID)
        }
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    static func cachedState(for repoID: String, cacheBaseDirectory: URL) -> ASRModelState {
        let dirs = normalizedCacheDirectories(from: cacheBaseDirectory)
        guard let dir = LLMCorrectionManager.validatedModelCacheDirectory(
            for: repoID,
            cacheBaseDirectory: dirs.modelsBase
        ) else {
            return .notDownloaded
        }
        return hasCompleteModelFiles(at: dir) ? .downloaded : .notDownloaded
    }

    /// Confirma que o cache contém todos os artefatos obrigatórios (config,
    /// tokenizer_config, vocabulário/tokenizer e todos os shards `.safetensors`
    /// declarados no índice) para inferência offline íntegra.
    static func hasCompleteModelFiles(at directory: URL) -> Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }

        func isNonEmptyFile(_ relativeName: String) -> Bool {
            guard !relativeName.isEmpty,
                  !relativeName.contains("/"),
                  !relativeName.contains("\\"),
                  relativeName != ".",
                  relativeName != ".."
            else {
                return false
            }
            let url = directory.appendingPathComponent(relativeName)
            var subIsDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &subIsDir), !subIsDir.boolValue else {
                return false
            }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return size > 0
        }

        guard isNonEmptyFile("config.json"), isNonEmptyFile("tokenizer_config.json") else {
            return false
        }

        let hasTokenizerJSON = isNonEmptyFile("tokenizer.json")
        let hasVocabAndMerges = isNonEmptyFile("vocab.json") && isNonEmptyFile("merges.txt")
        guard hasTokenizerJSON || hasVocabAndMerges else {
            return false
        }

        let indexURL = directory.appendingPathComponent("model.safetensors.index.json")
        if fm.fileExists(atPath: indexURL.path) {
            guard let indexData = try? Data(contentsOf: indexURL),
                  let json = try? JSONSerialization.jsonObject(with: indexData) as? [String: Any],
                  let weightMap = json["weight_map"] as? [String: String],
                  !weightMap.isEmpty
            else {
                return false
            }
            let requiredShards = Set(weightMap.values)
            return requiredShards.allSatisfy { isNonEmptyFile($0) }
        }

        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey]
        ) else {
            return false
        }

        return entries.contains { url in
            guard url.pathExtension == "safetensors" else { return false }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return size > 0
        }
    }

    private static func directorySizeBytes(at directory: URL) -> Int64? {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]
        ) else {
            return nil
        }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let fileSize = values.fileSize
            else {
                continue
            }
            total += Int64(fileSize)
        }
        return total > 0 ? total : nil
    }
}
