import Foundation
import Security

protocol MacCloudTokenStorageProtocol: Sendable {
    func readToken() -> String?
    func saveToken(_ token: String)
    func clearToken()
}

final class KeychainMacCloudTokenStorage: MacCloudTokenStorageProtocol, @unchecked Sendable {
    private let service: String
    private let account: String

    init(service: String = "com.zspeak.app.cloud", account: String = "authToken") {
        self.service = service
        self.account = account
    }

    func readToken() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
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

    func saveToken(_ token: String) {
        let data = Data(token.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(addQuery as CFDictionary, nil)
        }
    }

    func clearToken() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

final class InMemoryMacCloudTokenStorage: MacCloudTokenStorageProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var token: String?

    init(initialToken: String? = nil) {
        self.token = initialToken
    }

    func readToken() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return token
    }

    func saveToken(_ token: String) {
        lock.lock()
        self.token = token
        lock.unlock()
    }

    func clearToken() {
        lock.lock()
        self.token = nil
        lock.unlock()
    }
}

final class MacCloudAccountStore: @unchecked Sendable {
    static let baseURLEnvironmentKey = "ZSPEAK_CLOUD_BASE_URL"
    static let baseURLInfoPlistKey = "ZSpeakCloudBaseURL"
    private static let fallbackDefaultBaseURL = "https://zspeak.barberon.zandonais.com:8444"

    static var defaultBaseURL: String {
        resolveDefaultBaseURL()
    }

    static func resolveDefaultBaseURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> String {
        let candidates = [
            environment[baseURLEnvironmentKey],
            infoDictionary?[baseURLInfoPlistKey] as? String,
        ]
        for candidate in candidates {
            guard let candidate else { continue }
            let normalized = normalizeBaseURL(candidate)
            if !normalized.isEmpty, MacCloudSyncClient.isAllowedBaseURL(normalized) {
                return normalized
            }
        }
        return fallbackDefaultBaseURL
    }

    private enum Keys {
        static let baseURL = "zspeak.cloud.baseURL"
        static let userProfile = "zspeak.cloud.userProfile"
        static let lastSyncAt = "zspeak.cloud.lastSyncAt"
        static let syncCursor = "zspeak.cloud.syncCursor"
        static let lastSyncedUserId = "zspeak.cloud.lastSyncedUserId"
        static let lastSyncedPreferences = "zspeak.cloud.lastSyncedPreferences"
        static let localPreferencesUpdatedAt = "zspeak.cloud.localPreferencesUpdatedAt"
    }

    private let userDefaults: UserDefaults
    private let tokenStorage: any MacCloudTokenStorageProtocol
    private let lock = NSLock()
    /// O Keychain pode abrir um diálogo de senha: o app lê o token uma única vez,
    /// fora da main thread, e usa este cache. Sem adiamento, lê direto do storage.
    private let defersTokenRead: Bool
    private var cachedToken: String?
    private var tokenLoaded: Bool
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    /// Indica se o armazenamento do token Cloud está usando o Keychain real do macOS.
    var usesKeychainTokenStorage: Bool {
        tokenStorage is KeychainMacCloudTokenStorage
    }

    init(
        userDefaults: UserDefaults = .standard,
        tokenStorage: (any MacCloudTokenStorageProtocol)? = nil,
        defersTokenRead: Bool? = nil
    ) {
        self.userDefaults = userDefaults
        let resolvedStorage: any MacCloudTokenStorageProtocol
        if let tokenStorage {
            resolvedStorage = tokenStorage
        } else if userDefaults === UserDefaults.standard && !RemoteBridgeServer.isRunningUnderUnitTests {
            resolvedStorage = KeychainMacCloudTokenStorage()
        } else {
            resolvedStorage = InMemoryMacCloudTokenStorage()
        }
        self.tokenStorage = resolvedStorage
        let defers = defersTokenRead ?? (resolvedStorage is KeychainMacCloudTokenStorage)
        self.defersTokenRead = defers
        self.tokenLoaded = !defers
    }

    var baseURL: String {
        get {
            lock.lock()
            defer { lock.unlock() }
            let raw = userDefaults.string(forKey: Keys.baseURL)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let raw, !raw.isEmpty {
                return Self.normalizeBaseURL(raw)
            }
            return Self.defaultBaseURL
        }
        set {
            lock.lock()
            let cleaned = Self.normalizeBaseURL(newValue)
            userDefaults.set(cleaned.isEmpty ? Self.defaultBaseURL : cleaned, forKey: Keys.baseURL)
            lock.unlock()
        }
    }

    /// `nil` enquanto `isTokenLoaded` for falso; nunca bloqueia esperando o Keychain.
    var token: String? {
        guard defersTokenRead else { return tokenStorage.readToken() }
        return lock.withLock { cachedToken }
    }

    var isTokenLoaded: Bool {
        lock.withLock { tokenLoaded }
    }

    /// Lê o token fora da main thread. Um login feito durante a espera prevalece.
    func loadToken() async {
        guard !isTokenLoaded else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                let stored = tokenStorage.readToken()
                lock.withLock {
                    if !tokenLoaded {
                        cachedToken = stored
                        tokenLoaded = true
                    }
                }
                continuation.resume()
            }
        }
    }

    private func cacheToken(_ token: String?) {
        lock.withLock {
            cachedToken = token
            tokenLoaded = true
        }
    }

    var currentUser: MacCloudUserProfile? {
        get {
            lock.lock()
            defer { lock.unlock() }
            guard let data = userDefaults.data(forKey: Keys.userProfile) else { return nil }
            return try? decoder.decode(MacCloudUserProfile.self, from: data)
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

    var lastSyncAt: String? {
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

    /// Cursor opaco de paginação (`v1.<base64url>` ou ISO-8601) devolvido por `GET /api/sync`.
    var syncCursor: String? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return userDefaults.string(forKey: Keys.syncCursor)
        }
        set {
            lock.lock()
            if let newValue, !newValue.isEmpty {
                userDefaults.set(newValue, forKey: Keys.syncCursor)
            } else {
                userDefaults.removeObject(forKey: Keys.syncCursor)
            }
            lock.unlock()
        }
    }

    var lastSyncedUserId: String? {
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

    /// Último snapshot de preferências confirmado na nuvem (evita push redundante no boot).
    var lastSyncedPreferences: [String: MacCloudPreferenceValue]? {
        get {
            lock.lock()
            defer { lock.unlock() }
            guard let data = userDefaults.data(forKey: Keys.lastSyncedPreferences) else { return nil }
            return try? decoder.decode([String: MacCloudPreferenceValue].self, from: data)
        }
        set {
            lock.lock()
            if let newValue, let data = try? encoder.encode(newValue) {
                userDefaults.set(data, forKey: Keys.lastSyncedPreferences)
            } else {
                userDefaults.removeObject(forKey: Keys.lastSyncedPreferences)
            }
            lock.unlock()
        }
    }

    /// Timestamp da última edição local pendente em preferências sincronizáveis (LWW durante pull).
    var localPreferencesUpdatedAt: Date? {
        get {
            lock.lock()
            defer { lock.unlock() }
            guard let raw = userDefaults.string(forKey: Keys.localPreferencesUpdatedAt) else { return nil }
            return CloudISO8601.parse(raw)
        }
        set {
            lock.lock()
            if let newValue {
                userDefaults.set(CloudISO8601.string(from: newValue), forKey: Keys.localPreferencesUpdatedAt)
            } else {
                userDefaults.removeObject(forKey: Keys.localPreferencesUpdatedAt)
            }
            lock.unlock()
        }
    }

    func saveAuthSession(token: String, user: MacCloudUserProfile) {
        cacheToken(token)
        tokenStorage.saveToken(token)
        currentUser = user
    }

    /// Remove apenas o token expirado do Keychain (usado em 401 sem apagar dados nem watermarks locais).
    func clearTokenOnly() {
        cacheToken(nil)
        tokenStorage.clearToken()
    }

    /// Zera apenas watermarks de sync (usado na troca para outra conta).
    func clearSyncWatermarks() {
        lastSyncAt = nil
        syncCursor = nil
        lastSyncedPreferences = nil
        localPreferencesUpdatedAt = nil
    }

    func clearSession() {
        cacheToken(nil)
        tokenStorage.clearToken()
        currentUser = nil
        lastSyncAt = nil
        syncCursor = nil
        lastSyncedUserId = nil
        lastSyncedPreferences = nil
        localPreferencesUpdatedAt = nil
    }

    static func normalizeBaseURL(_ raw: String) -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }
        return cleaned
    }
}
