import Foundation
import Security

/// Valor JSON tipado para preferências sincronizadas entre dispositivos.
public enum CloudPreferenceValue: Codable, Sendable, Equatable {
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)

    public init(from decoder: Decoder) throws {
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
                CloudPreferenceValue.self,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Valor de preferência inválido")
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        }
    }
}

public struct CloudUserProfile: Codable, Sendable, Equatable {
    public let id: String
    public let email: String
    public let name: String
    public let entitlements: [String]
    public let createdAt: String

    public init(id: String, email: String, name: String, entitlements: [String] = [], createdAt: String) {
        self.id = id
        self.email = email
        self.name = name
        self.entitlements = entitlements
        self.createdAt = createdAt
    }
}

public struct CloudSessionInfo: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public let deviceName: String?
    public let devicePlatform: String
    public let appVersion: String?
    public let lastSeenAt: String
    public let expiresAt: String
    public let createdAt: String
    public let isCurrent: Bool?

    public init(
        id: String,
        deviceName: String?,
        devicePlatform: String,
        appVersion: String?,
        lastSeenAt: String,
        expiresAt: String,
        createdAt: String,
        isCurrent: Bool? = nil
    ) {
        self.id = id
        self.deviceName = deviceName
        self.devicePlatform = devicePlatform
        self.appVersion = appVersion
        self.lastSeenAt = lastSeenAt
        self.expiresAt = expiresAt
        self.createdAt = createdAt
        self.isCurrent = isCurrent
    }
}

public struct CloudVocabularyDTO: Codable, Sendable, Equatable {
    public let id: String
    public let term: String
    public let aliases: [String]
    public let weight: Double?
    public let context: String?
    public let isEnabled: Bool
    public let createdAt: String?
    public let updatedAt: String
    public let deletedAt: String?

    public init(
        id: String,
        term: String,
        aliases: [String],
        weight: Double? = 10.0,
        context: String? = "global",
        isEnabled: Bool,
        createdAt: String? = nil,
        updatedAt: String,
        deletedAt: String? = nil
    ) {
        self.id = id
        self.term = term
        self.aliases = aliases
        self.weight = weight
        self.context = context
        self.isEnabled = isEnabled
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }
}

public struct CloudTranscriptionDTO: Codable, Sendable, Equatable {
    public let id: String
    public let sourceRecordId: String?
    public let text: String
    public let recordedAt: String
    public let modelName: String
    public let durationSeconds: Double?
    public let processingMs: Int?
    public let targetAppName: String?
    public let origin: String
    public let deviceName: String?
    public let devicePlatform: String?
    public let speakerNames: [String: String]?
    public let updatedAt: String
    public let deletedAt: String?

    public init(
        id: String,
        sourceRecordId: String? = nil,
        text: String,
        recordedAt: String,
        modelName: String,
        durationSeconds: Double? = nil,
        processingMs: Int? = nil,
        targetAppName: String? = nil,
        origin: String = "mobile",
        deviceName: String? = nil,
        devicePlatform: String? = "ios",
        speakerNames: [String: String]? = nil,
        updatedAt: String,
        deletedAt: String? = nil
    ) {
        self.id = id
        self.sourceRecordId = sourceRecordId
        self.text = text
        self.recordedAt = recordedAt
        self.modelName = modelName
        self.durationSeconds = durationSeconds
        self.processingMs = processingMs
        self.targetAppName = targetAppName
        self.origin = origin
        self.deviceName = deviceName
        self.devicePlatform = devicePlatform
        self.speakerNames = speakerNames
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }
}

public struct CloudPromptDTO: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let systemPrompt: String
    public let isActive: Bool
    public let updatedAt: String
    public let deletedAt: String?

    public init(
        id: String,
        name: String,
        systemPrompt: String,
        isActive: Bool,
        updatedAt: String,
        deletedAt: String? = nil
    ) {
        self.id = id
        self.name = name
        self.systemPrompt = systemPrompt
        self.isActive = isActive
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }
}

public struct CloudPreferencesDTO: Codable, Sendable, Equatable {
    public let values: [String: CloudPreferenceValue]
    public let updatedAt: String

    public init(values: [String: CloudPreferenceValue], updatedAt: String) {
        self.values = values
        self.updatedAt = updatedAt
    }
}

public protocol CloudTokenStorageProtocol: Sendable {
    func readToken() -> String?
    func saveToken(_ token: String)
    func clearToken()
}

public final class KeychainCloudTokenStorage: CloudTokenStorageProtocol, @unchecked Sendable {
    private let service: String
    private let account: String
    public let accessGroup: String?

    public init(
        service: String = "com.michelzandonai.zspeak.cloud",
        account: String = "authToken",
        accessGroup: String? = SharedKeychainAccessGroupResolver.resolve()
    ) {
        self.service = service
        self.account = account
        self.accessGroup = accessGroup
    }

    public func readToken() -> String? {
        if let token = readToken(includeAccessGroup: accessGroup != nil) {
            return token
        }
        if accessGroup != nil {
            return readToken(includeAccessGroup: false)
        }
        return nil
    }

    public func saveToken(_ token: String) {
        let data = Data(token.utf8)
        let status = saveToken(data: data, includeAccessGroup: accessGroup != nil)
        if status == errSecMissingEntitlement, accessGroup != nil {
            _ = saveToken(data: data, includeAccessGroup: false)
        }
    }

    public func clearToken() {
        deleteToken(includeAccessGroup: accessGroup != nil)
        if accessGroup != nil {
            deleteToken(includeAccessGroup: false)
        }
    }

    private func baseQuery(includeAccessGroup: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if includeAccessGroup, let accessGroup, !accessGroup.isEmpty {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    private func readToken(includeAccessGroup: Bool) -> String? {
        var query = baseQuery(includeAccessGroup: includeAccessGroup)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let token = String(data: data, encoding: .utf8),
              !token.isEmpty else {
            return nil
        }
        return token
    }

    private func saveToken(data: Data, includeAccessGroup: Bool) -> OSStatus {
        let query = baseQuery(includeAccessGroup: includeAccessGroup)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            return SecItemAdd(addQuery as CFDictionary, nil)
        }
        return status
    }

    private func deleteToken(includeAccessGroup: Bool) {
        let query = baseQuery(includeAccessGroup: includeAccessGroup)
        SecItemDelete(query as CFDictionary)
    }
}

public final class InMemoryCloudTokenStorage: CloudTokenStorageProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var token: String?

    public init(initialToken: String? = nil) {
        self.token = initialToken
    }

    public func readToken() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return token
    }

    public func saveToken(_ token: String) {
        lock.lock()
        self.token = token
        lock.unlock()
    }

    public func clearToken() {
        lock.lock()
        self.token = nil
        lock.unlock()
    }
}

/// Persistência de conta na nuvem (perfil e cursor de sync no UserDefaults; token apenas no Keychain).
public final class CloudAccountStore: @unchecked Sendable {
    public static let defaultBaseURL = "https://zspeak.barberon.zandonais.com:8444"

    private enum Keys {
        static let baseURL = "zspeak.cloud.baseURL"
        static let userProfile = "zspeak.cloud.userProfile"
        static let lastSyncAt = "zspeak.cloud.lastSyncAt"
        static let lastSyncCursor = "zspeak.cloud.lastSyncCursor"
        static let lastSyncedUserId = "zspeak.cloud.lastSyncedUserId"
        static let sessionExpired = "zspeak.cloud.sessionExpired"
        static let dirtyVocabularyIDs = "zspeak.cloud.dirtyVocabularyIDs"
        static let dirtyHistoryIDs = "zspeak.cloud.dirtyHistoryIDs"
    }

    private let userDefaults: UserDefaults
    private let tokenStorage: any CloudTokenStorageProtocol
    private let lock = NSLock()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(
        userDefaults: UserDefaults? = nil,
        tokenStorage: any CloudTokenStorageProtocol = KeychainCloudTokenStorage()
    ) {
        self.userDefaults = userDefaults ?? PairingConfigStore.sharedUserDefaults()
        self.tokenStorage = tokenStorage
    }

    public var baseURL: String {
        get {
            lock.lock()
            defer { lock.unlock() }
            let raw = userDefaults.string(forKey: Keys.baseURL)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let raw, !raw.isEmpty {
                return PairingConfig.normalizeBaseURL(raw)
            }
            return Self.defaultBaseURL
        }
        set {
            lock.lock()
            let cleaned = PairingConfig.normalizeBaseURL(newValue)
            userDefaults.set(cleaned.isEmpty ? Self.defaultBaseURL : cleaned, forKey: Keys.baseURL)
            lock.unlock()
        }
    }

    public var token: String? {
        tokenStorage.readToken()
    }

    public var currentUser: CloudUserProfile? {
        get {
            lock.lock()
            defer { lock.unlock() }
            guard let data = userDefaults.data(forKey: Keys.userProfile) else { return nil }
            return try? decoder.decode(CloudUserProfile.self, from: data)
        }
        set {
            lock.lock()
            if let newValue, let data = try? encoder.encode(newValue) {
                userDefaults.set(data, forKey: Keys.userProfile)
            } else {
                userDefaults.removeObject(forKey: Keys.userProfile)
            }
            lock.unlock()
        }
    }

    public var lastSyncAt: String? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return userDefaults.string(forKey: Keys.lastSyncAt)
        }
        set {
            lock.lock()
            if let newValue, !newValue.isEmpty {
                userDefaults.set(newValue, forKey: Keys.lastSyncAt)
            } else {
                userDefaults.removeObject(forKey: Keys.lastSyncAt)
            }
            lock.unlock()
        }
    }

    public var lastSyncedUserId: String? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return userDefaults.string(forKey: Keys.lastSyncedUserId)
        }
        set {
            lock.lock()
            if let newValue, !newValue.isEmpty {
                userDefaults.set(newValue, forKey: Keys.lastSyncedUserId)
            } else {
                userDefaults.removeObject(forKey: Keys.lastSyncedUserId)
            }
            lock.unlock()
        }
    }

    public var lastSyncCursor: String? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return userDefaults.string(forKey: Keys.lastSyncCursor)
        }
        set {
            lock.lock()
            if let newValue, !newValue.isEmpty {
                userDefaults.set(newValue, forKey: Keys.lastSyncCursor)
            } else {
                userDefaults.removeObject(forKey: Keys.lastSyncCursor)
            }
            lock.unlock()
        }
    }

    public var sessionExpired: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return userDefaults.bool(forKey: Keys.sessionExpired)
        }
        set {
            lock.lock()
            userDefaults.set(newValue, forKey: Keys.sessionExpired)
            lock.unlock()
        }
    }

    public var dirtyVocabularyIDs: Set<String> {
        get {
            lock.lock()
            defer { lock.unlock() }
            return Set(userDefaults.stringArray(forKey: Keys.dirtyVocabularyIDs) ?? [])
        }
        set {
            lock.lock()
            if newValue.isEmpty {
                userDefaults.removeObject(forKey: Keys.dirtyVocabularyIDs)
            } else {
                userDefaults.set(Array(newValue).sorted(), forKey: Keys.dirtyVocabularyIDs)
            }
            lock.unlock()
        }
    }

    public var dirtyHistoryIDs: Set<String> {
        get {
            lock.lock()
            defer { lock.unlock() }
            return Set(userDefaults.stringArray(forKey: Keys.dirtyHistoryIDs) ?? [])
        }
        set {
            lock.lock()
            if newValue.isEmpty {
                userDefaults.removeObject(forKey: Keys.dirtyHistoryIDs)
            } else {
                userDefaults.set(Array(newValue).sorted(), forKey: Keys.dirtyHistoryIDs)
            }
            lock.unlock()
        }
    }

    public func markVocabularyDirty(_ id: String) {
        let normalized = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return }
        var current = dirtyVocabularyIDs
        current.insert(normalized)
        dirtyVocabularyIDs = current
    }

    public func clearDirtyVocabularyIDs(_ ids: some Sequence<String>) {
        let toRemove = Set(ids.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        guard !toRemove.isEmpty else { return }
        dirtyVocabularyIDs = dirtyVocabularyIDs.subtracting(toRemove)
    }

    public func markHistoryDirty(_ id: String) {
        let normalized = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return }
        var current = dirtyHistoryIDs
        current.insert(normalized)
        dirtyHistoryIDs = current
    }

    public func clearDirtyHistoryIDs(_ ids: some Sequence<String>) {
        let toRemove = Set(ids.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        guard !toRemove.isEmpty else { return }
        dirtyHistoryIDs = dirtyHistoryIDs.subtracting(toRemove)
    }

    public func saveAuthSession(token: String, user: CloudUserProfile) {
        tokenStorage.saveToken(token)
        currentUser = user
        sessionExpired = false
    }

    /// Em HTTP 401, invalida apenas o token e sinaliza re-login preservando dados e dirty-flags locais.
    public func markSessionExpired() {
        tokenStorage.clearToken()
        sessionExpired = true
    }

    public func clearSession() {
        tokenStorage.clearToken()
        currentUser = nil
        sessionExpired = false
        lastSyncAt = nil
        lastSyncCursor = nil
        lastSyncedUserId = nil
        dirtyVocabularyIDs = []
        dirtyHistoryIDs = []
    }
}
