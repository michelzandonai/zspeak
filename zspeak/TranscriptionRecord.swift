import Foundation

/// Origem da transcrição — permite segregar ditados do Mac vs dispositivos móveis.
enum TranscriptionOrigin: String, Codable, Sendable, CaseIterable {
    case local
    case mobile
    case file
}

/// Registro de uma transcrição realizada
struct TranscriptionRecord: Identifiable, Codable {
    let id: UUID
    let text: String           // texto transcrito
    let timestamp: Date        // data/hora da transcrição
    let modelName: String      // ex: "Parakeet TDT 0.6B V3"
    let duration: TimeInterval // tempo de fala em segundos
    let processingMs: Int?
    let targetAppName: String? // app onde texto foi inserido
    var audioFileName: String? // nome do arquivo WAV salvo (ex: "UUID.wav"); pode ser limpo pela rotação de áudio mantendo o texto
    let sourceRecordID: UUID?  // se é resultado de correção LLM, aponta ao registro original
    /// Map speakerId → nome humano renomeado pelo usuário (modo Reunião).
    /// Opcional: registros antigos não têm este campo.
    var speakerNames: [String: String]?
    /// Origem da transcrição (`local` por padrão para registros legados).
    let origin: TranscriptionOrigin
    /// Nome do dispositivo móvel quando `origin == .mobile` (ex: "Pixel 8").
    let deviceName: String?
    /// Plataforma do dispositivo móvel (`Android` ou `iOS`).
    let devicePlatform: String?
    var updatedAt: Date
    var deletedAt: Date?
    let localOnly: Bool

    init(
        id: UUID,
        text: String,
        timestamp: Date,
        modelName: String,
        duration: TimeInterval,
        processingMs: Int? = nil,
        targetAppName: String?,
        audioFileName: String?,
        sourceRecordID: UUID? = nil,
        speakerNames: [String: String]? = nil,
        origin: TranscriptionOrigin = .local,
        deviceName: String? = nil,
        devicePlatform: String? = nil,
        updatedAt: Date? = nil,
        deletedAt: Date? = nil,
        localOnly: Bool = false
    ) {
        self.id = id
        self.text = text
        self.timestamp = timestamp
        self.modelName = modelName
        self.duration = duration
        self.processingMs = processingMs
        self.targetAppName = targetAppName
        self.audioFileName = audioFileName
        self.sourceRecordID = sourceRecordID
        self.speakerNames = speakerNames
        self.origin = origin
        self.deviceName = deviceName
        self.devicePlatform = devicePlatform
        self.updatedAt = updatedAt ?? timestamp
        self.deletedAt = deletedAt
        self.localOnly = localOnly
    }

    // Decodable backward-compat: arquivos antigos não têm campos de origem/dispositivo/sync
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.text = try c.decode(String.self, forKey: .text)
        let ts = try c.decode(Date.self, forKey: .timestamp)
        self.timestamp = ts
        self.modelName = try c.decode(String.self, forKey: .modelName)
        self.duration = try c.decode(TimeInterval.self, forKey: .duration)
        self.processingMs = try c.decodeIfPresent(Int.self, forKey: .processingMs)
        self.targetAppName = try c.decodeIfPresent(String.self, forKey: .targetAppName)
        self.audioFileName = try c.decodeIfPresent(String.self, forKey: .audioFileName)
        self.sourceRecordID = try c.decodeIfPresent(UUID.self, forKey: .sourceRecordID)
        self.speakerNames = try c.decodeIfPresent([String: String].self, forKey: .speakerNames)
        self.origin = try c.decodeIfPresent(TranscriptionOrigin.self, forKey: .origin) ?? .local
        self.deviceName = try c.decodeIfPresent(String.self, forKey: .deviceName)
        self.devicePlatform = try c.decodeIfPresent(String.self, forKey: .devicePlatform)
        self.updatedAt = c.decodeCloudDateIfPresent(forKey: .updatedAt) ?? ts
        self.localOnly = try c.decodeIfPresent(Bool.self, forKey: .localOnly) ?? false
        self.deletedAt = c.decodeCloudDateIfPresent(forKey: .deletedAt)
    }

    /// Retorna o nome customizado do speaker (se houver) ou o ID original
    func displayName(for speakerId: String) -> String {
        speakerNames?[speakerId] ?? speakerId
    }
}
