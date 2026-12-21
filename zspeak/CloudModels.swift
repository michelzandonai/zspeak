import Foundation

/// Valor JSON tipado para preferências sincronizadas entre dispositivos.
enum MacCloudPreferenceValue: Codable, Sendable, Equatable {
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else {
            throw DecodingError.typeMismatch(
                MacCloudPreferenceValue.self,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Valor de preferência inválido")
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        }
    }
}

struct MacCloudUserProfile: Codable, Sendable, Equatable {
    let id: String
    let email: String
    let name: String
    let entitlements: [String]
    let createdAt: String
}

struct MacCloudSessionInfo: Codable, Identifiable, Sendable, Equatable {
    let id: String
    let deviceName: String?
    let devicePlatform: String
    let appVersion: String?
    let lastSeenAt: String
    let expiresAt: String
    let createdAt: String
    let isCurrent: Bool?
}

struct MacCloudVocabularyDTO: Codable, Sendable, Equatable {
    let id: String
    let term: String
    let aliases: [String]
    let weight: Double?
    let context: String?
    let isEnabled: Bool
    let createdAt: String?
    let updatedAt: String
    let deletedAt: String?
}

struct MacCloudTranscriptionDTO: Codable, Sendable, Equatable {
    let id: String
    let sourceRecordId: String?
    let text: String
    let recordedAt: String
    let modelName: String
    let durationSeconds: Double?
    let processingMs: Int?
    let targetAppName: String?
    let origin: String
    let deviceName: String?
    let devicePlatform: String?
    let speakerNames: [String: String]?
    let updatedAt: String
    let deletedAt: String?
}

struct MacCloudPromptDTO: Codable, Sendable, Equatable {
    let id: String
    let name: String
    let systemPrompt: String
    let isActive: Bool
    let updatedAt: String
    let deletedAt: String?
}

struct MacCloudPreferencesDTO: Codable, Sendable, Equatable {
    let values: [String: MacCloudPreferenceValue]
    let updatedAt: String
}

struct MacCloudAuthResponse: Codable, Sendable, Equatable {
    let ok: Bool
    let token: String
    let expiresAt: String
    let user: MacCloudUserProfile
    let session: MacCloudSessionInfo?
}

struct MacCloudMeResponse: Codable, Sendable, Equatable {
    let ok: Bool
    let user: MacCloudUserProfile
    let session: MacCloudSessionInfo?
}

struct MacCloudSessionsResponse: Codable, Sendable, Equatable {
    let ok: Bool
    let currentSessionId: String?
    let sessions: [MacCloudSessionInfo]
}

struct MacCloudPasswordPolicy: Codable, Sendable, Equatable {
    let minLength: Int
    let maxLength: Int?
    let requireLetterAndNumber: Bool?
}

struct MacCloudAuthConfigResponse: Codable, Sendable, Equatable {
    let ok: Bool
    let registrationMode: String
    let passwordPolicy: MacCloudPasswordPolicy?
}

struct MacCloudSyncPullResponse: Codable, Sendable, Equatable {
    let ok: Bool
    let serverTime: String
    let nextCursor: String?
    let hasMore: Bool?
    let vocabulary: [MacCloudVocabularyDTO]
    let transcriptions: [MacCloudTranscriptionDTO]
    let correctionPrompts: [MacCloudPromptDTO]
    let preferences: MacCloudPreferencesDTO?

    init(
        ok: Bool,
        serverTime: String,
        nextCursor: String? = nil,
        hasMore: Bool? = nil,
        vocabulary: [MacCloudVocabularyDTO],
        transcriptions: [MacCloudTranscriptionDTO],
        correctionPrompts: [MacCloudPromptDTO],
        preferences: MacCloudPreferencesDTO?
    ) {
        self.ok = ok
        self.serverTime = serverTime
        self.nextCursor = nextCursor
        self.hasMore = hasMore
        self.vocabulary = vocabulary
        self.transcriptions = transcriptions
        self.correctionPrompts = correctionPrompts
        self.preferences = preferences
    }
}

struct MacCloudSyncPushRequest: Codable, Sendable, Equatable {
    let vocabulary: [MacCloudVocabularyDTO]
    let transcriptions: [MacCloudTranscriptionDTO]
    let correctionPrompts: [MacCloudPromptDTO]
    let preferences: MacCloudPreferencesDTO?

    init(
        vocabulary: [MacCloudVocabularyDTO] = [],
        transcriptions: [MacCloudTranscriptionDTO] = [],
        correctionPrompts: [MacCloudPromptDTO] = [],
        preferences: MacCloudPreferencesDTO? = nil
    ) {
        self.vocabulary = vocabulary
        self.transcriptions = transcriptions
        self.correctionPrompts = correctionPrompts
        self.preferences = preferences
    }
}

struct MacCloudSyncPushApplied: Codable, Sendable, Equatable {
    let vocabulary: Int
    let transcriptions: Int
    let correctionPrompts: Int
    let preferences: Bool
    let skippedCrossTenant: Int?
}

struct MacCloudSyncEntityOutcomes: Codable, Sendable, Equatable {
    let applied: [String]
    let stale: [String]
    let crossTenant: [String]
    let skipped: [String]
    let rekeyed: [String: String]?

    init(
        applied: [String] = [],
        stale: [String] = [],
        crossTenant: [String] = [],
        skipped: [String] = [],
        rekeyed: [String: String]? = nil
    ) {
        self.applied = applied
        self.stale = stale
        self.crossTenant = crossTenant
        self.skipped = skipped
        self.rekeyed = rekeyed
    }
}

struct MacCloudSyncPushOutcomes: Codable, Sendable, Equatable {
    let vocabulary: MacCloudSyncEntityOutcomes?
    let transcriptions: MacCloudSyncEntityOutcomes?
    let correctionPrompts: MacCloudSyncEntityOutcomes?
    let preferences: String?

    init(
        vocabulary: MacCloudSyncEntityOutcomes? = nil,
        transcriptions: MacCloudSyncEntityOutcomes? = nil,
        correctionPrompts: MacCloudSyncEntityOutcomes? = nil,
        preferences: String? = nil
    ) {
        self.vocabulary = vocabulary
        self.transcriptions = transcriptions
        self.correctionPrompts = correctionPrompts
        self.preferences = preferences
    }
}

struct MacCloudSyncPushResponse: Codable, Sendable, Equatable {
    let ok: Bool
    let serverTime: String
    let applied: MacCloudSyncPushApplied
    let rekeyedVocabularyIds: [String: String]?
    let outcomes: MacCloudSyncPushOutcomes?

    init(
        ok: Bool,
        serverTime: String,
        applied: MacCloudSyncPushApplied,
        rekeyedVocabularyIds: [String: String]? = nil,
        outcomes: MacCloudSyncPushOutcomes? = nil
    ) {
        self.ok = ok
        self.serverTime = serverTime
        self.applied = applied
        self.rekeyedVocabularyIds = rekeyedVocabularyIds
        self.outcomes = outcomes
    }
}

/// Resultado reconciliado por ID de um lote enviado em `pushSync`.
struct MacCloudSyncBatchReconciliation: Sendable, Equatable {
    let appliedVocabularyIDs: Set<String>
    let staleVocabularyIDs: Set<String>
    let crossTenantVocabularyIDs: Set<String>
    let skippedVocabularyIDs: Set<String>
    let rekeyedVocabularyIDs: [String: String]

    let appliedTranscriptionIDs: Set<String>
    let staleTranscriptionIDs: Set<String>
    let crossTenantTranscriptionIDs: Set<String>
    let skippedTranscriptionIDs: Set<String>

    let appliedPromptIDs: Set<String>
    let stalePromptIDs: Set<String>
    let crossTenantPromptIDs: Set<String>
    let skippedPromptIDs: Set<String>

    let preferencesApplied: Bool
    let preferencesStale: Bool
    let preferencesSkipped: Bool

    var staleCount: Int {
        staleVocabularyIDs.count + staleTranscriptionIDs.count + stalePromptIDs.count + (preferencesStale ? 1 : 0)
    }

    var rejectedCount: Int {
        crossTenantVocabularyIDs.count + skippedVocabularyIDs.count
            + crossTenantTranscriptionIDs.count + skippedTranscriptionIDs.count
            + crossTenantPromptIDs.count + skippedPromptIDs.count
            + (preferencesSkipped ? 1 : 0)
    }
}

enum MacCloudAPIError: LocalizedError, Equatable {
    case unauthenticated
    case invalidCredentials(String)
    case registrationClosed(String)
    case invalidInviteCode(String)
    case invalidURL
    case rateLimited(Int?)
    case transientServerError(String)
    case serverError(String)
    case networkError(String)

    /// Indica se o erro é transitório e elegível para retry automático com backoff exponencial.
    var isTransient: Bool {
        switch self {
        case .networkError, .rateLimited, .transientServerError:
            return true
        case .unauthenticated, .invalidCredentials, .registrationClosed, .invalidInviteCode, .invalidURL, .serverError:
            return false
        }
    }

    var retryAfterSeconds: Int? {
        if case .rateLimited(let seconds) = self {
            return seconds
        }
        return nil
    }

    var errorDescription: String? {
        switch self {
        case .unauthenticated:
            return "Sessão expirada ou inválida. Entre novamente na sua conta."
        case .invalidCredentials(let message):
            return message
        case .registrationClosed(let message):
            return message
        case .invalidInviteCode(let message):
            return message
        case .invalidURL:
            return "URL do servidor na nuvem inválida."
        case .rateLimited(let seconds):
            if let seconds {
                return "Muitas tentativas. Aguarde \(seconds)s."
            }
            return "Muitas tentativas. Aguarde antes de tentar novamente."
        case .transientServerError(let message):
            return message
        case .serverError(let message):
            return message
        case .networkError(let message):
            return "Sem conexão com a nuvem: \(message)"
        }
    }
}

enum CloudISO8601 {
    static func string(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    static func parse(_ raw: String) -> Date? {
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return withFrac.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
    }
}

extension KeyedDecodingContainer {
    func decodeCloudDateIfPresent(forKey key: Key) -> Date? {
        if let date = try? decodeIfPresent(Date.self, forKey: key) {
            return date
        }
        if let seconds = try? decodeIfPresent(Double.self, forKey: key) {
            return Date(timeIntervalSinceReferenceDate: seconds)
        }
        if let raw = try? decodeIfPresent(String.self, forKey: key),
           let parsed = CloudISO8601.parse(raw) {
            return parsed
        }
        return nil
    }
}

extension MacCloudSyncPushRequest {
    static let defaultMaxBytes = 3 * 1024 * 1024
    static let defaultMaxTotalItems = 5000
    static let defaultMaxVocabularyItems = 3000
    static let defaultMaxTranscriptionItems = 3000
    static let defaultMaxPromptItems = 500

    /// Mede o JSON em bytes e respeita os limites de contagem do servidor (`5000` total, `3000`/`3000`/`500`).
    func batches(
        maxBytes: Int = defaultMaxBytes,
        maxTotalItems: Int = defaultMaxTotalItems,
        maxVocabularyItems: Int = defaultMaxVocabularyItems,
        maxTranscriptionItems: Int = defaultMaxTranscriptionItems,
        maxPromptItems: Int = defaultMaxPromptItems
    ) throws -> [Self] {
        guard maxTotalItems >= 1, maxVocabularyItems >= 1, maxTranscriptionItems >= 1, maxPromptItems >= 1 else {
            throw MacCloudAPIError.serverError("Limite de envio inválido.")
        }
        let encoder = JSONEncoder()
        let emptySize = try encoder.encode(Self()).count
        var used = emptySize
        var output = [Self]()
        var words = [MacCloudVocabularyDTO]()
        var texts = [MacCloudTranscriptionDTO]()
        var prompts = [MacCloudPromptDTO]()

        func flush(_ prefs: MacCloudPreferencesDTO? = nil) {
            guard !words.isEmpty || !texts.isEmpty || !prompts.isEmpty || prefs != nil else { return }
            output.append(Self(vocabulary: words, transcriptions: texts, correctionPrompts: prompts, preferences: prefs))
            words = []
            texts = []
            prompts = []
            used = emptySize
        }
        func reserve<T: Encodable>(
            _ item: T,
            overhead: Int = 1,
            countsTowardItemCap: Bool = true,
            categoryCount: Int = 0,
            categoryLimit: Int = .max
        ) throws {
            let bytes = try encoder.encode(item).count + overhead
            guard bytes + emptySize <= maxBytes else {
                throw MacCloudAPIError.serverError("Um registro excede o limite de envio. O conteúdo foi mantido neste Mac.")
            }
            let currentTotal = words.count + texts.count + prompts.count
            let exceedsCount = countsTowardItemCap && (currentTotal + 1 > maxTotalItems || categoryCount + 1 > categoryLimit)
            if used + bytes > maxBytes || exceedsCount { flush() }
            used += bytes
        }
        for word in vocabulary {
            try reserve(word, categoryCount: words.count, categoryLimit: maxVocabularyItems)
            words.append(word)
        }
        // Registros de origem devem estar disponíveis antes de suas correções.
        for text in transcriptions where text.sourceRecordId == nil {
            try reserve(text, categoryCount: texts.count, categoryLimit: maxTranscriptionItems)
            texts.append(text)
        }
        for text in transcriptions where text.sourceRecordId != nil {
            try reserve(text, categoryCount: texts.count, categoryLimit: maxTranscriptionItems)
            texts.append(text)
        }
        for prompt in correctionPrompts {
            try reserve(prompt, categoryCount: prompts.count, categoryLimit: maxPromptItems)
            prompts.append(prompt)
        }
        if let preferences {
            try reserve(preferences, overhead: 15, countsTowardItemCap: false)
        }
        flush(preferences)
        return output
    }

    func confirmed(by response: MacCloudSyncPushResponse) -> Bool {
        if let reconciliation = reconcile(with: response) {
            return reconciliation.staleCount == 0 && reconciliation.rejectedCount == 0
        }
        let applied = response.applied
        return response.ok && (applied.skippedCrossTenant ?? 0) == 0
            && applied.vocabulary == vocabulary.count && applied.transcriptions == transcriptions.count
            && applied.correctionPrompts == correctionPrompts.count && applied.preferences == (preferences != nil)
    }

    /// Reconcilia a resposta seletiva por ID (`outcomes`) devolvida pela nuvem.
    /// Retorna `nil` apenas para servidores legados que não enviam `outcomes`.
    func reconcile(with response: MacCloudSyncPushResponse) -> MacCloudSyncBatchReconciliation? {
        guard response.ok, let outcomes = response.outcomes else { return nil }

        func partition(sentIDs: [String], entity: MacCloudSyncEntityOutcomes?) -> (applied: Set<String>, stale: Set<String>, crossTenant: Set<String>, skipped: Set<String>) {
            let sentSet = Set(sentIDs.map { $0.lowercased() })
            let rawApplied = Set((entity?.applied ?? []).map { $0.lowercased() }).intersection(sentSet)
            let rawStale = Set((entity?.stale ?? []).map { $0.lowercased() }).intersection(sentSet).subtracting(rawApplied)
            let rawCross = Set((entity?.crossTenant ?? []).map { $0.lowercased() }).intersection(sentSet)
                .subtracting(rawApplied)
                .subtracting(rawStale)
            let rawSkipped = Set((entity?.skipped ?? []).map { $0.lowercased() }).intersection(sentSet)
                .subtracting(rawApplied)
                .subtracting(rawStale)
                .subtracting(rawCross)
            // Itens enviados e omitidos em todos os arrays são tratados como pendentes/skipped (nunca perdidos).
            let accounted = rawApplied.union(rawStale).union(rawCross).union(rawSkipped)
            let unaccounted = sentSet.subtracting(accounted)
            return (rawApplied, rawStale, rawCross, rawSkipped.union(unaccounted))
        }

        let vocabPart = partition(sentIDs: vocabulary.map(\.id), entity: outcomes.vocabulary)
        let transPart = partition(sentIDs: transcriptions.map(\.id), entity: outcomes.transcriptions)
        let promptPart = partition(sentIDs: correctionPrompts.map(\.id), entity: outcomes.correctionPrompts)

        var mergedRekeyed: [String: String] = [:]
        for (source, target) in response.rekeyedVocabularyIds ?? [:] {
            let normalizedSource = source.lowercased()
            if vocabPart.applied.contains(normalizedSource) {
                mergedRekeyed[normalizedSource] = target.lowercased()
            }
        }
        for (source, target) in outcomes.vocabulary?.rekeyed ?? [:] {
            let normalizedSource = source.lowercased()
            if vocabPart.applied.contains(normalizedSource) {
                mergedRekeyed[normalizedSource] = target.lowercased()
            }
        }

        let prefsApplied: Bool
        let prefsStale: Bool
        let prefsSkipped: Bool
        if preferences == nil {
            prefsApplied = false
            prefsStale = false
            prefsSkipped = false
        } else {
            switch outcomes.preferences?.lowercased() {
            case "applied":
                prefsApplied = true
                prefsStale = false
                prefsSkipped = false
            case "stale":
                prefsApplied = false
                prefsStale = true
                prefsSkipped = false
            default:
                prefsApplied = false
                prefsStale = false
                prefsSkipped = true
            }
        }

        return MacCloudSyncBatchReconciliation(
            appliedVocabularyIDs: vocabPart.applied,
            staleVocabularyIDs: vocabPart.stale,
            crossTenantVocabularyIDs: vocabPart.crossTenant,
            skippedVocabularyIDs: vocabPart.skipped,
            rekeyedVocabularyIDs: mergedRekeyed,
            appliedTranscriptionIDs: transPart.applied,
            staleTranscriptionIDs: transPart.stale,
            crossTenantTranscriptionIDs: transPart.crossTenant,
            skippedTranscriptionIDs: transPart.skipped,
            appliedPromptIDs: promptPart.applied,
            stalePromptIDs: promptPart.stale,
            crossTenantPromptIDs: promptPart.crossTenant,
            skippedPromptIDs: promptPart.skipped,
            preferencesApplied: prefsApplied,
            preferencesStale: prefsStale,
            preferencesSkipped: prefsSkipped
        )
    }
}
