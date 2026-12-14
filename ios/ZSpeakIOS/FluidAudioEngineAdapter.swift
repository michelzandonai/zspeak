import Foundation
import ZSpeakFluidAudio

/// Adaptador que conecta o pacote local `ZSpeakFluidAudio` ao protocolo usado pelo `CompanionSessionManager`.
final class FluidAudioEngineAdapter: LocalASREngineProtocol, @unchecked Sendable {
    let modelDisplayName = FluidAudioParakeetEngine.modelDisplayName
    private let engine = FluidAudioParakeetEngine()

    func isModelInstalled() async -> Bool {
        await engine.isModelInstalled()
    }

    func isModelLoaded() async -> Bool {
        await engine.isModelLoaded()
    }

    func modelDiskSizeBytes() async -> Int64 {
        await engine.modelDiskSizeBytes()
    }

    func downloadAndLoad(onProgress: @escaping @Sendable (LocalModelProgress) -> Void) async throws {
        try await engine.downloadAndLoad { progress in
            let mappedPhase: LocalModelDownloadPhase
            switch progress.phase {
            case .listing:
                mappedPhase = .listing
            case .downloading(let completed, let total):
                mappedPhase = .downloading(completedFiles: completed, totalFiles: total)
            case .compiling(let modelName):
                mappedPhase = .compiling(modelName: modelName)
            }
            onProgress(
                LocalModelProgress(
                    fractionCompleted: progress.fractionCompleted,
                    phase: mappedPhase
                )
            )
        }
    }

    func loadFromDiskIfInstalled() async throws -> Bool {
        try await engine.loadIfInstalled()
    }

    func unloadFromMemory() async {
        await engine.unload()
    }

    func deleteModelFromDisk() async throws {
        try await engine.deleteModel()
    }

    func transcribeFinal(_ samples: [Float]) async throws -> String {
        try await engine.transcribeFinal(samples)
    }

    func makeLivePreviewTranscriber() async throws -> (@Sendable ([Float]) async throws -> String) {
        try await engine.makePreviewTranscriber()
    }

    func warmUpIfLoaded() async {
        await engine.warmUpIfLoaded()
    }
}
