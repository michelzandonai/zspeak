import Foundation

/// Subclasse `UserDefaults` 100% em memória para testes.
///
/// Evita completamente o registro de domínios temporários no `cfprefsd` do macOS,
/// que grava arquivos `.plist` assincronamente em `~/Library/Preferences/` mesmo
/// após `removePersistentDomain(forName:)` e `removeItem`.
private final class InMemoryUserDefaults: UserDefaults, @unchecked Sendable {
    private let suiteIdentifier: String
    private let lock = NSLock()
    private var storage: [String: Any] = [:]
    private var registeredDefaults: [String: Any] = [:]

    init(suiteIdentifier: String) {
        self.suiteIdentifier = suiteIdentifier
        super.init(suiteName: nil)!
    }

    override func object(forKey defaultName: String) -> Any? {
        lock.lock()
        defer { lock.unlock() }
        if let value = storage[defaultName] {
            return value
        }
        return registeredDefaults[defaultName]
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        willChangeValue(forKey: defaultName)
        lock.lock()
        if let value {
            storage[defaultName] = value
        } else {
            storage.removeValue(forKey: defaultName)
        }
        lock.unlock()
        didChangeValue(forKey: defaultName)
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: self)
    }

    override func removeObject(forKey defaultName: String) {
        set(nil as Any?, forKey: defaultName)
    }

    override func set(_ value: Int, forKey defaultName: String) {
        set(NSNumber(value: value), forKey: defaultName)
    }

    override func set(_ value: Float, forKey defaultName: String) {
        set(NSNumber(value: value), forKey: defaultName)
    }

    override func set(_ value: Double, forKey defaultName: String) {
        set(NSNumber(value: value), forKey: defaultName)
    }

    override func set(_ value: Bool, forKey defaultName: String) {
        set(NSNumber(value: value), forKey: defaultName)
    }

    override func set(_ url: URL?, forKey defaultName: String) {
        guard let url else {
            removeObject(forKey: defaultName)
            return
        }
        if let archived = try? NSKeyedArchiver.archivedData(withRootObject: url, requiringSecureCoding: true) {
            set(archived, forKey: defaultName)
        } else {
            set(url, forKey: defaultName)
        }
    }

    override func string(forKey defaultName: String) -> String? {
        guard let raw = object(forKey: defaultName) else { return nil }
        if let str = raw as? String { return str }
        if let num = raw as? NSNumber { return num.stringValue }
        return nil
    }

    override func array(forKey defaultName: String) -> [Any]? {
        object(forKey: defaultName) as? [Any]
    }

    override func dictionary(forKey defaultName: String) -> [String: Any]? {
        object(forKey: defaultName) as? [String: Any]
    }

    override func data(forKey defaultName: String) -> Data? {
        object(forKey: defaultName) as? Data
    }

    override func stringArray(forKey defaultName: String) -> [String]? {
        object(forKey: defaultName) as? [String]
    }

    override func integer(forKey defaultName: String) -> Int {
        guard let raw = object(forKey: defaultName) else { return 0 }
        if let intVal = raw as? Int { return intVal }
        if let num = raw as? NSNumber { return num.intValue }
        if let str = raw as? String { return (str as NSString).integerValue }
        return 0
    }

    override func float(forKey defaultName: String) -> Float {
        guard let raw = object(forKey: defaultName) else { return 0 }
        if let floatVal = raw as? Float { return floatVal }
        if let num = raw as? NSNumber { return num.floatValue }
        if let str = raw as? String { return (str as NSString).floatValue }
        return 0
    }

    override func double(forKey defaultName: String) -> Double {
        guard let raw = object(forKey: defaultName) else { return 0 }
        if let doubleVal = raw as? Double { return doubleVal }
        if let num = raw as? NSNumber { return num.doubleValue }
        if let str = raw as? String { return (str as NSString).doubleValue }
        return 0
    }

    override func bool(forKey defaultName: String) -> Bool {
        guard let raw = object(forKey: defaultName) else { return false }
        if let boolVal = raw as? Bool { return boolVal }
        if let num = raw as? NSNumber { return num.boolValue }
        if let str = raw as? String { return (str as NSString).boolValue }
        return false
    }

    override func url(forKey defaultName: String) -> URL? {
        guard let raw = object(forKey: defaultName) else { return nil }
        if let url = raw as? URL { return url }
        if let data = raw as? Data,
           let unarchived = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSURL.self, from: data) as URL? {
            return unarchived
        }
        if let str = raw as? String {
            return URL(fileURLWithPath: (str as NSString).expandingTildeInPath)
        }
        return nil
    }

    override func register(defaults registrationDictionary: [String: Any]) {
        lock.lock()
        for (key, value) in registrationDictionary {
            registeredDefaults[key] = value
        }
        lock.unlock()
    }

    override func dictionaryRepresentation() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        var combined = registeredDefaults
        for (key, value) in storage {
            combined[key] = value
        }
        return combined
    }

    override func persistentDomain(forName domainName: String) -> [String: Any]? {
        guard domainName == suiteIdentifier else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return storage.isEmpty ? nil : storage
    }

    override func setPersistentDomain(_ domain: [String: Any], forName domainName: String) {
        guard domainName == suiteIdentifier else { return }
        lock.lock()
        storage = domain
        lock.unlock()
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: self)
    }

    override func removePersistentDomain(forName domainName: String) {
        guard domainName == suiteIdentifier else { return }
        lock.lock()
        let keys = Array(storage.keys)
        storage.removeAll()
        lock.unlock()
        for key in keys {
            willChangeValue(forKey: key)
            didChangeValue(forKey: key)
        }
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: self)
    }

    override func synchronize() -> Bool {
        true
    }
}

/// Suite isolada de `UserDefaults` em memória para testes — nunca cria arquivos `.plist`
/// em `~/Library/Preferences/` nem polui o `cfprefsd`.
final class TestUserDefaults: @unchecked Sendable {
    let suiteName: String
    let defaults: UserDefaults
    private let preferencesDirectory: URL
    private let lock = NSLock()
    private var isCleanedUp = false

    /// URL hipotética do arquivo `.plist` correspondente a esta suite em `~/Library/Preferences/`.
    var plistURL: URL {
        preferencesDirectory.appendingPathComponent("\(suiteName).plist")
    }

    init(
        prefix: String = "com.zspeak.tests",
        preferencesDirectory: URL = TestUserDefaults.defaultPreferencesDirectory()
    ) {
        let suite = "\(prefix).\(UUID().uuidString)"
        self.suiteName = suite
        self.preferencesDirectory = preferencesDirectory
        self.defaults = InMemoryUserDefaults(suiteIdentifier: suite)
    }

    deinit {
        cleanup()
    }

    /// Limpa o armazenamento em memória (idempotente) e garante que nenhum `.plist` exista no disco.
    func cleanup() {
        lock.lock()
        if isCleanedUp {
            lock.unlock()
            return
        }
        isCleanedUp = true
        lock.unlock()

        defaults.removePersistentDomain(forName: suiteName)
        Self.removePlistIfExists(at: plistURL)
    }

    /// Executa bloco síncrono com `UserDefaults` isolado, garantindo limpeza no `defer`.
    static func withIsolated<T>(
        prefix: String = "com.zspeak.tests",
        _ body: (UserDefaults, String) throws -> T
    ) rethrows -> T {
        let isolated = TestUserDefaults(prefix: prefix)
        defer { isolated.cleanup() }
        return try body(isolated.defaults, isolated.suiteName)
    }

    /// Executa bloco assíncrono com `UserDefaults` isolado, garantindo limpeza no `defer`.
    static func withIsolated<T>(
        prefix: String = "com.zspeak.tests",
        _ body: (UserDefaults, String) async throws -> T
    ) async rethrows -> T {
        let isolated = TestUserDefaults(prefix: prefix)
        defer { isolated.cleanup() }
        return try await body(isolated.defaults, isolated.suiteName)
    }

    static func defaultPreferencesDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Preferences", isDirectory: true)
    }

    private static func removePlistIfExists(at url: URL) {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            try? fm.removeItem(at: url)
        }
    }
}
