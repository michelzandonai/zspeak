import Foundation

/// Prompt de correção LLM para pós-processamento de transcrições
struct CorrectionPrompt: Identifiable, Codable, Equatable {
    let id: UUID
    var name: String           // nome descritivo (ex: "Correção geral")
    var systemPrompt: String   // instrução sistema pro LLM
    var isActive: Bool         // só 1 ativo por vez (radio)
    var updatedAt: Date
    var deletedAt: Date?

    init(
        id: UUID = UUID(),
        name: String,
        systemPrompt: String,
        isActive: Bool = false,
        updatedAt: Date = Date(),
        deletedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.systemPrompt = systemPrompt
        self.isActive = isActive
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        systemPrompt = try c.decode(String.self, forKey: .systemPrompt)
        isActive = try c.decode(Bool.self, forKey: .isActive)
        updatedAt = c.decodeCloudDateIfPresent(forKey: .updatedAt) ?? Date()
        deletedAt = c.decodeCloudDateIfPresent(forKey: .deletedAt)
    }
}
