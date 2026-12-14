import FluidAudio
import Foundation

/// Fase de download/compilação reportada pelo motor Core ML.
public enum FluidAudioDownloadPhase: Sendable, Equatable {
    case listing
    case downloading(completedFiles: Int, totalFiles: Int)
    case compiling(modelName: String)
}

/// Progresso de download/compilação reportado pelo motor Core ML.
public struct FluidAudioDownloadProgress: Sendable, Equatable {
    public let fractionCompleted: Double
    public let phase: FluidAudioDownloadPhase

    public init(fractionCompleted: Double, phase: FluidAudioDownloadPhase) {
        self.fractionCompleted = fractionCompleted
        self.phase = phase
    }
}

/// Wrapper enxuto e thread-safe em torno do Parakeet Ultra via FluidAudio v0.18.3 (CPU + ANE).
/// Executado exclusivamente no app companheiro (`ZSpeakIOS`), compatível com `UIBackgroundModes = audio`.
public actor FluidAudioParakeetEngine {
    public static let modelDisplayName = "Parakeet Ultra"

    private var asrManager: AsrManager?
    private var asrModels: AsrModels?
    private var inFlightLoadTask: Task<AsrModels, Error>?
    private var hasWarmedUpInference = false
    private var isWarmingUpInference = false

    public init() {}

    /// Raiz persistente de modelos fora do bundle (`Application Support/zspeak/Models`).
    public static func defaultModelsRoot() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("zspeak", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
    }

    /// Diretório exato do modelo `parakeet-ultra-coreml` dentro da raiz persistente.
    public static func modelDirectory(root: URL = defaultModelsRoot()) -> URL {
        root.appendingPathComponent(Repo.parakeetUltra.folderName, isDirectory: true)
    }

    /// Checagem pura em disco (`nonisolated`) para nunca bloquear o actor durante o carregamento Core ML.
    nonisolated public func isModelInstalled() -> Bool {
        AsrModels.modelsExist(at: Self.modelDirectory(), version: .ultra)
    }

    public func isModelLoaded() -> Bool {
        asrManager != nil && asrModels != nil
    }

    /// Leitura pura em disco (`nonisolated`) para nunca bloquear o actor durante carga ou inferência.
    nonisolated public func modelDiskSizeBytes() -> Int64 {
        let dir = Self.modelDirectory()
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path),
              let enumerator = fm.enumerator(
                  at: dir,
                  includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                  options: [.skipsHiddenFiles]
              )
        else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let fileSize = values.fileSize
            else {
                continue
            }
            total += Int64(fileSize)
        }
        return total
    }

    public func downloadAndLoad(
        onProgress: @escaping @Sendable (FluidAudioDownloadProgress) -> Void
    ) async throws {
        let modelsRoot = Self.defaultModelsRoot()
        try Self.ensureDirectoryExcludedFromBackup(modelsRoot)
        let modelDir = Self.modelDirectory(root: modelsRoot)

        let models = try await AsrModels.downloadAndLoad(
            to: modelDir,
            version: .ultra,
            progressHandler: { progress in
                let mappedPhase: FluidAudioDownloadPhase
                switch progress.phase {
                case .listing:
                    mappedPhase = .listing
                case .downloading(let completed, let total):
                    mappedPhase = .downloading(completedFiles: completed, totalFiles: total)
                case .compiling(let modelName):
                    mappedPhase = .compiling(modelName: modelName)
                }
                onProgress(
                    FluidAudioDownloadProgress(
                        fractionCompleted: progress.fractionCompleted,
                        phase: mappedPhase
                    )
                )
            }
        )
        try? Self.ensureDirectoryExcludedFromBackup(modelsRoot)
        self.asrModels = models
        self.asrManager = AsrManager(config: .default, models: models)
        self.hasWarmedUpInference = false
    }

    public func loadIfInstalled() async throws -> Bool {
        if asrManager != nil, asrModels != nil {
            return true
        }
        let modelsRoot = Self.defaultModelsRoot()
        let modelDir = Self.modelDirectory(root: modelsRoot)
        guard AsrModels.modelsExist(at: modelDir, version: .ultra) else {
            return false
        }

        let loadTask: Task<AsrModels, Error>
        if let existing = inFlightLoadTask {
            loadTask = existing
        } else {
            // Executa leitura/instanciação dos 4 grafos Core ML fora do actor para nunca travar chamadas concorrentes.
            let created = Task.detached(priority: .userInitiated) {
                let loaded: AsrModels
                do {
                    loaded = try AsrModels.loadLocal(from: modelDir, version: .ultra)
                } catch {
                    loaded = try await AsrModels.load(from: modelDir, version: .ultra)
                }
                try Task.checkCancellation()
                return loaded
            }
            inFlightLoadTask = created
            loadTask = created
        }

        do {
            let models = try await loadTask.value
            if inFlightLoadTask == loadTask {
                inFlightLoadTask = nil
            }
            guard !loadTask.isCancelled, !Task.isCancelled else {
                throw CancellationError()
            }
            if asrManager == nil || asrModels == nil {
                self.asrModels = models
                self.asrManager = AsrManager(config: .default, models: models)
                self.hasWarmedUpInference = false
            }
            return true
        } catch {
            if inFlightLoadTask == loadTask {
                inFlightLoadTask = nil
            }
            throw error
        }
    }

    /// Executa a primeira predição sintética silenciosa (1 s) para aquecer o grafo Core ML no Neural Engine
    /// antes do primeiro ditado real do usuário — eliminando o pico de latência na primeira transcrição.
    public func warmUpIfLoaded() async {
        guard !hasWarmedUpInference, !isWarmingUpInference, let manager = asrManager else { return }
        isWarmingUpInference = true
        defer { isWarmingUpInference = false }
        let silence = [Float](repeating: 0, count: 16_000)
        do {
            try Task.checkCancellation()
            var decoder = try TdtDecoderState(decoderLayers: await manager.decoderLayerCount)
            _ = try await manager.transcribe(silence, decoderState: &decoder)
            if !Task.isCancelled, asrManager != nil {
                hasWarmedUpInference = true
            }
        } catch {
            // Best-effort: se falhar ou cancelar, uma chamada futura pode tentar aquecer novamente.
        }
    }

    public func unload() async {
        inFlightLoadTask?.cancel()
        inFlightLoadTask = nil
        hasWarmedUpInference = false
        isWarmingUpInference = false
        if let manager = asrManager {
            await manager.cleanup()
        }
        asrManager = nil
        asrModels = nil
    }

    public func deleteModel() async throws {
        await unload()
        let modelDir = Self.modelDirectory()
        if FileManager.default.fileExists(atPath: modelDir.path) {
            try FileManager.default.removeItem(at: modelDir)
        }
    }

    public func transcribeFinal(_ samples: [Float]) async throws -> String {
        if asrManager == nil {
            let loaded = try await loadIfInstalled()
            guard loaded else {
                throw EngineError.modelNotInstalled
            }
        }
        guard let manager = asrManager else {
            throw EngineError.modelNotInstalled
        }
        hasWarmedUpInference = true
        var decoder = try TdtDecoderState(decoderLayers: await manager.decoderLayerCount)
        let result = try await manager.transcribe(samples, decoderState: &decoder)
        return result.text
    }

    public func makePreviewTranscriber() async throws -> (@Sendable ([Float]) async throws -> String) {
        if asrManager == nil || asrModels == nil {
            let loaded = try await loadIfInstalled()
            guard loaded else {
                throw EngineError.modelNotInstalled
            }
        }
        guard let manager = asrManager else {
            throw EngineError.modelNotInstalled
        }
        // Reutiliza o mesmo AsrManager já carregado para evitar duplicar buffers/RAM em background.
        return { samples in
            var decoder = try TdtDecoderState(decoderLayers: await manager.decoderLayerCount)
            return try await manager.transcribe(samples, decoderState: &decoder).text
        }
    }

    private static func ensureDirectoryExcludedFromBackup(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try target.setResourceValues(values)
    }

    public enum EngineError: LocalizedError, Sendable {
        case modelNotInstalled

        public var errorDescription: String? {
            "O modelo Parakeet Ultra ainda não foi baixado neste iPhone."
        }
    }
}
