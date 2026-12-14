import Foundation

/// Fase detalhada do download e compilação Core ML do modelo local.
public enum LocalModelDownloadPhase: Equatable, Sendable {
    case idle
    case listing
    case downloading(completedFiles: Int, totalFiles: Int)
    case compiling(modelName: String)
}

/// Snapshot de progresso do download/compilação local.
public struct LocalModelProgress: Equatable, Sendable {
    public let fractionCompleted: Double
    public let phase: LocalModelDownloadPhase

    public init(fractionCompleted: Double, phase: LocalModelDownloadPhase) {
        self.fractionCompleted = fractionCompleted
        self.phase = phase
    }
}

/// Estado observável do modelo Parakeet Ultra no dispositivo.
public enum LocalModelStatus: Equatable, Sendable {
    case notDownloaded
    case downloading(progress: Double, detail: String)
    case loading
    case ready(diskBytes: Int64)
    case downloadedUnloaded(diskBytes: Int64)
    case error(String)

    public var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    public var isInstalled: Bool {
        switch self {
        case .ready, .downloadedUnloaded, .loading:
            return true
        default:
            return false
        }
    }

    public var isDownloading: Bool {
        if case .downloading = self { return true }
        return false
    }
}

/// Abstração do motor ASR local no iPhone para permitir testes unitários sem baixar pesos Core ML.
public protocol LocalASREngineProtocol: Sendable {
    var modelDisplayName: String { get }
    func isModelInstalled() async -> Bool
    func isModelLoaded() async -> Bool
    func modelDiskSizeBytes() async -> Int64
    func downloadAndLoad(onProgress: @escaping @Sendable (LocalModelProgress) -> Void) async throws
    func loadFromDiskIfInstalled() async throws -> Bool
    func unloadFromMemory() async
    func deleteModelFromDisk() async throws
    func transcribeFinal(_ samples: [Float]) async throws -> String
    func makeLivePreviewTranscriber() async throws -> (@Sendable ([Float]) async throws -> String)
    func warmUpIfLoaded() async
}

public extension LocalASREngineProtocol {
    func warmUpIfLoaded() async {}
}
