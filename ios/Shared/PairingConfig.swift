import Foundation
import Security

/// Armazenamento seguro do token Bearer do Remote Bridge (Keychain compartilhado via App Group).
public protocol PairingTokenStorageProtocol: Sendable {
    func readToken(account: String) -> String?
    func saveToken(_ token: String, account: String)
    func clearToken(account: String)
}

/// Resolve o `kSecAttrAccessGroup` real do Keychain compartilhado entre `ZSpeakIOS` e `ZSpeakKeyboard`
/// usando `ZSpeakKeychainAccessGroup` no `Info.plist` (expandido com `$(AppIdentifierPrefix)`).
public enum SharedKeychainAccessGroupResolver {
    public static let infoPlistKey = "ZSpeakKeychainAccessGroup"
    public static let sharedGroupSuffix = "com.michelzandonai.zspeak.shared"

    public static func resolve(
        bundle: Bundle = .main,
        infoDictionaryOverride: [String: Any]? = nil,
        keychainPrefixProbe: (() -> String?)? = nil
    ) -> String? {
        let info = infoDictionaryOverride ?? bundle.infoDictionary
        if let raw = info?[infoPlistKey] as? String,
           let valid = validatedGroup(raw) {
            return valid
        }

        if infoDictionaryOverride == nil {
            let classBundle = Bundle(for: PairingConfigStore.self)
            if classBundle != bundle,
               let raw = classBundle.object(forInfoDictionaryKey: infoPlistKey) as? String,
               let valid = validatedGroup(raw) {
                return valid
            }
        }

        let probePrefix = (keychainPrefixProbe ?? Self.probeKeychainAppIdentifierPrefix)()
        if let probePrefix,
           let valid = validatedGroup("\(probePrefix)\(sharedGroupSuffix)") {
            return valid
        }
        return nil
    }

    public static func validatedGroup(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("$("),
              trimmed.hasSuffix(".\(sharedGroupSuffix)") else {
            return nil
        }
        let prefix = trimmed.dropLast(sharedGroupSuffix.count + 1)
        guard !prefix.isEmpty else { return nil }
        return trimmed
    }

    /// Fallback: consulta o prefixo real do Team via atributo `kSecAttrAccessGroup` de um item temporário.
    private static func probeKeychainAppIdentifierPrefix() -> String? {
        let probeService = "com.michelzandonai.zspeak.prefixProbe"
        let probeAccount = "probe"
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: probeService,
            kSecAttrAccount as String: probeAccount,
        ]
        var addQuery = baseQuery
        addQuery[kSecValueData as String] = Data("1".utf8)
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        addQuery[kSecReturnAttributes as String] = true

        var result: AnyObject?
        var status = SecItemAdd(addQuery as CFDictionary, &result)
        if status == errSecDuplicateItem {
            var readQuery = baseQuery
            readQuery[kSecReturnAttributes as String] = true
            readQuery[kSecMatchLimit as String] = kSecMatchLimitOne
            status = SecItemCopyMatching(readQuery as CFDictionary, &result)
        }
        defer { SecItemDelete(baseQuery as CFDictionary) }

        guard status == errSecSuccess,
              let attrs = result as? [String: Any],
              let fullGroup = attrs[kSecAttrAccessGroup as String] as? String,
              let dotIndex = fullGroup.firstIndex(of: ".") else {
            return nil
        }
        return String(fullGroup[...dotIndex])
    }
}

/// Persistência no Keychain do iOS compartilhada entre `ZSpeakIOS` e `ZSpeakKeyboard` via `keychain-access-groups`.
public final class KeychainPairingTokenStorage: PairingTokenStorageProtocol, @unchecked Sendable {
    private let service: String
    public let accessGroup: String?
    private let fallbackLock = NSLock()
    private static let fallbackLockGlobal = NSLock()
    private nonisolated(unsafe) static var simulatorFallbackStore: [String: String] = [:]

    public init(
        service: String = "com.michelzandonai.zspeak.remoteBridge",
        accessGroup: String? = SharedKeychainAccessGroupResolver.resolve()
    ) {
        self.service = service
        self.accessGroup = accessGroup
    }

    public func readToken(account: String) -> String? {
        if let token = readFromKeychain(account: account, includeAccessGroup: accessGroup != nil) {
            return token
        }
        if accessGroup != nil, let token = readFromKeychain(account: account, includeAccessGroup: false) {
            return token
        }
        Self.fallbackLockGlobal.lock()
        defer { Self.fallbackLockGlobal.unlock() }
        return Self.simulatorFallbackStore["\(service)::\(account)"]
    }

    public func saveToken(_ token: String, account: String) {
        let data = Data(token.utf8)
        let status = saveToKeychain(data: data, account: account, includeAccessGroup: accessGroup != nil)
        if status == errSecSuccess {
            clearFallback(account: account)
            return
        }
        if status == errSecMissingEntitlement, accessGroup != nil {
            let fallbackStatus = saveToKeychain(data: data, account: account, includeAccessGroup: false)
            if fallbackStatus == errSecSuccess {
                clearFallback(account: account)
                return
            }
        }
        // Fallback estritamente em RAM caso o ambiente de simulador/CI não possua entitlement de Keychain.
        Self.fallbackLockGlobal.lock()
        Self.simulatorFallbackStore["\(service)::\(account)"] = token
        Self.fallbackLockGlobal.unlock()
    }

    public func clearToken(account: String) {
        deleteFromKeychain(account: account, includeAccessGroup: accessGroup != nil)
        if accessGroup != nil {
            deleteFromKeychain(account: account, includeAccessGroup: false)
        }
        clearFallback(account: account)
    }

    private func clearFallback(account: String) {
        Self.fallbackLockGlobal.lock()
        Self.simulatorFallbackStore.removeValue(forKey: "\(service)::\(account)")
        Self.fallbackLockGlobal.unlock()
    }

    private func baseQuery(account: String, includeAccessGroup: Bool) -> [String: Any] {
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

    private func readFromKeychain(account: String, includeAccessGroup: Bool) -> String? {
        var query = baseQuery(account: account, includeAccessGroup: includeAccessGroup)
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

    private func saveToKeychain(data: Data, account: String, includeAccessGroup: Bool) -> OSStatus {
        let query = baseQuery(account: account, includeAccessGroup: includeAccessGroup)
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

    private func deleteFromKeychain(account: String, includeAccessGroup: Bool) {
        let query = baseQuery(account: account, includeAccessGroup: includeAccessGroup)
        SecItemDelete(query as CFDictionary)
    }
}

/// Armazenamento em memória para testes unitários isolados do token de pareamento.
public final class InMemoryPairingTokenStorage: PairingTokenStorageProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [String: String] = [:]

    public init() {}

    public func readToken(account: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return tokens[account]
    }

    public func saveToken(_ token: String, account: String) {
        lock.lock()
        tokens[account] = token
        lock.unlock()
    }

    public func clearToken(account: String) {
        lock.lock()
        tokens.removeValue(forKey: account)
        lock.unlock()
    }
}

/// Configuração de conexão do iPhone com o servidor zspeak do Mac.
public struct PairingConfig: Codable, Sendable, Equatable {
    public let baseURL: String
    public let token: String

    public init(baseURL: String, token: String) {
        self.baseURL = Self.normalizeBaseURL(baseURL)
        self.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var isValid: Bool {
        guard let url = URL(string: baseURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty,
              !token.isEmpty
        else {
            return false
        }
        return true
    }

    /// Mostra somente o servidor e a porta, sem credenciais, caminho ou parâmetros.
    public var audioDestination: String {
        guard let url = URL(string: baseURL), let host = url.host, !host.isEmpty else {
            return "o servidor pareado"
        }
        return host + (url.port.map { ":\($0)" } ?? "")
    }

    public var pairingURLString: String {
        var components = URLComponents()
        components.scheme = "zspeak"
        components.host = "pair"
        components.queryItems = [
            URLQueryItem(name: "url", value: baseURL),
            URLQueryItem(name: "token", value: token),
        ]
        return components.string ?? "zspeak://pair?url=\(baseURL)&token=\(token)"
    }

    /// Faz o parsing de `zspeak://pair?url=...&token=...`.
    public static func parse(pairingString: String) -> PairingConfig? {
        let trimmed = pairingString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "zspeak",
              components.host?.lowercased() == "pair",
              let urlValue = components.queryItems?.first(where: { $0.name == "url" })?.value,
              let tokenValue = components.queryItems?.first(where: { $0.name == "token" })?.value
        else {
            return nil
        }

        let config = PairingConfig(baseURL: urlValue, token: tokenValue)
        return config.isValid ? config : nil
    }

    public static func normalizeBaseURL(_ raw: String) -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }
        return cleaned
    }
}

/// Modo de ativação do microfone no App Companheiro iOS.
public enum MicActivationMode: String, Codable, Sendable, Equatable, CaseIterable {
    /// Abre o microfone apenas ao clicar em Falar e fecha imediatamente após concluir ou cancelar.
    case onClick
    /// Mantém a sessão em background aquecida para ditar sem trocar de aplicativo.
    case alwaysReady
}

/// Motor de transcrição selecionado no App Companheiro iOS.
public enum TranscriptionEngineMode: String, Codable, Sendable, Equatable, CaseIterable, Identifiable {
    /// Executa o modelo Parakeet Ultra 100% localmente no iPhone via Core ML / ANE.
    case local
    /// Envia o áudio capturado para o Mac/VPS via rede.
    case remote

    public var id: String { rawValue }

    public var shortLabel: String {
        switch self {
        case .local: return "Local (iPhone)"
        case .remote: return "Remoto (Mac/VPS)"
        }
    }
}

/// Tempo máximo sem uso antes de desligar o microfone em segundo plano para poupar bateria.
public enum MicSleepTimeoutOption: Int, Codable, Sendable, Equatable, CaseIterable, Identifiable {
    case minutes1 = 1
    case minutes5 = 5
    case minutes10 = 10
    case minutes15 = 15
    case minutes20 = 20
    case minutes30 = 30
    case minutes60 = 60
    case never = 0

    public var id: Int { rawValue }

    public var durationSeconds: TimeInterval? {
        rawValue > 0 ? TimeInterval(rawValue * 60) : nil
    }

    public var shortLabel: String {
        switch self {
        case .minutes1: return "1 min"
        case .minutes5: return "5 min"
        case .minutes10: return "10 min"
        case .minutes15: return "15 min"
        case .minutes20: return "20 min"
        case .minutes30: return "30 min"
        case .minutes60: return "1 hora"
        case .never: return "Nunca"
        }
    }
}

/// Motivo pelo qual a sessão em segundo plano foi encerrada.
public enum CompanionSleepReason: String, Codable, Sendable, Equatable {
    case idleTimeout = "idle_timeout"
    case screenLocked = "screen_locked"
    case lowPowerMode = "low_power_mode"
    case manual = "manual"
}

/// Política pura de cálculo dos prazos de desligamento automático por economia de bateria.
public enum BatterySleepPolicy {
    public static let screenLockGraceSeconds: TimeInterval = 15
    public static let lowPowerIdleSeconds: TimeInterval = 60
    public static let lowPowerScreenLockGraceSeconds: TimeInterval = 5
    public static let modelIdleUnloadSeconds: TimeInterval = 90

    public static func effectiveIdleTimeoutSeconds(
        option: MicSleepTimeoutOption,
        isLowPowerMode: Bool
    ) -> TimeInterval? {
        // Respeita sempre o tempo explicitamente escolhido pelo usuário (ex.: 20 min ou Nunca),
        // sem reduzir silenciosamente para 1 min no Modo Pouca Energia.
        _ = isLowPowerMode
        return option.durationSeconds
    }

    public static func effectiveScreenLockGraceSeconds(
        sleepOnScreenLock: Bool,
        isLowPowerMode: Bool
    ) -> TimeInterval? {
        guard sleepOnScreenLock else { return nil }
        return isLowPowerMode ? lowPowerScreenLockGraceSeconds : screenLockGraceSeconds
    }

    public static func nextSleepDeadline(
        lastActivityAt: Date,
        screenLockedAt: Date?,
        option: MicSleepTimeoutOption,
        sleepOnScreenLock: Bool,
        isLowPowerMode: Bool
    ) -> (deadline: Date, reason: CompanionSleepReason)? {
        var idleCandidate: (deadline: Date, reason: CompanionSleepReason)?
        if let idleSeconds = effectiveIdleTimeoutSeconds(option: option, isLowPowerMode: isLowPowerMode) {
            idleCandidate = (lastActivityAt.addingTimeInterval(idleSeconds), .idleTimeout)
        }

        var lockCandidate: (deadline: Date, reason: CompanionSleepReason)?
        if option != .never,
           let screenLockedAt,
           let graceSeconds = effectiveScreenLockGraceSeconds(sleepOnScreenLock: sleepOnScreenLock, isLowPowerMode: isLowPowerMode) {
            lockCandidate = (screenLockedAt.addingTimeInterval(graceSeconds), .screenLocked)
        }

        switch (idleCandidate, lockCandidate) {
        case let (.some(idle), .some(lock)):
            return lock.deadline <= idle.deadline ? lock : idle
        case let (.some(idle), .none):
            return idle
        case let (.none, .some(lock)):
            return lock
        case (.none, .none):
            return nil
        }
    }
}

/// Persistência compartilhada (App Group) da configuração de pareamento e preferências do teclado.
public final class PairingConfigStore: @unchecked Sendable {
    public static let appGroupID = "group.com.michelzandonai.zspeak"

    public static var isSharedAppGroupAvailable: Bool {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) != nil
    }

    private nonisolated(unsafe) static let cachedSharedDefaults: UserDefaults = UserDefaults(suiteName: appGroupID) ?? .standard

    public static func sharedUserDefaults() -> UserDefaults {
        cachedSharedDefaults
    }

    private enum Keys {
        static let baseURL = "zspeak.remote.baseURL"
        static let token = "zspeak.remote.token"
        static let tokenKeychainAccount = "zspeak.remote.tokenKeychainAccount"
        static let pendingRequestID = "zspeak.remote.pendingRequestID"
        static let lastText = "zspeak.remote.lastText"
        static let lastLatencyMs = "zspeak.remote.lastLatencyMs"
        static let lastSequence = "zspeak.remote.lastSequence"
        static let hapticEnabled = "zspeak.remote.hapticEnabled"
        static let autoRecordOnOpen = "zspeak.remote.autoRecordOnOpen"
        static let micActivationMode = "zspeak.remote.micActivationMode"
        static let pendingRetryRequestID = "zspeak.remote.pendingRetryRequestID"
        static let pendingRetryDurationSeconds = "zspeak.remote.pendingRetryDurationSeconds"
        static let pendingRetryError = "zspeak.remote.pendingRetryError"
        static let completedResultRequestID = "zspeak.remote.completedResultRequestID"
        static let completedResultText = "zspeak.remote.completedResultText"
        static let completedResultLatencyMs = "zspeak.remote.completedResultLatencyMs"
        static let completedResultTimestamp = "zspeak.remote.completedResultTimestamp"
        static let livePreviewRequestID = "zspeak.remote.livePreviewRequestID"
        static let livePreviewText = "zspeak.remote.livePreviewText"
        static let localControlAction = "zspeak.remote.localControlAction"
        static let localControlRequestID = "zspeak.remote.localControlRequestID"
        static let pendingRequestTimestamp = "zspeak.remote.pendingRequestTimestamp"
        static let companionHeartbeatTimestamp = "zspeak.remote.companionHeartbeatTimestamp"
        static let companionMacReachable = "zspeak.remote.companionMacReachable"
        static let companionState = "zspeak.remote.companionState"
        static let companionModelName = "zspeak.remote.companionModelName"
        static let companionLastError = "zspeak.remote.companionLastError"
        static let companionAckRequestID = "zspeak.remote.companionAckRequestID"
        static let companionStartingRequestID = "zspeak.remote.companionStartingRequestID"
        static let liveAudioLevel = "zspeak.remote.liveAudioLevel"
        static let liveAudioLevelTimestamp = "zspeak.remote.liveAudioLevelTimestamp"
        static let hasLocalHeartbeatBridge = "zspeak.remote.hasLocalHeartbeatBridge"
        static let lastMacReachableTimestamp = "zspeak.remote.lastMacReachableTimestamp"
        static let autoRecordV87Migrated = "zspeak.remote.autoRecordV87Migrated"
        static let micSessionExplicitlyDisabled = "zspeak.remote.micSessionExplicitlyDisabled"
        static let singleModeV88Migrated = "zspeak.remote.singleModeV88Migrated"
        static let micSleepTimeoutMinutes = "zspeak.remote.micSleepTimeoutMinutes"
        static let sleepOnScreenLock = "zspeak.remote.sleepOnScreenLock"
        static let companionSleepReason = "zspeak.remote.companionSleepReason"
        static let manualRecordAndBatteryV99Migrated = "zspeak.remote.manualRecordAndBatteryV99Migrated"
        static let respectTimeoutV101Migrated = "zspeak.remote.respectTimeoutV101Migrated"
        static let pendingOTAInstallVersion = "zspeak.ota.pendingInstallVersion"
        static let pendingOTAInstallBuild = "zspeak.ota.pendingInstallBuild"
        static let transcriptionEngineMode = "zspeak.local.engineMode"
        static let localModelInstalled = "zspeak.local.modelInstalled"
        static let localModelLoaded = "zspeak.local.modelLoaded"
        static let localLivePreviewEnabled = "zspeak.local.livePreviewEnabled"
        static let activeRecordingRequestID = "zspeak.remote.activeRecordingRequestID"
        static let activeRecordingStartedAt = "zspeak.remote.activeRecordingStartedAt"
        static let clipboardDismissedChangeCount = "zspeak.keyboard.clipboardDismissedChangeCount"
        static let clipboardDeniedChangeCount = "zspeak.keyboard.clipboardDeniedChangeCount"
    }

    private let userDefaults: UserDefaults
    private let tokenStorage: any PairingTokenStorageProtocol
    private let tokenAccount: String

    public init(
        userDefaults: UserDefaults? = nil,
        legacyDefaults: UserDefaults? = nil,
        tokenStorage: any PairingTokenStorageProtocol = KeychainPairingTokenStorage()
    ) {
        let resolvedDefaults = userDefaults ?? Self.sharedUserDefaults()
        let isSharedProductionStore = (userDefaults == nil)
        self.userDefaults = resolvedDefaults
        self.tokenStorage = tokenStorage
        self.tokenAccount = Self.resolveTokenAccount(for: resolvedDefaults, isSharedProductionStore: isSharedProductionStore)

        let resolvedLegacy: UserDefaults?
        if let legacyDefaults {
            resolvedLegacy = legacyDefaults
        } else if userDefaults == nil {
            resolvedLegacy = .standard
        } else {
            resolvedLegacy = nil
        }

        if let resolvedLegacy, resolvedDefaults !== resolvedLegacy {
            Self.migrateLegacyDefaultsIfNeeded(
                from: resolvedLegacy,
                to: resolvedDefaults,
                tokenStorage: tokenStorage,
                targetAccount: self.tokenAccount
            )
        }

        // Migração transparente: se existir token legado em texto puro no UserDefaults atual,
        // move imediatamente para o Keychain compartilhado e apaga a chave em texto puro.
        Self.migratePlaintextTokenToKeychainIfNeeded(
            in: resolvedDefaults,
            tokenStorage: tokenStorage,
            account: self.tokenAccount
        )

        if userDefaults == nil, !resolvedDefaults.bool(forKey: Keys.autoRecordV87Migrated) {
            resolvedDefaults.set(true, forKey: Keys.autoRecordV87Migrated)
            resolvedDefaults.set(MicActivationMode.alwaysReady.rawValue, forKey: Keys.micActivationMode)
            resolvedDefaults.set(true, forKey: Keys.autoRecordOnOpen)
        }

        if userDefaults == nil, !resolvedDefaults.bool(forKey: Keys.singleModeV88Migrated) {
            resolvedDefaults.set(true, forKey: Keys.singleModeV88Migrated)
            resolvedDefaults.set(MicActivationMode.alwaysReady.rawValue, forKey: Keys.micActivationMode)
            resolvedDefaults.set(true, forKey: Keys.autoRecordOnOpen)
            resolvedDefaults.set(false, forKey: Keys.micSessionExplicitlyDisabled)
        }

        if userDefaults == nil, !resolvedDefaults.bool(forKey: Keys.manualRecordAndBatteryV99Migrated) {
            resolvedDefaults.set(true, forKey: Keys.manualRecordAndBatteryV99Migrated)
            resolvedDefaults.set(false, forKey: Keys.autoRecordOnOpen)
            if resolvedDefaults.object(forKey: Keys.micSleepTimeoutMinutes) == nil {
                resolvedDefaults.set(MicSleepTimeoutOption.minutes1.rawValue, forKey: Keys.micSleepTimeoutMinutes)
            }
        }

        if userDefaults == nil, !resolvedDefaults.bool(forKey: Keys.respectTimeoutV101Migrated) {
            resolvedDefaults.set(true, forKey: Keys.respectTimeoutV101Migrated)
            resolvedDefaults.set(false, forKey: Keys.sleepOnScreenLock)
        }
    }

    private static func resolveTokenAccount(for defaults: UserDefaults, isSharedProductionStore: Bool) -> String {
        if isSharedProductionStore {
            return "remoteBridgeToken"
        }
        if let existing = defaults.string(forKey: Keys.tokenKeychainAccount), !existing.isEmpty {
            return existing
        }
        let generated = "remoteBridgeToken.\(UUID().uuidString)"
        defaults.set(generated, forKey: Keys.tokenKeychainAccount)
        return generated
    }

    private static func migratePlaintextTokenToKeychainIfNeeded(
        in defaults: UserDefaults,
        tokenStorage: any PairingTokenStorageProtocol,
        account: String
    ) {
        guard let legacyPlain = defaults.string(forKey: Keys.token)?
            .trimmingCharacters(in: .whitespacesAndNewlines) else {
            return
        }
        if !legacyPlain.isEmpty, tokenStorage.readToken(account: account)?.isEmpty != false {
            tokenStorage.saveToken(legacyPlain, account: account)
        }
        defaults.removeObject(forKey: Keys.token)
    }

    private static func migrateLegacyDefaultsIfNeeded(
        from legacy: UserDefaults,
        to shared: UserDefaults,
        tokenStorage: any PairingTokenStorageProtocol,
        targetAccount: String
    ) {
        let hasSharedURL = shared.string(forKey: Keys.baseURL)?.isEmpty == false
        let existingTargetToken = tokenStorage.readToken(account: targetAccount)
            ?? shared.string(forKey: Keys.token)
        let hasSharedToken = existingTargetToken?.isEmpty == false

        let legacyAccount = legacy.string(forKey: Keys.tokenKeychainAccount)
        let legacyToken = legacy.string(forKey: Keys.token)
            ?? legacyAccount.flatMap { tokenStorage.readToken(account: $0) }

        if (!hasSharedURL || !hasSharedToken),
           let legacyURL = legacy.string(forKey: Keys.baseURL),
           let legacyToken {
            let config = PairingConfig(baseURL: legacyURL, token: legacyToken)
            if config.isValid {
                shared.set(config.baseURL, forKey: Keys.baseURL)
                tokenStorage.saveToken(config.token, account: targetAccount)
                shared.removeObject(forKey: Keys.token)
                legacy.removeObject(forKey: Keys.token)
            }
        }

        if shared.object(forKey: Keys.hapticEnabled) == nil,
           legacy.object(forKey: Keys.hapticEnabled) != nil {
            shared.set(legacy.bool(forKey: Keys.hapticEnabled), forKey: Keys.hapticEnabled)
        }
        if shared.object(forKey: Keys.autoRecordOnOpen) == nil,
           legacy.object(forKey: Keys.autoRecordOnOpen) != nil {
            shared.set(legacy.bool(forKey: Keys.autoRecordOnOpen), forKey: Keys.autoRecordOnOpen)
        }
        if shared.object(forKey: Keys.lastText) == nil,
           let legacyText = legacy.string(forKey: Keys.lastText) {
            shared.set(legacyText, forKey: Keys.lastText)
        }
        if shared.object(forKey: Keys.lastLatencyMs) == nil,
           let legacyLatency = legacy.object(forKey: Keys.lastLatencyMs) {
            shared.set(legacyLatency, forKey: Keys.lastLatencyMs)
        }
        if shared.object(forKey: Keys.lastSequence) == nil,
           legacy.object(forKey: Keys.lastSequence) != nil {
            shared.set(legacy.integer(forKey: Keys.lastSequence), forKey: Keys.lastSequence)
        }
    }

    public func load() -> PairingConfig? {
        Self.migratePlaintextTokenToKeychainIfNeeded(
            in: userDefaults,
            tokenStorage: tokenStorage,
            account: tokenAccount
        )
        guard let url = userDefaults.string(forKey: Keys.baseURL),
              let token = tokenStorage.readToken(account: tokenAccount)
        else {
            return nil
        }
        let config = PairingConfig(baseURL: url, token: token)
        return config.isValid ? config : nil
    }

    public func save(_ config: PairingConfig) {
        userDefaults.set(config.baseURL, forKey: Keys.baseURL)
        tokenStorage.saveToken(config.token, account: tokenAccount)
        // Garante que o token nunca permaneça em texto puro no UserDefaults.
        userDefaults.removeObject(forKey: Keys.token)
    }

    public func clear() {
        userDefaults.removeObject(forKey: Keys.baseURL)
        userDefaults.removeObject(forKey: Keys.token)
        tokenStorage.clearToken(account: tokenAccount)
    }

    public var pendingRequestID: String? {
        get { userDefaults.string(forKey: Keys.pendingRequestID) }
        set {
            userDefaults.set(newValue, forKey: Keys.pendingRequestID)
            if let newValue, !newValue.isEmpty {
                userDefaults.set(CFAbsoluteTimeGetCurrent(), forKey: Keys.pendingRequestTimestamp)
            } else {
                userDefaults.removeObject(forKey: Keys.pendingRequestTimestamp)
            }
        }
    }

    public func setPendingRequestTimestamp(_ timestamp: TimeInterval) {
        userDefaults.set(timestamp, forKey: Keys.pendingRequestTimestamp)
    }

    public func isPendingRequestExpired(maxAge: TimeInterval = 180, now: TimeInterval = CFAbsoluteTimeGetCurrent()) -> Bool {
        guard let reqID = pendingRequestID, !reqID.isEmpty else { return false }
        let ts = userDefaults.double(forKey: Keys.pendingRequestTimestamp)
        guard ts > 0 else { return false }
        return (now - ts) > maxAge
    }

    public var lastText: String? {
        get { userDefaults.string(forKey: Keys.lastText) }
        set { userDefaults.set(newValue, forKey: Keys.lastText) }
    }

    public var lastLatencyMs: Int? {
        get {
            userDefaults.object(forKey: Keys.lastLatencyMs) as? Int
        }
        set {
            userDefaults.set(newValue, forKey: Keys.lastLatencyMs)
        }
    }

    public var lastSequence: Int {
        get { userDefaults.integer(forKey: Keys.lastSequence) }
        set { userDefaults.set(newValue, forKey: Keys.lastSequence) }
    }

    public var clipboardDismissedChangeCount: Int? {
        get { userDefaults.object(forKey: Keys.clipboardDismissedChangeCount) as? Int }
        set {
            if let newValue {
                userDefaults.set(newValue, forKey: Keys.clipboardDismissedChangeCount)
            } else {
                userDefaults.removeObject(forKey: Keys.clipboardDismissedChangeCount)
            }
        }
    }

    public var clipboardDeniedChangeCount: Int? {
        get { userDefaults.object(forKey: Keys.clipboardDeniedChangeCount) as? Int }
        set {
            if let newValue {
                userDefaults.set(newValue, forKey: Keys.clipboardDeniedChangeCount)
            } else {
                userDefaults.removeObject(forKey: Keys.clipboardDeniedChangeCount)
            }
        }
    }

    public var hapticEnabled: Bool {
        get {
            if userDefaults.object(forKey: Keys.hapticEnabled) == nil {
                return true
            }
            return userDefaults.bool(forKey: Keys.hapticEnabled)
        }
        set { userDefaults.set(newValue, forKey: Keys.hapticEnabled) }
    }

    public var autoRecordOnOpen: Bool {
        get {
            if userDefaults.object(forKey: Keys.autoRecordOnOpen) == nil {
                return false
            }
            return userDefaults.bool(forKey: Keys.autoRecordOnOpen)
        }
        set { userDefaults.set(newValue, forKey: Keys.autoRecordOnOpen) }
    }

    public var micSessionExplicitlyDisabled: Bool {
        get { userDefaults.bool(forKey: Keys.micSessionExplicitlyDisabled) }
        set { userDefaults.set(newValue, forKey: Keys.micSessionExplicitlyDisabled) }
    }

    public var micSleepTimeout: MicSleepTimeoutOption {
        get {
            guard userDefaults.object(forKey: Keys.micSleepTimeoutMinutes) != nil else {
                return .minutes1
            }
            let raw = userDefaults.integer(forKey: Keys.micSleepTimeoutMinutes)
            return MicSleepTimeoutOption(rawValue: raw) ?? .minutes1
        }
        set {
            userDefaults.set(newValue.rawValue, forKey: Keys.micSleepTimeoutMinutes)
        }
    }

    public var sleepOnScreenLock: Bool {
        get {
            if userDefaults.object(forKey: Keys.sleepOnScreenLock) == nil {
                return false
            }
            return userDefaults.bool(forKey: Keys.sleepOnScreenLock)
        }
        set {
            userDefaults.set(newValue, forKey: Keys.sleepOnScreenLock)
        }
    }

    public var companionSleepReason: CompanionSleepReason? {
        get {
            guard let raw = userDefaults.string(forKey: Keys.companionSleepReason) else {
                return nil
            }
            return CompanionSleepReason(rawValue: raw)
        }
        set {
            if let newValue {
                userDefaults.set(newValue.rawValue, forKey: Keys.companionSleepReason)
            } else {
                userDefaults.removeObject(forKey: Keys.companionSleepReason)
            }
        }
    }

    public var micActivationMode: MicActivationMode {
        get {
            guard let raw = userDefaults.string(forKey: Keys.micActivationMode),
                  let mode = MicActivationMode(rawValue: raw)
            else {
                return .alwaysReady
            }
            return mode
        }
        set {
            userDefaults.set(newValue.rawValue, forKey: Keys.micActivationMode)
        }
    }

    public var pendingRetryRequestID: String? {
        get { userDefaults.string(forKey: Keys.pendingRetryRequestID) }
        set { userDefaults.set(newValue, forKey: Keys.pendingRetryRequestID) }
    }

    public var pendingRetryDurationSeconds: Double {
        get { userDefaults.double(forKey: Keys.pendingRetryDurationSeconds) }
        set { userDefaults.set(newValue, forKey: Keys.pendingRetryDurationSeconds) }
    }

    public var pendingRetryError: String? {
        get { userDefaults.string(forKey: Keys.pendingRetryError) }
        set { userDefaults.set(newValue, forKey: Keys.pendingRetryError) }
    }

    public func clearPendingRetryMetadata() {
        userDefaults.removeObject(forKey: Keys.pendingRetryRequestID)
        userDefaults.removeObject(forKey: Keys.pendingRetryDurationSeconds)
        userDefaults.removeObject(forKey: Keys.pendingRetryError)
    }

    public var completedResultRequestID: String? {
        get { userDefaults.string(forKey: Keys.completedResultRequestID) }
        set { userDefaults.set(newValue, forKey: Keys.completedResultRequestID) }
    }

    public var completedResultText: String? {
        get { userDefaults.string(forKey: Keys.completedResultText) }
        set {
            userDefaults.set(newValue, forKey: Keys.completedResultText)
            if let newValue, !newValue.isEmpty {
                userDefaults.set(CFAbsoluteTimeGetCurrent(), forKey: Keys.completedResultTimestamp)
            } else {
                userDefaults.removeObject(forKey: Keys.completedResultTimestamp)
            }
        }
    }

    public var completedResultLatencyMs: Int? {
        get { userDefaults.object(forKey: Keys.completedResultLatencyMs) as? Int }
        set { userDefaults.set(newValue, forKey: Keys.completedResultLatencyMs) }
    }

    public var completedResultTimestamp: Double {
        userDefaults.double(forKey: Keys.completedResultTimestamp)
    }

    public func isCompletedResultFresh(maxAge: TimeInterval = 120, now: TimeInterval = CFAbsoluteTimeGetCurrent()) -> Bool {
        guard let reqID = completedResultRequestID, !reqID.isEmpty,
              let text = completedResultText, !text.isEmpty else {
            return false
        }
        let ts = completedResultTimestamp
        if ts <= 0 {
            return true
        }
        return (now - ts) <= maxAge
    }

    /// Publica um resultado concluído na ordem segura (`latency` -> `text` -> `requestID`)
    /// para que a extensão de teclado nunca observe `requestID` antes do texto estar gravado.
    public func publishCompletedResult(requestId: String, text: String, latencyMs: Int?) {
        completedResultLatencyMs = latencyMs
        completedResultText = text
        completedResultRequestID = requestId
    }

    /// Texto vazio com o ID da captura é uma conclusão válida, distinta de resultado pendente.
    public func completeWithoutSpeech(requestId: String) {
        publishCompletedResult(requestId: requestId, text: "", latencyMs: nil)
    }

    public func clearCompletedResult() {
        userDefaults.removeObject(forKey: Keys.completedResultRequestID)
        userDefaults.removeObject(forKey: Keys.completedResultText)
        userDefaults.removeObject(forKey: Keys.completedResultLatencyMs)
        userDefaults.removeObject(forKey: Keys.completedResultTimestamp)
    }

    public var livePreviewRequestID: String? {
        get { userDefaults.string(forKey: Keys.livePreviewRequestID) }
        set { userDefaults.set(newValue, forKey: Keys.livePreviewRequestID) }
    }

    public var livePreviewText: String? {
        get { userDefaults.string(forKey: Keys.livePreviewText) }
        set { userDefaults.set(newValue, forKey: Keys.livePreviewText) }
    }

    public func clearLivePreview() {
        userDefaults.removeObject(forKey: Keys.livePreviewRequestID)
        userDefaults.removeObject(forKey: Keys.livePreviewText)
    }

    public var localControlAction: String? {
        get { userDefaults.string(forKey: Keys.localControlAction) }
        set { userDefaults.set(newValue, forKey: Keys.localControlAction) }
    }

    public var localControlRequestID: String? {
        get { userDefaults.string(forKey: Keys.localControlRequestID) }
        set { userDefaults.set(newValue, forKey: Keys.localControlRequestID) }
    }

    public func setLocalControl(action: String, requestId: String) {
        userDefaults.set(action, forKey: Keys.localControlAction)
        userDefaults.set(requestId, forKey: Keys.localControlRequestID)
    }

    public func clearLocalControl() {
        userDefaults.removeObject(forKey: Keys.localControlAction)
        userDefaults.removeObject(forKey: Keys.localControlRequestID)
    }

    public var companionHeartbeatTimestamp: Double {
        userDefaults.double(forKey: Keys.companionHeartbeatTimestamp)
    }

    public var companionMacReachable: Bool {
        userDefaults.bool(forKey: Keys.companionMacReachable)
    }

    public var companionState: String {
        userDefaults.string(forKey: Keys.companionState) ?? "offline"
    }

    public var companionModelName: String {
        userDefaults.string(forKey: Keys.companionModelName) ?? "Parakeet Ultra"
    }

    public var companionLastError: String? {
        userDefaults.string(forKey: Keys.companionLastError)
    }

    public var hasLocalHeartbeatBridge: Bool {
        get { userDefaults.bool(forKey: Keys.hasLocalHeartbeatBridge) }
        set { userDefaults.set(newValue, forKey: Keys.hasLocalHeartbeatBridge) }
    }

    public var lastMacReachableTimestamp: Double {
        get { userDefaults.double(forKey: Keys.lastMacReachableTimestamp) }
        set { userDefaults.set(newValue, forKey: Keys.lastMacReachableTimestamp) }
    }

    public func markMacReachable(now: TimeInterval = CFAbsoluteTimeGetCurrent()) {
        userDefaults.set(now, forKey: Keys.lastMacReachableTimestamp)
        userDefaults.set(true, forKey: Keys.companionMacReachable)
    }

    public func wasMacRecentlyReachable(maxAge: TimeInterval = 300, now: TimeInterval = CFAbsoluteTimeGetCurrent()) -> Bool {
        let ts = userDefaults.double(forKey: Keys.lastMacReachableTimestamp)
        guard ts > 0 else { return false }
        return (now - ts) <= maxAge
    }

    public func updateCompanionHeartbeat(
        state: String,
        macReachable: Bool,
        modelName: String,
        error: String? = nil,
        now: TimeInterval = CFAbsoluteTimeGetCurrent()
    ) {
        userDefaults.set(true, forKey: Keys.hasLocalHeartbeatBridge)
        userDefaults.set(state, forKey: Keys.companionState)
        userDefaults.set(macReachable, forKey: Keys.companionMacReachable)
        if macReachable {
            userDefaults.set(now, forKey: Keys.lastMacReachableTimestamp)
        }
        if !modelName.isEmpty {
            userDefaults.set(modelName, forKey: Keys.companionModelName)
        }
        if let error, !error.isEmpty {
            userDefaults.set(error, forKey: Keys.companionLastError)
        } else {
            userDefaults.removeObject(forKey: Keys.companionLastError)
        }
        if state == "offline" {
            userDefaults.set(0.0, forKey: Keys.companionHeartbeatTimestamp)
            userDefaults.removeObject(forKey: Keys.companionStartingRequestID)
        } else {
            userDefaults.removeObject(forKey: Keys.companionSleepReason)
            userDefaults.set(now, forKey: Keys.companionHeartbeatTimestamp)
        }
    }

    public func isCompanionLocallyAlive(maxAge: TimeInterval = 12.0, now: TimeInterval = CFAbsoluteTimeGetCurrent()) -> Bool {
        guard companionState != "offline" else { return false }
        let ts = companionHeartbeatTimestamp
        guard ts > 0 else { return false }
        return (now - ts) <= maxAge
    }

    public var companionAckRequestID: String? {
        get { userDefaults.string(forKey: Keys.companionAckRequestID) }
        set { userDefaults.set(newValue, forKey: Keys.companionAckRequestID) }
    }

    /// Confirma imediatamente que o app companheiro recebeu `start` em background e está subindo o `AVAudioEngine`.
    public var companionStartingRequestID: String? {
        get { userDefaults.string(forKey: Keys.companionStartingRequestID) }
        set {
            if let newValue, !newValue.isEmpty {
                userDefaults.set(newValue, forKey: Keys.companionStartingRequestID)
            } else {
                userDefaults.removeObject(forKey: Keys.companionStartingRequestID)
            }
        }
    }

    public func publishAudioLevel(_ level: Float, now: TimeInterval = CFAbsoluteTimeGetCurrent()) {
        let clamped = level.isFinite ? max(0, min(1, level)) : 0
        userDefaults.set(clamped, forKey: Keys.liveAudioLevel)
        userDefaults.set(clamped > 0 ? now : 0.0, forKey: Keys.liveAudioLevelTimestamp)
    }

    public func readRecentAudioLevel(maxAge: TimeInterval = 0.45, now: TimeInterval = CFAbsoluteTimeGetCurrent()) -> Float {
        let ts = userDefaults.double(forKey: Keys.liveAudioLevelTimestamp)
        guard ts > 0, (now - ts) <= maxAge else { return 0 }
        let level = userDefaults.float(forKey: Keys.liveAudioLevel)
        return level.isFinite ? max(0, min(1, level)) : 0
    }

    public static func readSharedAudioLevel(maxAge: TimeInterval = 0.45, now: TimeInterval = CFAbsoluteTimeGetCurrent()) -> Float {
        let shared = sharedUserDefaults()
        let ts = shared.double(forKey: Keys.liveAudioLevelTimestamp)
        guard ts > 0, (now - ts) <= maxAge else { return 0 }
        let level = shared.float(forKey: Keys.liveAudioLevel)
        return level.isFinite ? max(0, min(1, level)) : 0
    }

    // MARK: - Rastreamento da Instalação OTA

    public var pendingOTAInstallVersion: String? {
        userDefaults.string(forKey: Keys.pendingOTAInstallVersion)
    }

    public var pendingOTAInstallBuild: Int {
        userDefaults.integer(forKey: Keys.pendingOTAInstallBuild)
    }

    public func markPendingOTAInstall(version: String, build: Int) {
        userDefaults.set(version, forKey: Keys.pendingOTAInstallVersion)
        userDefaults.set(build, forKey: Keys.pendingOTAInstallBuild)
        userDefaults.synchronize()
    }

    public func clearPendingOTAInstall() {
        userDefaults.removeObject(forKey: Keys.pendingOTAInstallVersion)
        userDefaults.removeObject(forKey: Keys.pendingOTAInstallBuild)
    }

    /// Retorna a versão recém-instalada (e limpa o marcador) se o app atual já alcançou a build aguardada.
    public func consumeCompletedOTAInstall(currentVersion: String, currentBuild: Int) -> String? {
        let targetBuild = pendingOTAInstallBuild
        let targetVersion = pendingOTAInstallVersion
        guard targetBuild > 0 || (targetVersion?.isEmpty == false) else {
            return nil
        }
        let effectiveTargetVersion = targetVersion ?? currentVersion
        let stillNeedsUpdate = AppVersionComparator.isNewer(
            remoteVersion: effectiveTargetVersion,
            remoteBuild: targetBuild,
            thanVersion: currentVersion,
            currentBuild: currentBuild
        )
        guard !stillNeedsUpdate else {
            return nil
        }
        clearPendingOTAInstall()
        return currentVersion
    }

    // MARK: - Preferências e Estado do Motor Local

    public var transcriptionEngineMode: TranscriptionEngineMode {
        get {
            guard let raw = userDefaults.string(forKey: Keys.transcriptionEngineMode),
                  let mode = TranscriptionEngineMode(rawValue: raw) else {
                return .local
            }
            return mode
        }
        set {
            userDefaults.set(newValue.rawValue, forKey: Keys.transcriptionEngineMode)
        }
    }

    public var localModelInstalled: Bool {
        get { userDefaults.bool(forKey: Keys.localModelInstalled) }
        set { userDefaults.set(newValue, forKey: Keys.localModelInstalled) }
    }

    public var localModelLoaded: Bool {
        get { userDefaults.bool(forKey: Keys.localModelLoaded) }
        set { userDefaults.set(newValue, forKey: Keys.localModelLoaded) }
    }

    public var localLivePreviewEnabled: Bool {
        get {
            if userDefaults.object(forKey: Keys.localLivePreviewEnabled) == nil {
                return true
            }
            return userDefaults.bool(forKey: Keys.localLivePreviewEnabled)
        }
        set { userDefaults.set(newValue, forKey: Keys.localLivePreviewEnabled) }
    }

    // MARK: - Gravação Contínua (ao minimizar teclado)

    public var activeRecordingRequestID: String? {
        get { userDefaults.string(forKey: Keys.activeRecordingRequestID) }
        set { userDefaults.set(newValue, forKey: Keys.activeRecordingRequestID) }
    }

    public var activeRecordingStartedAt: TimeInterval {
        get { userDefaults.double(forKey: Keys.activeRecordingStartedAt) }
        set { userDefaults.set(newValue, forKey: Keys.activeRecordingStartedAt) }
    }

    public func markActiveRecording(requestId: String, startedAt: TimeInterval = Date().timeIntervalSince1970) {
        userDefaults.set(requestId, forKey: Keys.activeRecordingRequestID)
        userDefaults.set(startedAt, forKey: Keys.activeRecordingStartedAt)
    }

    public func clearActiveRecording() {
        userDefaults.removeObject(forKey: Keys.activeRecordingRequestID)
        userDefaults.removeObject(forKey: Keys.activeRecordingStartedAt)
    }
}

/// Formata a duração decorrida da gravação em `MM:SS` ou `H:MM:SS`.
public enum RecordingTimerFormatter {
    public static func format(elapsedSeconds: TimeInterval) -> String {
        let safeSeconds = elapsedSeconds.isFinite ? max(0, Int(elapsedSeconds.rounded(.down))) : 0
        let hours = safeSeconds / 3600
        let minutes = (safeSeconds % 3600) / 60
        let seconds = safeSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

/// Estado visual e de acompanhamento em tempo real da atualização OTA no iOS.
public enum OTAInstallStage: Equatable, Sendable {
    case idle
    case requestingPrompt(version: String)
    case installing(version: String, progress: Double, elapsedSeconds: Int, statusText: String)
    case stalled(version: String)
}

/// Curva determinística de progresso da instalação OTA enquanto o iOS baixa e aplica o pacote (~1 MB).
public enum OTAInstallProgressEstimator {
    public static let handoffDelayMs: UInt64 = 1200
    public static let stallThresholdSeconds = 22

    public static func evaluate(version: String, elapsedSeconds: Int) -> OTAInstallStage {
        let clampedElapsed = max(0, elapsedSeconds)
        if clampedElapsed >= stallThresholdSeconds {
            return .stalled(version: version)
        }
        if clampedElapsed < 2 {
            return .installing(
                version: version,
                progress: 0.18,
                elapsedSeconds: clampedElapsed,
                statusText: "Validando pacote v\(version)..."
            )
        }
        if clampedElapsed < 6 {
            let ratio = Double(clampedElapsed - 2) / 4.0
            let progress = 0.18 + ratio * 0.50
            return .installing(
                version: version,
                progress: progress,
                elapsedSeconds: clampedElapsed,
                statusText: "Baixando atualização..."
            )
        }
        let ratio = Double(clampedElapsed - 6) / Double(stallThresholdSeconds - 6)
        let progress = min(0.93, 0.68 + ratio * 0.25)
        return .installing(
            version: version,
            progress: progress,
            elapsedSeconds: clampedElapsed,
            statusText: "Instalando no iOS — o app fechará sozinho ao concluir..."
        )
    }
}
