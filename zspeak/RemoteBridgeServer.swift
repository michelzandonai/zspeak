import Darwin
import Foundation
import Network
import Security
import os.log

private let logger = Logger(subsystem: "com.zspeak", category: "RemoteBridgeServer")

/// Resultado da transcrição remota retornada pelo pipeline do Mac.
struct RemoteTranscriptionOutcome: Sendable, Equatable {
    let text: String
    let durationSeconds: Double
    let processingMs: Int
}

/// Endereço de rede candidato exibido para pareamento no Android e iPhone.
struct RemoteEndpointOption: Identifiable, Hashable, Sendable {
    enum Kind: String, Sendable {
        case external = "VPS / HTTPS"
        case tailscale = "Tailscale"
        case lan = "Wi-Fi local"
        case localhost = "Simulador (Mac local)"
    }

    let id: String
    let kind: Kind
    let interfaceName: String
    let ipAddress: String
    let baseURL: String
}

/// Detecta interfaces ativas do Mac priorizando VPS externa (quando configurada),
/// Tailscale (100.64.0.0/10), Wi-Fi/Ethernet local e localhost.
enum RemoteNetworkAddresses {
    static func detect(
        port: UInt16,
        bindScope: RemoteBindScope = .localNetwork,
        externalURL: String? = nil
    ) -> [RemoteEndpointOption] {
        var options: [RemoteEndpointOption] = []

        if let normalizedExternal = sanitizedExternalURL(externalURL),
           let parsed = URL(string: normalizedExternal),
           let host = parsed.host, !host.isEmpty {
            options.append(
                RemoteEndpointOption(
                    id: "ext-\(normalizedExternal)",
                    kind: .external,
                    interfaceName: parsed.scheme?.uppercased() ?? "HTTPS",
                    ipAddress: host,
                    baseURL: normalizedExternal
                )
            )
        }

        if bindScope == .localNetwork {
            var ifaddrPointer: UnsafeMutablePointer<ifaddrs>?

            if getifaddrs(&ifaddrPointer) == 0, let first = ifaddrPointer {
                defer { freeifaddrs(ifaddrPointer) }

                var current: UnsafeMutablePointer<ifaddrs>? = first
                while let ptr = current {
                    defer { current = ptr.pointee.ifa_next }
                    let addr = ptr.pointee
                    guard let sa = addr.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else {
                        continue
                    }
                    let flags = Int32(addr.ifa_flags)
                    guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else {
                        continue
                    }

                    let name = String(cString: addr.ifa_name)
                    var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    let res = getnameinfo(
                        sa,
                        socklen_t(sa.pointee.sa_len),
                        &hostBuffer,
                        socklen_t(hostBuffer.count),
                        nil,
                        0,
                        NI_NUMERICHOST
                    )
                    guard res == 0 else { continue }
                    let nulIndex = hostBuffer.firstIndex(of: 0) ?? hostBuffer.endIndex
                    let ip = String(decoding: hostBuffer[..<nulIndex].map { UInt8(bitPattern: $0) }, as: UTF8.self)

                    if isTailscaleCGNAT(ip) {
                        options.append(
                            RemoteEndpointOption(
                                id: "ts-\(name)-\(ip)",
                                kind: .tailscale,
                                interfaceName: name,
                                ipAddress: ip,
                                baseURL: "http://\(ip):\(port)"
                            )
                        )
                    } else if isPrivateLAN(ip) {
                        options.append(
                            RemoteEndpointOption(
                                id: "lan-\(name)-\(ip)",
                                kind: .lan,
                                interfaceName: name,
                                ipAddress: ip,
                                baseURL: "http://\(ip):\(port)"
                            )
                        )
                    }
                }
            }
        }

        options.sort { lhs, rhs in
            priority(for: lhs) < priority(for: rhs)
        }

        options.append(
            RemoteEndpointOption(
                id: "sim-127.0.0.1",
                kind: .localhost,
                interfaceName: "lo0",
                ipAddress: "127.0.0.1",
                baseURL: "http://127.0.0.1:\(port)"
            )
        )
        return options
    }

    static func sanitizedExternalURL(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }
        guard !cleaned.isEmpty,
              let components = URLComponents(string: cleaned),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = components.host,
              !host.isEmpty
        else {
            return nil
        }
        return cleaned
    }

    private static func priority(for option: RemoteEndpointOption) -> Int {
        switch option.kind {
        case .external: return 0
        case .tailscale: return 1
        case .lan:
            return option.interfaceName == "en0" ? 2 : 3
        case .localhost: return 4
        }
    }

    static func isTailscaleCGNAT(_ ip: String) -> Bool {
        let octets = ip.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4 else { return false }
        return octets[0] == 100 && (64...127).contains(octets[1])
    }

    static func isPrivateLAN(_ ip: String) -> Bool {
        let octets = ip.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4 else { return false }
        if octets[0] == 10 { return true }
        if octets[0] == 172 && (16...31).contains(octets[1]) { return true }
        if octets[0] == 192 && octets[1] == 168 { return true }
        return false
    }
}

/// Contador thread-safe para limitar conexões TCP simultâneas no servidor remoto.
private final class RemoteConnectionCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var activeCount = 0

    func tryAcquire(limit: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard activeCount < limit else { return false }
        activeCount += 1
        return true
    }

    func release() {
        lock.lock()
        if activeCount > 0 {
            activeCount -= 1
        }
        lock.unlock()
    }
}

/// Armazenamento abstrato do token Bearer e tokens por dispositivo do Remote Bridge
/// (Keychain em produção, memória em testes).
protocol RemoteBridgeTokenStorageProtocol: Sendable {
    func readToken() -> String?
    @discardableResult
    func saveToken(_ token: String) -> Bool
    func clearToken()
    func readDeviceTokens() -> [String: String]
    @discardableResult
    func saveDeviceTokens(_ tokens: [String: String]) -> Bool
    /// Diferencia "não existe" de "acesso negado": negar a senha não pode ser
    /// tratado como primeira execução, pois sobrescreveria os tokens salvos.
    func loadStoredTokens() throws -> RemoteBridgeStoredTokens
}

struct RemoteBridgeStoredTokens: Sendable {
    let token: String?
    let deviceTokens: [String: String]
}

struct RemoteBridgeKeychainError: Error {
    let status: OSStatus
}

extension RemoteBridgeTokenStorageProtocol {
    func readDeviceTokens() -> [String: String] { [:] }
    @discardableResult
    func saveDeviceTokens(_ tokens: [String: String]) -> Bool { true }
    func loadStoredTokens() throws -> RemoteBridgeStoredTokens {
        RemoteBridgeStoredTokens(token: readToken(), deviceTokens: readDeviceTokens())
    }
}

/// Armazena o token Bearer legado e os tokens revogáveis por dispositivo no Keychain do macOS.
final class KeychainRemoteBridgeTokenStorage: RemoteBridgeTokenStorageProtocol, @unchecked Sendable {
    static let defaultService = "com.zspeak.app.remoteBridge"
    static let defaultAccount = "authToken"
    static let defaultDeviceTokensAccount = "deviceTokens"

    private let service: String
    private let account: String
    private let deviceTokensAccount: String

    init(
        service: String = KeychainRemoteBridgeTokenStorage.defaultService,
        account: String = KeychainRemoteBridgeTokenStorage.defaultAccount,
        deviceTokensAccount: String = KeychainRemoteBridgeTokenStorage.defaultDeviceTokensAccount
    ) {
        self.service = service
        self.account = account
        self.deviceTokensAccount = deviceTokensAccount
    }

    func readToken() -> String? {
        guard let data = readData(forAccount: account),
              let token = String(data: data, encoding: .utf8),
              !token.isEmpty else {
            return nil
        }
        return token
    }

    @discardableResult
    func saveToken(_ token: String) -> Bool {
        saveData(Data(token.utf8), forAccount: account)
    }

    func clearToken() {
        deleteData(forAccount: account)
    }

    func readDeviceTokens() -> [String: String] {
        guard let data = readData(forAccount: deviceTokensAccount),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return decoded
    }

    @discardableResult
    func saveDeviceTokens(_ tokens: [String: String]) -> Bool {
        if tokens.isEmpty {
            let status = deleteData(forAccount: deviceTokensAccount)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        guard let data = try? JSONEncoder().encode(tokens) else { return false }
        return saveData(data, forAccount: deviceTokensAccount)
    }

    func loadStoredTokens() throws -> RemoteBridgeStoredTokens {
        let token = try loadData(forAccount: account).flatMap { String(data: $0, encoding: .utf8) }
        let devices = try loadData(forAccount: deviceTokensAccount)
            .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }
        return RemoteBridgeStoredTokens(token: token, deviceTokens: devices ?? [:])
    }

    private func readData(forAccount targetAccount: String) -> Data? {
        try? loadData(forAccount: targetAccount)
    }

    private func loadData(forAccount targetAccount: String) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: targetAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw RemoteBridgeKeychainError(status: status) }
        return result as? Data
    }

    private func saveData(_ data: Data, forAccount targetAccount: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: targetAccount,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
        }
        return false
    }

    @discardableResult
    private func deleteData(forAccount targetAccount: String) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: targetAccount,
        ]
        return SecItemDelete(query as CFDictionary)
    }
}

/// Armazenamento em memória do token Bearer e tokens por dispositivo para testes isolados.
final class InMemoryRemoteBridgeTokenStorage: RemoteBridgeTokenStorageProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var token: String?
    private var deviceTokens: [String: String] = [:]

    init(initialToken: String? = nil, initialDeviceTokens: [String: String] = [:]) {
        self.token = initialToken
        self.deviceTokens = initialDeviceTokens
    }

    func readToken() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return token
    }

    @discardableResult
    func saveToken(_ token: String) -> Bool {
        lock.lock()
        self.token = token
        lock.unlock()
        return true
    }

    func clearToken() {
        lock.lock()
        self.token = nil
        lock.unlock()
    }

    func readDeviceTokens() -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return deviceTokens
    }

    @discardableResult
    func saveDeviceTokens(_ tokens: [String: String]) -> Bool {
        lock.lock()
        self.deviceTokens = tokens
        lock.unlock()
        return true
    }
}

/// Contexto autenticado já validado na etapa de cabeçalho (antes de buffar o body).
private struct RemoteValidatedAuthContext: Sendable {
    let clientKey: String
    let authenticatedDeviceID: String?
    let usedLegacyToken: Bool
}

/// Resultado da validação antecipada de cabeçalho HTTP na fila de rede.
private enum RemoteHeaderValidationOutcome: Sendable {
    case proceed(auth: RemoteValidatedAuthContext, maxBodyBytes: Int, requiresUploadSlot: Bool)
    case reject(response: RemoteHTTPResponse, blockedIncremented: Bool)
}

/// Estado thread-safe de segurança para validar auth, rota e Content-Length antes de buffar o body.
private final class RemoteBridgeSecurityState: @unchecked Sendable {
    private let lock = NSLock()
    private var legacyToken: String
    private var deviceTokens: [String: String]
    private var revokedDeviceIDs: Set<String>
    private var bindScope: RemoteBindScope
    private let authRateLimiter: RemoteAuthRateLimiter
    private var blockedAttempts: Int = 0

    init(
        legacyToken: String,
        deviceTokens: [String: String],
        revokedDeviceIDs: Set<String>,
        bindScope: RemoteBindScope,
        authRateLimiter: RemoteAuthRateLimiter
    ) {
        self.legacyToken = legacyToken
        self.deviceTokens = deviceTokens
        self.revokedDeviceIDs = revokedDeviceIDs
        self.bindScope = bindScope
        self.authRateLimiter = authRateLimiter
    }

    func update(
        legacyToken: String? = nil,
        deviceTokens: [String: String]? = nil,
        revokedDeviceIDs: Set<String>? = nil,
        bindScope: RemoteBindScope? = nil
    ) {
        lock.lock()
        if let legacyToken { self.legacyToken = legacyToken }
        if let deviceTokens { self.deviceTokens = deviceTokens }
        if let revokedDeviceIDs { self.revokedDeviceIDs = revokedDeviceIDs }
        if let bindScope { self.bindScope = bindScope }
        lock.unlock()
    }

    func currentBlockedAttemptsCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return blockedAttempts
    }

    func validate(
        head: RemoteHTTPHead,
        socketKey: String,
        allowedMethodsByPath: [String: [String]],
        maxControlBodyBytes: Int
    ) -> RemoteHeaderValidationOutcome {
        lock.lock()
        let currentLegacy = legacyToken
        let currentDeviceTokens = deviceTokens
        let currentRevoked = revokedDeviceIDs
        let currentScope = bindScope
        lock.unlock()

        let clientKey = resolveClientKey(socketKey: socketKey, headers: head.headers, bindScope: currentScope)

        if let retryAfter = authRateLimiter.retryAfterSeconds(for: clientKey) {
            incrementBlockedAttempts()
            return .reject(
                response: .error(
                    "Muitas tentativas inválidas. Aguarde \(retryAfter)s.",
                    statusCode: 429,
                    additionalHeaders: ["Retry-After": "\(retryAfter)"]
                ),
                blockedIncremented: true
            )
        }

        let bearer = RemoteTokenAuth.extractBearerToken(from: head.headers)
        var matchedDeviceID: String?
        var matchesLegacy = false
        if let bearer {
            // Compara todos os tokens em tempo constante sem early-exit.
            for (deviceID, token) in currentDeviceTokens {
                if RemoteTokenAuth.constantTimeEquals(bearer, token) {
                    matchedDeviceID = deviceID
                }
            }
            matchesLegacy = RemoteTokenAuth.constantTimeEquals(bearer, currentLegacy)
        }

        let authContext: RemoteValidatedAuthContext
        if let matchedDeviceID, !currentRevoked.contains(matchedDeviceID) {
            authRateLimiter.recordSuccess(for: clientKey)
            authContext = RemoteValidatedAuthContext(
                clientKey: clientKey,
                authenticatedDeviceID: matchedDeviceID,
                usedLegacyToken: false
            )
        } else if matchesLegacy {
            if let headerDeviceID = RemoteHeaderSanitizer.sanitize(head.headers["x-device-id"], maxLength: 64),
               currentRevoked.contains(headerDeviceID) {
                incrementBlockedAttempts()
                if let lockout = authRateLimiter.recordFailure(for: clientKey) {
                    return .reject(
                        response: .error(
                            "Muitas tentativas inválidas. Aguarde \(lockout)s.",
                            statusCode: 429,
                            additionalHeaders: ["Retry-After": "\(lockout)"]
                        ),
                        blockedIncremented: true
                    )
                }
                return .reject(
                    response: .error("Dispositivo revogado. Pareie novamente.", statusCode: 401),
                    blockedIncremented: true
                )
            }
            authRateLimiter.recordSuccess(for: clientKey)
            authContext = RemoteValidatedAuthContext(
                clientKey: clientKey,
                authenticatedDeviceID: nil,
                usedLegacyToken: true
            )
        } else {
            incrementBlockedAttempts()
            if let lockout = authRateLimiter.recordFailure(for: clientKey) {
                return .reject(
                    response: .error(
                        "Muitas tentativas inválidas. Aguarde \(lockout)s.",
                        statusCode: 429,
                        additionalHeaders: ["Retry-After": "\(lockout)"]
                    ),
                    blockedIncremented: true
                )
            }
            return .reject(
                response: .error("Token inválido ou ausente.", statusCode: 401),
                blockedIncremented: true
            )
        }

        guard let allowedMethods = allowedMethodsByPath[head.path] else {
            return .reject(response: .error("Endpoint não encontrado.", statusCode: 404), blockedIncremented: false)
        }

        guard allowedMethods.contains(head.method) else {
            return .reject(
                response: .error(
                    "Método não permitido.",
                    statusCode: 405,
                    additionalHeaders: ["Allow": allowedMethods.joined(separator: ", ")]
                ),
                blockedIncremented: false
            )
        }

        if head.method == "GET" {
            if head.isChunked || (head.contentLength ?? 0) > 0 {
                return .reject(
                    response: .error("Requisições GET não aceitam corpo.", statusCode: 400),
                    blockedIncremented: false
                )
            }
            return .proceed(auth: authContext, maxBodyBytes: 0, requiresUploadSlot: false)
        }

        if head.path == "/v1/remote/command" || head.path == "/v1/remote/status" {
            if let contentLength = head.contentLength, contentLength > maxControlBodyBytes {
                return .reject(
                    response: .error("Corpo da requisição excede o limite de controle.", statusCode: 413),
                    blockedIncremented: false
                )
            }
            return .proceed(auth: authContext, maxBodyBytes: maxControlBodyBytes, requiresUploadSlot: false)
        }

        if head.path == "/v1/transcribe" {
            let maxUploadBytes = RemoteHTTPParser.defaultMaxBodyBytes
            if let contentLength = head.contentLength, contentLength > maxUploadBytes {
                return .reject(
                    response: .error("Áudio excede o limite de \(maxUploadBytes / (1024 * 1024)) MB.", statusCode: 413),
                    blockedIncremented: false
                )
            }
            return .proceed(auth: authContext, maxBodyBytes: maxUploadBytes, requiresUploadSlot: true)
        }

        return .proceed(auth: authContext, maxBodyBytes: maxControlBodyBytes, requiresUploadSlot: false)
    }

    private func incrementBlockedAttempts() {
        lock.lock()
        blockedAttempts += 1
        lock.unlock()
    }

    private func resolveClientKey(socketKey: String, headers: [String: String], bindScope: RemoteBindScope) -> String {
        guard bindScope == .loopbackOnly else {
            return socketKey
        }
        if let realIP = RemoteHeaderSanitizer.sanitize(headers["x-real-ip"], maxLength: 64) {
            return realIP
        }
        if let forwarded = RemoteHeaderSanitizer.sanitize(headers["x-forwarded-for"], maxLength: 128),
           let first = forwarded.split(separator: ",").first {
            let trimmed = first.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return socketKey
    }
}

/// Estado mutável de leitura incremental por conexão TCP (acessado somente na `connectionQueue`).
private final class RemoteReceiveState: @unchecked Sendable {
    enum Phase {
        case idle
        case readingHeaders(buffer: Data, scannedOffset: Int)
        case readingFixedBody(head: RemoteHTTPHead, auth: RemoteValidatedAuthContext, expectedLength: Int, body: Data)
        case readingChunkedBody(head: RemoteHTTPHead, auth: RemoteValidatedAuthContext, decoder: RemoteChunkedBodyDecoder)
    }

    var phase: Phase = .readingHeaders(buffer: Data(), scannedOffset: 0)
}

/// Coordena ciclo de vida único por conexão TCP (resposta única, cancelamento de timeout/long-poll e liberação de slots).
private final class RemoteConnectionLifecycle: @unchecked Sendable {
    private let lock = NSLock()
    private var responded = false
    private var closed = false
    private var slotReleased = false
    private var uploadSlotHeld = false
    private var readTimeoutTask: Task<Void, Never>?
    private var requestTask: Task<Void, Never>?
    private let counter: RemoteConnectionCounter
    private let uploadCounter: RemoteConnectionCounter

    init(
        counter: RemoteConnectionCounter,
        uploadCounter: RemoteConnectionCounter,
        slotAcquired: Bool
    ) {
        self.counter = counter
        self.uploadCounter = uploadCounter
        self.slotReleased = !slotAcquired
    }

    var hasResponded: Bool {
        lock.lock()
        defer { lock.unlock() }
        return responded
    }

    func markUploadSlotAcquired() {
        var releaseImmediately = false
        lock.lock()
        if closed {
            releaseImmediately = true
        } else {
            uploadSlotHeld = true
        }
        lock.unlock()
        if releaseImmediately {
            uploadCounter.release()
        }
    }

    func setReadTimeoutTask(_ task: Task<Void, Never>) {
        lock.lock()
        if responded || closed {
            lock.unlock()
            task.cancel()
            return
        }
        readTimeoutTask = task
        lock.unlock()
    }

    func cancelReadTimeout() {
        lock.lock()
        let task = readTimeoutTask
        readTimeoutTask = nil
        lock.unlock()
        task?.cancel()
    }

    func setRequestTask(_ task: Task<Void, Never>) {
        lock.lock()
        if responded || closed {
            lock.unlock()
            task.cancel()
            return
        }
        requestTask = task
        lock.unlock()
    }

    func tryBeginResponse() -> Bool {
        lock.lock()
        if responded || closed {
            lock.unlock()
            return false
        }
        responded = true
        let readTask = readTimeoutTask
        readTimeoutTask = nil
        requestTask = nil
        lock.unlock()
        readTask?.cancel()
        return true
    }

    /// Cancela a task de roteamento/long-poll se a conexão cair antes da resposta ser enviada.
    func cancelRequestIfUnresponded() {
        lock.lock()
        guard !responded else {
            lock.unlock()
            return
        }
        closed = true
        let readTask = readTimeoutTask
        let reqTask = requestTask
        readTimeoutTask = nil
        requestTask = nil
        lock.unlock()
        readTask?.cancel()
        reqTask?.cancel()
    }

    func releaseSlotIfNeeded() {
        lock.lock()
        closed = true
        let shouldRelease = !slotReleased
        slotReleased = true
        let shouldReleaseUpload = uploadSlotHeld
        uploadSlotHeld = false
        let readTask = readTimeoutTask
        let reqTask = requestTask
        readTimeoutTask = nil
        requestTask = nil
        lock.unlock()
        readTask?.cancel()
        reqTask?.cancel()
        if shouldReleaseUpload {
            uploadCounter.release()
        }
        if shouldRelease {
            counter.release()
        }
    }
}

/// Servidor HTTP/Long-Poll embarcado no zspeak para atender o app e teclado Android/iPhone.
@MainActor
@Observable
final class RemoteBridgeServer {

    static let defaultPort: UInt16 = 48731
    static let defaultMaxConcurrentUploads = 4
    /// Tempo máximo de inatividade para remover automaticamente dispositivos fantasma (`transcriptionCount == 0`).
    static let ghostDeviceMaxAgeSeconds: TimeInterval = 24 * 60 * 60
    /// Intervalo mínimo entre gravações de `lastSeenAt` no `UserDefaults` quando não há mudança estrutural.
    static let defaultDeviceSaveMinIntervalSeconds: TimeInterval = 30

    enum DefaultsKey {
        static let enabled = "remoteBridge.enabled"
        static let port = "remoteBridge.port"
        static let token = "remoteBridge.token"
        static let devices = "remoteBridge.devices"
        static let revokedDeviceIDs = "remoteBridge.revokedDeviceIDs"
        static let bindScope = "remoteBridge.bindScope"
        static let customExternalURL = "remoteBridge.customExternalURL"
    }

    // MARK: - Estado observado pela UI

    var isEnabled: Bool {
        didSet {
            userDefaults.set(isEnabled, forKey: DefaultsKey.enabled)
            if isEnabled {
                startIfEnabled()
            } else {
                stop()
            }
        }
    }

    var bindScope: RemoteBindScope {
        didSet {
            userDefaults.set(bindScope.rawValue, forKey: DefaultsKey.bindScope)
            securityState.update(bindScope: bindScope)
            if bindScope == .localNetwork {
                logger.warning("Servidor remoto em modo Rede local/Tailscale opera em HTTP sem TLS; prefira Tailscale ou túnel VPS (HTTPS).")
            }
            guard oldValue != bindScope else { return }
            if isEnabled {
                stop()
                startIfEnabled()
            }
        }
    }

    var customExternalURL: String {
        didSet {
            let trimmed = customExternalURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed != customExternalURL {
                customExternalURL = trimmed
                return
            }
            userDefaults.set(trimmed, forKey: DefaultsKey.customExternalURL)
        }
    }

    private(set) var isRunning = false
    private(set) var activePort: UInt16 = RemoteBridgeServer.defaultPort
    private(set) var lastError: String?
    /// Erro explícito quando a gravação do token no armazenamento seguro (Keychain) retorna `false`.
    private(set) var tokenPersistenceError: String?
    private(set) var isCompanionConnected = false
    private(set) var companionState: String = "offline"
    private(set) var lastRemoteTranscriptionAt: Date?
    private(set) var lastRemoteProcessingMs: Int?
    private(set) var lastRemoteSourceApp: String?
    private(set) var connectedDevices: [RemoteDeviceInfo] = []
    private(set) var revokedDeviceIDs: Set<String> = []
    private(set) var blockedAttemptsCount: Int = 0
    /// Vazio até `credentialsLoaded`; o servidor só escuta depois disso.
    private(set) var authToken: String
    private(set) var credentialsLoaded = false

    /// Indica exposição HTTP sem TLS em rede local (Wi-Fi/LAN).
    var isPlaintextLANExposureActive: Bool {
        bindScope == .localNetwork
    }

    /// Aviso explícito de segurança quando o servidor aceita conexões HTTP sem TLS na LAN.
    var transportSecurityWarning: String? {
        guard bindScope == .localNetwork else { return nil }
        return "Modo Rede local / Tailscale usa HTTP sem TLS na rede local. Prefira Tailscale ou Túnel VPS (HTTPS) para proteger áudio, histórico e tokens Bearer."
    }

    /// Quantidade de dispositivos registrados que nunca concluíram transcrição.
    var ghostDevicesCount: Int {
        connectedDevices.filter { $0.transcriptionCount == 0 }.count
    }

    /// Indica se o armazenamento do token Bearer está usando o Keychain real do macOS.
    var usesKeychainTokenStorage: Bool {
        tokenStorage is KeychainRemoteBridgeTokenStorage
    }

    /// Evita acessar o Keychain real durante execuções de testes (`swift test` / XCTest),
    /// pois o binário de teste gravaria itens com ACL incompatível com `/Applications/zspeak.app`.
    nonisolated static var isRunningUnderUnitTests: Bool {
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil
            || env["XCTestBundlePath"] != nil
            || env["XCTestSessionIdentifier"] != nil {
            return true
        }
        let processName = ProcessInfo.processInfo.processName.lowercased()
        if processName.contains("xctest") || processName.contains("swiftpm-testing-helper") {
            return true
        }
        if NSClassFromString("XCTestCase") != nil {
            return true
        }
        return Bundle.allBundles.contains { $0.bundlePath.hasSuffix(".xctest") }
    }

    let broker = RemoteSessionBroker()

    private let userDefaults: UserDefaults
    private let tokenStorage: any RemoteBridgeTokenStorageProtocol
    private let deviceSaveMinInterval: TimeInterval
    private let maxConcurrentConnections: Int
    private let maxConcurrentUploads: Int
    private let requestReadTimeoutSeconds: TimeInterval
    private let connectionCounter = RemoteConnectionCounter()
    private let uploadCounter = RemoteConnectionCounter()
    private let securityState: RemoteBridgeSecurityState
    private var deviceTokens: [String: String] = [:]
    private var credentialsLoadTask: Task<Credentials?, Never>?
    var transcribeSamples: @MainActor ([Float], String) async throws -> RemoteTranscriptionOutcome
    var transcribeDeviceSamples: (@MainActor ([Float], String, RemoteRequestDevice) async throws -> RemoteTranscriptionOutcome)?
    var transcribePreviewSamples: (@MainActor ([Float]) async throws -> RemoteTranscriptionOutcome)?
    var statusProvider: @MainActor () -> (modelName: String, modelReady: Bool, version: String)
    var historyProvider: (@MainActor (_ offset: Int, _ limit: Int) -> RemoteHistoryResponse)?
    private let queue = DispatchQueue(label: "com.zspeak.remote-bridge")
    private let connectionQueue = DispatchQueue(label: "com.zspeak.remote-bridge.connections", qos: .userInitiated)
    private var listener: NWListener?
    private var statusMonitorTask: Task<Void, Never>?
    private var pendingDevicesSaveTask: Task<Void, Never>?
    private var lastDevicesSavedAt: Date?
    private var devicesDirty = false
    private var lastGhostPruneAt: Date?
    private(set) var devicesPersistCount = 0

    init(
        userDefaults: UserDefaults = .standard,
        tokenStorage: (any RemoteBridgeTokenStorageProtocol)? = nil,
        defersCredentialLoading: Bool? = nil,
        deviceSaveMinInterval: TimeInterval = RemoteBridgeServer.defaultDeviceSaveMinIntervalSeconds,
        maxConcurrentConnections: Int = 32,
        maxConcurrentUploads: Int = RemoteBridgeServer.defaultMaxConcurrentUploads,
        requestReadTimeoutSeconds: TimeInterval = 15,
        authRateLimiter: RemoteAuthRateLimiter = RemoteAuthRateLimiter(),
        transcribeSamples: @escaping @MainActor ([Float], String) async throws -> RemoteTranscriptionOutcome = { _, _ in
            throw NSError(
                domain: "com.zspeak.remote-bridge",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Pipeline de transcrição não conectado."]
            )
        },
        statusProvider: @escaping @MainActor () -> (modelName: String, modelReady: Bool, version: String) = {
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
            return (Transcriber.modelName, false, version)
        }
    ) {
        self.userDefaults = userDefaults
        let resolvedTokenStorage: any RemoteBridgeTokenStorageProtocol
        if let tokenStorage {
            resolvedTokenStorage = tokenStorage
        } else if userDefaults === UserDefaults.standard && !Self.isRunningUnderUnitTests {
            resolvedTokenStorage = KeychainRemoteBridgeTokenStorage()
        } else {
            resolvedTokenStorage = InMemoryRemoteBridgeTokenStorage()
        }
        self.tokenStorage = resolvedTokenStorage
        self.deviceSaveMinInterval = max(0, deviceSaveMinInterval)
        self.maxConcurrentConnections = max(1, maxConcurrentConnections)
        self.maxConcurrentUploads = max(1, maxConcurrentUploads)
        self.requestReadTimeoutSeconds = max(0.1, requestReadTimeoutSeconds)
        self.transcribeSamples = transcribeSamples
        self.statusProvider = statusProvider

        let trimmedExternalURL = (userDefaults.string(forKey: DefaultsKey.customExternalURL) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.customExternalURL = trimmedExternalURL

        let loadedDevices: [RemoteDeviceInfo]
        if let data = userDefaults.data(forKey: DefaultsKey.devices),
           let decoded = try? JSONDecoder().decode([RemoteDeviceInfo].self, from: data) {
            loadedDevices = decoded.sorted { $0.lastSeenAt > $1.lastSeenAt }
        } else {
            loadedDevices = []
        }
        self.connectedDevices = loadedDevices

        let loadedRevoked = Set(userDefaults.stringArray(forKey: DefaultsKey.revokedDeviceIDs) ?? [])
        self.revokedDeviceIDs = loadedRevoked

        if userDefaults.object(forKey: DefaultsKey.enabled) != nil {
            self.isEnabled = userDefaults.bool(forKey: DefaultsKey.enabled)
        } else {
            // Novos usuários iniciam desligados por padrão; quem já tinha URL externa ou aparelho com ditados mantém ativo.
            let hasExistingSetup = !trimmedExternalURL.isEmpty || loadedDevices.contains { $0.transcriptionCount > 0 }
            self.isEnabled = hasExistingSetup
        }

        let resolvedBindScope: RemoteBindScope
        if let rawScope = userDefaults.string(forKey: DefaultsKey.bindScope),
           let parsedScope = RemoteBindScope(rawValue: rawScope) {
            resolvedBindScope = parsedScope
        } else {
            resolvedBindScope = .loopbackOnly
        }
        self.bindScope = resolvedBindScope

        let storedPort = userDefaults.integer(forKey: DefaultsKey.port)
        if storedPort > 0 && storedPort <= Int(UInt16.max) {
            self.activePort = UInt16(storedPort)
        } else {
            self.activePort = Self.defaultPort
        }

        self.authToken = ""
        self.securityState = RemoteBridgeSecurityState(
            legacyToken: "",
            deviceTokens: [:],
            revokedDeviceIDs: loadedRevoked,
            bindScope: resolvedBindScope,
            authRateLimiter: authRateLimiter
        )

        // O Keychain pode abrir um diálogo de senha e bloquear a thread que o lê.
        // No app real a leitura fica para o primeiro uso, fora da main thread.
        if !(defersCredentialLoading ?? (resolvedTokenStorage is KeychainRemoteBridgeTokenStorage)) {
            ensureCredentialsLoaded()
        }

        // Limpa automaticamente entradas fantasma (count == 0) inativas há mais de 24h.
        _ = pruneStaleGhostDevices()
    }

    // MARK: - Credenciais

    static let keychainAccessDeniedMessage = "O macOS não liberou o acesso às Chaves. Os pareamentos foram preservados; abra esta tela de novo e escolha Sempre Permitir."

    private struct Credentials: Sendable {
        let token: String
        let deviceTokens: [String: String]
        let discardsLegacyToken: Bool
        let saveError: String?
    }

    /// Carrega os tokens fora da main thread. Chamadas simultâneas compartilham
    /// a mesma leitura, para o macOS não repetir o pedido de senha.
    func loadCredentials() async {
        guard !credentialsLoaded else { return }
        let task: Task<Credentials?, Never>
        if let credentialsLoadTask {
            task = credentialsLoadTask
        } else {
            let storage = tokenStorage
            let legacyToken = userDefaults.string(forKey: DefaultsKey.token)
            task = Task {
                await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .userInitiated).async {
                        continuation.resume(returning: Self.readCredentials(from: storage, legacyToken: legacyToken))
                    }
                }
            }
            credentialsLoadTask = task
        }
        let credentials = await task.value
        credentialsLoadTask = nil
        applyCredentials(credentials)
    }

    /// Leitura síncrona para ações explícitas que alteram tokens: gravar sem ter
    /// lido antes apagaria os dispositivos já pareados.
    @discardableResult
    func ensureCredentialsLoaded() -> Bool {
        guard !credentialsLoaded else { return true }
        applyCredentials(Self.readCredentials(
            from: tokenStorage,
            legacyToken: userDefaults.string(forKey: DefaultsKey.token)
        ))
        return credentialsLoaded
    }

    /// Lê os tokens e migra o token legado (texto puro no UserDefaults) para o Keychain.
    /// `nil` quando o acesso foi negado; nesse caso nada é gravado.
    nonisolated private static func readCredentials(
        from storage: any RemoteBridgeTokenStorageProtocol,
        legacyToken: String?
    ) -> Credentials? {
        guard let tokens = try? storage.loadStoredTokens() else { return nil }
        let deviceTokens = tokens.deviceTokens
        let stored = tokens.token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !stored.isEmpty {
            return Credentials(token: stored, deviceTokens: deviceTokens, discardsLegacyToken: true, saveError: nil)
        }
        let legacy = legacyToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !legacy.isEmpty {
            let saved = storage.saveToken(legacy)
            return Credentials(
                token: legacy,
                deviceTokens: deviceTokens,
                discardsLegacyToken: saved,
                saveError: saved ? nil : "Não foi possível salvar o token remoto no Keychain durante a migração. A cópia legada foi mantida temporariamente."
            )
        }
        let generated = generateToken()
        let saved = storage.saveToken(generated)
        return Credentials(
            token: generated,
            deviceTokens: deviceTokens,
            discardsLegacyToken: true,
            saveError: saved ? nil : "Não foi possível salvar o token de acesso no Keychain. O pareamento pode mudar após reiniciar o app."
        )
    }

    private func applyCredentials(_ credentials: Credentials?) {
        guard !credentialsLoaded else { return }
        guard let credentials else {
            handleTokenSaveFailure(Self.keychainAccessDeniedMessage)
            return
        }
        clearTokenPersistenceErrorIfSet()
        authToken = credentials.token
        deviceTokens = credentials.deviceTokens.filter { !revokedDeviceIDs.contains($0.key) && !$0.value.isEmpty }
        if credentials.discardsLegacyToken, userDefaults.object(forKey: DefaultsKey.token) != nil {
            userDefaults.removeObject(forKey: DefaultsKey.token)
        }
        securityState.update(
            legacyToken: authToken,
            deviceTokens: deviceTokens,
            revokedDeviceIDs: revokedDeviceIDs
        )
        credentialsLoaded = true
        if let saveError = credentials.saveError {
            handleTokenSaveFailure(saveError)
        }
    }

    // MARK: - Ciclo de vida

    func startIfEnabled() {
        guard isEnabled, listener == nil else { return }
        guard credentialsLoaded else {
            Task {
                await loadCredentials()
                if credentialsLoaded { startIfEnabled() }
            }
            return
        }
        let configuredPort = userDefaults.integer(forKey: DefaultsKey.port)
        let targetPort = (configuredPort > 0 && configuredPort <= Int(UInt16.max))
            ? UInt16(configuredPort)
            : Self.defaultPort
        _ = try? startListener(port: targetPort)
    }

    /// Inicia o servidor em uma porta específica (ou `0` para porta efêmera em testes)
    /// e aguarda até o socket estar pronto para aceitar conexões.
    @discardableResult
    func startAndWaitUntilReady(port: UInt16? = nil) async throws -> UInt16 {
        await loadCredentials()
        guard credentialsLoaded else {
            throw NSError(
                domain: "com.zspeak.remote-bridge",
                code: -3,
                userInfo: [NSLocalizedDescriptionKey: Self.keychainAccessDeniedMessage]
            )
        }
        let targetPort = port ?? activePort
        if listener != nil {
            stop()
        }

        let nwListener = try startListener(port: targetPort)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))

        while ContinuousClock.now < deadline {
            if case .ready = nwListener.state, let boundPort = nwListener.port?.rawValue, boundPort > 0 {
                activePort = boundPort
                isRunning = true
                lastError = nil
                return boundPort
            }
            if case .failed(let error) = nwListener.state {
                throw error
            }
            try await Task.sleep(for: .milliseconds(15))
        }

        throw NSError(
            domain: "com.zspeak.remote-bridge",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: "Timeout ao iniciar servidor remoto."]
        )
    }

    @discardableResult
    private func startListener(port: UInt16) throws -> NWListener {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true

        let nwListener: NWListener
        if bindScope == .loopbackOnly {
            let nwPort: NWEndpoint.Port = (port == 0) ? .any : (NWEndpoint.Port(rawValue: port) ?? .any)
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)
            nwListener = try NWListener(using: params)
        } else if port == 0 {
            nwListener = try NWListener(using: params)
        } else if let nwPort = NWEndpoint.Port(rawValue: port) {
            nwListener = try NWListener(using: params, on: nwPort)
        } else {
            nwListener = try NWListener(using: params)
        }

        nwListener.stateUpdateHandler = { [weak self] newState in
            Task { @MainActor [weak self] in
                guard let self, self.listener === nwListener else { return }
                switch newState {
                case .ready:
                    if let bound = nwListener.port?.rawValue {
                        self.activePort = bound
                    }
                    self.isRunning = true
                    self.lastError = nil
                    logger.info("Servidor remoto ativo na porta \(self.activePort)")
                case .failed(let error):
                    self.isRunning = false
                    self.lastError = error.localizedDescription
                    logger.error("Erro no servidor remoto: \(error.localizedDescription, privacy: .public)")
                case .cancelled:
                    self.isRunning = false
                default:
                    break
                }
            }
        }

        nwListener.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection)
        }

        if bindScope == .localNetwork {
            logger.warning("Servidor remoto iniciado em Rede local/Tailscale (HTTP sem TLS). Prefira Tailscale ou túnel VPS (HTTPS).")
        }

        self.listener = nwListener
        nwListener.start(queue: queue)
        startStatusMonitor()
        return nwListener
    }

    func stop() {
        statusMonitorTask?.cancel()
        statusMonitorTask = nil
        pendingDevicesSaveTask?.cancel()
        pendingDevicesSaveTask = nil
        if devicesDirty {
            persistDevicesImmediately()
        }
        listener?.cancel()
        listener = nil
        isRunning = false
        isCompanionConnected = false
        companionState = "offline"
        let broker = self.broker
        Task {
            await broker.shutdown()
        }
    }

    func updatePort(_ newPort: UInt16) {
        guard newPort > 0 else { return }
        userDefaults.set(Int(newPort), forKey: DefaultsKey.port)
        activePort = newPort
        if isEnabled {
            stop()
            startIfEnabled()
        }
    }

    func regenerateToken(revokeDeviceTokens: Bool = false) {
        guard ensureCredentialsLoaded() else { return }
        let fresh = Self.generateToken()
        let legacySaved = tokenStorage.saveToken(fresh)
        userDefaults.removeObject(forKey: DefaultsKey.token)
        authToken = fresh
        revokedDeviceIDs.removeAll()
        userDefaults.removeObject(forKey: DefaultsKey.revokedDeviceIDs)

        var deviceTokensSaved = true
        if revokeDeviceTokens {
            deviceTokens.removeAll()
            deviceTokensSaved = tokenStorage.saveDeviceTokens(deviceTokens)
        }
        securityState.update(
            legacyToken: fresh,
            deviceTokens: revokeDeviceTokens ? deviceTokens : nil,
            revokedDeviceIDs: revokedDeviceIDs
        )
        if !legacySaved || !deviceTokensSaved {
            handleTokenSaveFailure("Não foi possível salvar o novo token de acesso no Keychain. O pareamento pode mudar após reiniciar o app.")
        } else {
            clearTokenPersistenceErrorIfSet()
        }
    }

    /// Emite um token revogável exclusivo para um dispositivo, preservando compatibilidade com o token legado.
    /// Devolve vazio, sem gravar nada, se o Keychain não liberar o acesso.
    @discardableResult
    func issueDeviceToken(for deviceId: String) -> String {
        guard ensureCredentialsLoaded() else { return "" }
        let sanitizedID = RemoteHeaderSanitizer.sanitize(deviceId, maxLength: 64) ?? deviceId
        let token = Self.generateToken()
        deviceTokens[sanitizedID] = token
        revokedDeviceIDs.remove(sanitizedID)
        userDefaults.set(Array(revokedDeviceIDs).sorted(), forKey: DefaultsKey.revokedDeviceIDs)
        let saved = tokenStorage.saveDeviceTokens(deviceTokens)
        securityState.update(deviceTokens: deviceTokens, revokedDeviceIDs: revokedDeviceIDs)
        if !saved {
            handleTokenSaveFailure("Não foi possível salvar o token do dispositivo no Keychain. O pareamento pode mudar após reiniciar o app.")
        } else {
            clearTokenPersistenceErrorIfSet()
        }
        return token
    }

    /// Consulta o token exclusivo atualmente emitido para `deviceId`, se existir.
    func deviceToken(for deviceId: String) -> String? {
        let sanitizedID = RemoteHeaderSanitizer.sanitize(deviceId, maxLength: 64) ?? deviceId
        return deviceTokens[sanitizedID]
    }

    /// Revoga o token individual de um dispositivo e bloqueia seu `X-Device-Id` mesmo no token legado.
    func revokeDeviceToken(for deviceId: String) {
        ensureCredentialsLoaded()
        let sanitizedID = RemoteHeaderSanitizer.sanitize(deviceId, maxLength: 64) ?? deviceId
        let hadToken = deviceTokens.removeValue(forKey: sanitizedID) != nil
        revokedDeviceIDs.insert(sanitizedID)
        userDefaults.set(Array(revokedDeviceIDs).sorted(), forKey: DefaultsKey.revokedDeviceIDs)
        var saved = true
        if hadToken {
            saved = tokenStorage.saveDeviceTokens(deviceTokens)
        }
        securityState.update(deviceTokens: deviceTokens, revokedDeviceIDs: revokedDeviceIDs)
        if !saved {
            handleTokenSaveFailure("Não foi possível atualizar a revogação de tokens no Keychain.")
        } else if hadToken {
            clearTokenPersistenceErrorIfSet()
        }
    }

    func removeDevice(id: String) {
        let before = connectedDevices.count
        connectedDevices.removeAll { $0.id == id }
        if connectedDevices.count != before {
            persistDevicesImmediately()
        }
        revokeDeviceToken(for: id)
    }

    private func handleTokenSaveFailure(_ message: String) {
        logger.error("\(message, privacy: .public)")
        tokenPersistenceError = message
        if lastError == nil {
            lastError = message
        }
    }

    private func clearTokenPersistenceErrorIfSet() {
        guard let previous = tokenPersistenceError else { return }
        tokenPersistenceError = nil
        if lastError == previous {
            lastError = nil
        }
    }

    private func syncBlockedAttemptsCount() {
        let latest = securityState.currentBlockedAttemptsCount()
        if blockedAttemptsCount != latest {
            blockedAttemptsCount = latest
        }
    }

    /// Remove manualmente todos os dispositivos sem nenhuma transcrição concluída (`transcriptionCount == 0`).
    @discardableResult
    func removeGhostDevices() -> Int {
        let before = connectedDevices.count
        connectedDevices.removeAll { $0.transcriptionCount == 0 }
        let removed = before - connectedDevices.count
        if removed > 0 {
            persistDevicesImmediately()
        }
        return removed
    }

    /// Remove automaticamente entradas fantasma (`transcriptionCount == 0`) mais antigas que `maxAge`.
    @discardableResult
    func pruneStaleGhostDevices(
        maxAge: TimeInterval = RemoteBridgeServer.ghostDeviceMaxAgeSeconds,
        now: Date = Date()
    ) -> Int {
        lastGhostPruneAt = now
        let before = connectedDevices.count
        connectedDevices.removeAll { device in
            device.transcriptionCount == 0 && now.timeIntervalSince(device.lastSeenAt) > maxAge
        }
        let removed = before - connectedDevices.count
        if removed > 0 {
            persistDevicesImmediately(now: now)
        }
        return removed
    }

    private func hasExplicitDeviceHeaders(_ request: RemoteHTTPRequest) -> Bool {
        RemoteHeaderSanitizer.sanitize(request.headers["x-device-id"]) != nil
            || RemoteHeaderSanitizer.sanitize(request.headers["x-device-name"]) != nil
            || RemoteHeaderSanitizer.sanitize(request.headers["x-device-platform"]) != nil
    }

    private func extractDevice(
        from request: RemoteHTTPRequest,
        authenticatedDeviceID: String? = nil
    ) -> RemoteRequestDevice {
        let rawName = RemoteHeaderSanitizer.sanitize(request.headers["x-device-name"], maxLength: 64)
        let rawPlatform = RemoteHeaderSanitizer.sanitize(request.headers["x-device-platform"], maxLength: 32)
        let rawID = RemoteHeaderSanitizer.sanitize(request.headers["x-device-id"], maxLength: 64)
        let sourceApp = RemoteHeaderSanitizer.sanitize(request.headers["x-source-app"], maxLength: 64)

        let existing = authenticatedDeviceID.flatMap { id in
            connectedDevices.first { $0.id == id }
        }
        let name = rawName ?? existing?.name ?? rawPlatform ?? sourceApp ?? "Dispositivo móvel"

        let platform: String
        if let rawPlatform {
            platform = rawPlatform
        } else if let existingPlatform = existing?.platform {
            platform = existingPlatform
        } else if name.localizedCaseInsensitiveContains("iphone") || name.localizedCaseInsensitiveContains("ipad") {
            platform = "iOS"
        } else if name.localizedCaseInsensitiveContains("pixel") || name.localizedCaseInsensitiveContains("android") {
            platform = "Android"
        } else {
            platform = "Mobile"
        }

        // Quando autenticado por token exclusivo, impede falsificar outro `X-Device-Id`.
        let id = authenticatedDeviceID ?? rawID ?? "\(platform.lowercased()):\(name.lowercased())"
        return RemoteRequestDevice(id: id, name: name, platform: platform)
    }

    private func touchDevice(_ device: RemoteRequestDevice) {
        let now = Date()
        var structuralOrMetadataChange = false

        if let idx = connectedDevices.firstIndex(where: { $0.id == device.id }) {
            if connectedDevices[idx].name != device.name || connectedDevices[idx].platform != device.platform {
                connectedDevices[idx].name = device.name
                connectedDevices[idx].platform = device.platform
                structuralOrMetadataChange = true
            }
            connectedDevices[idx].lastSeenAt = now
            if idx != 0 {
                connectedDevices.sort { $0.lastSeenAt > $1.lastSeenAt }
            }
        } else {
            connectedDevices.append(
                RemoteDeviceInfo(
                    id: device.id,
                    name: device.name,
                    platform: device.platform,
                    firstSeenAt: now,
                    lastSeenAt: now,
                    lastTranscriptionAt: nil,
                    transcriptionCount: 0,
                    lastProcessingMs: nil
                )
            )
            connectedDevices.sort { $0.lastSeenAt > $1.lastSeenAt }
            if connectedDevices.count > 20 {
                // Descarta entradas fantasma (count == 0) primeiro antes de remover aparelhos com histórico real.
                while connectedDevices.count > 20 {
                    if let ghostIdx = connectedDevices.lastIndex(where: { $0.transcriptionCount == 0 }) {
                        connectedDevices.remove(at: ghostIdx)
                    } else {
                        connectedDevices.removeLast()
                    }
                }
            }
            structuralOrMetadataChange = true
        }

        if lastGhostPruneAt == nil || now.timeIntervalSince(lastGhostPruneAt!) >= 3600 {
            _ = pruneStaleGhostDevices(now: now)
        }

        if structuralOrMetadataChange {
            persistDevicesImmediately(now: now)
        } else {
            scheduleThrottledDevicesSave(now: now)
        }
    }

    private func recordDeviceTranscription(deviceId: String, processingMs: Int) {
        guard let idx = connectedDevices.firstIndex(where: { $0.id == deviceId }) else { return }
        let now = Date()
        connectedDevices[idx].lastSeenAt = now
        connectedDevices[idx].lastTranscriptionAt = now
        connectedDevices[idx].transcriptionCount += 1
        connectedDevices[idx].lastProcessingMs = processingMs
        connectedDevices.sort { $0.lastSeenAt > $1.lastSeenAt }
        persistDevicesImmediately(now: now)
    }

    private func scheduleThrottledDevicesSave(now: Date = Date()) {
        devicesDirty = true
        if deviceSaveMinInterval <= 0 {
            persistDevicesImmediately(now: now)
            return
        }
        if let lastSaved = lastDevicesSavedAt {
            let elapsed = now.timeIntervalSince(lastSaved)
            if elapsed >= deviceSaveMinInterval {
                persistDevicesImmediately(now: now)
                return
            }
            guard pendingDevicesSaveTask == nil else { return }
            let remainingMs = max(50, Int((deviceSaveMinInterval - elapsed) * 1000))
            pendingDevicesSaveTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(remainingMs))
                guard !Task.isCancelled, let self else { return }
                self.pendingDevicesSaveTask = nil
                if self.devicesDirty {
                    self.persistDevicesImmediately()
                }
            }
        } else {
            persistDevicesImmediately(now: now)
        }
    }

    private func persistDevicesImmediately(now: Date = Date()) {
        pendingDevicesSaveTask?.cancel()
        pendingDevicesSaveTask = nil
        devicesDirty = false
        lastDevicesSavedAt = now
        if let encoded = try? JSONEncoder().encode(connectedDevices) {
            userDefaults.set(encoded, forKey: DefaultsKey.devices)
            devicesPersistCount += 1
        }
    }

    func availableEndpoints() -> [RemoteEndpointOption] {
        RemoteNetworkAddresses.detect(
            port: activePort,
            bindScope: bindScope,
            externalURL: customExternalURL
        )
    }

    func pairingURL(baseURL: String, masked: Bool = false) -> String {
        buildPairingURL(baseURL: baseURL, token: authToken, masked: masked)
    }

    /// Gera URL de pareamento com token exclusivo e revogável para o dispositivo informado.
    func pairingURL(baseURL: String, deviceId: String, masked: Bool = false) -> String {
        if masked {
            return buildPairingURL(baseURL: baseURL, token: "", masked: true)
        }
        let sanitizedID = RemoteHeaderSanitizer.sanitize(deviceId, maxLength: 64) ?? deviceId
        let token = deviceTokens[sanitizedID] ?? issueDeviceToken(for: sanitizedID)
        return buildPairingURL(baseURL: baseURL, token: token, masked: false)
    }

    private func buildPairingURL(baseURL: String, token: String, masked: Bool) -> String {
        if masked {
            var components = URLComponents()
            components.scheme = "zspeak"
            components.host = "pair"
            components.queryItems = [
                URLQueryItem(name: "url", value: baseURL),
            ]
            let prefix = components.string ?? "zspeak://pair?url=\(baseURL)"
            return "\(prefix)&token=••••••••"
        }
        var components = URLComponents()
        components.scheme = "zspeak"
        components.host = "pair"
        components.queryItems = [
            URLQueryItem(name: "url", value: baseURL),
            URLQueryItem(name: "token", value: token),
        ]
        return components.string ?? "zspeak://pair?url=\(baseURL)&token=\(token)"
    }

    // MARK: - Monitoramento de status para UI (orientado a eventos via AsyncStream)

    private func startStatusMonitor() {
        statusMonitorTask?.cancel()
        let broker = self.broker
        statusMonitorTask = Task { @MainActor [weak self] in
            let stream = await broker.companionStatusStream()
            for await snapshot in stream {
                guard !Task.isCancelled, let self else { break }
                if self.isCompanionConnected != snapshot.isConnected {
                    self.isCompanionConnected = snapshot.isConnected
                }
                if self.companionState != snapshot.state {
                    self.companionState = snapshot.state
                }
            }
        }
    }

    // MARK: - Conexões TCP

    private nonisolated static func isLongPollPath(_ path: String) -> Bool {
        switch path {
        case "/v1/remote/companion/poll",
             "/v1/remote/result",
             "/v1/remote/latest",
             "/v1/remote/preview":
            return true
        default:
            return false
        }
    }

    private nonisolated func handleConnection(_ connection: NWConnection) {
        let acquired = connectionCounter.tryAcquire(limit: maxConcurrentConnections)
        let lifecycle = RemoteConnectionLifecycle(
            counter: connectionCounter,
            uploadCounter: uploadCounter,
            slotAcquired: acquired
        )

        connection.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled:
                lifecycle.releaseSlotIfNeeded()
            default:
                break
            }
        }

        // Usa fila compartilhada dedicada para conexões TCP em vez de alocar uma DispatchQueue por socket.
        connection.start(queue: connectionQueue)

        if !acquired {
            Self.sendAndClose(.error("Servidor ocupado.", statusCode: 503), on: connection, lifecycle: lifecycle)
            return
        }

        let timeoutSeconds = requestReadTimeoutSeconds
        let timeoutTask = Task {
            try? await Task.sleep(for: .milliseconds(Int(timeoutSeconds * 1000)))
            guard !Task.isCancelled else { return }
            Self.sendAndClose(
                .error("Tempo esgotado lendo requisição HTTP.", statusCode: 408),
                on: connection,
                lifecycle: lifecycle
            )
        }
        lifecycle.setReadTimeoutTask(timeoutTask)

        let socketKey = Self.socketHostIP(from: connection.endpoint)
        let receiveState = RemoteReceiveState()
        receiveLoop(connection: connection, state: receiveState, lifecycle: lifecycle, socketKey: socketKey)
    }

    private nonisolated func receiveLoop(
        connection: NWConnection,
        state: RemoteReceiveState,
        lifecycle: RemoteConnectionLifecycle,
        socketKey: String
    ) {
        let maxReadLength: Int
        switch state.phase {
        case .idle:
            return
        case .readingHeaders:
            maxReadLength = RemoteHTTPParser.maxHeaderBytes + 1
        case .readingFixedBody(_, _, let expectedLength, let body):
            let remaining = max(1, expectedLength - body.count)
            maxReadLength = min(256 * 1024, remaining)
        case .readingChunkedBody:
            maxReadLength = 256 * 1024
        }

        connection.receive(minimumIncompleteLength: 1, maximumLength: maxReadLength) { [weak self] data, _, isComplete, error in
            guard let self else {
                lifecycle.releaseSlotIfNeeded()
                connection.cancel()
                return
            }

            if let error {
                logger.debug("Erro de leitura TCP: \(error.localizedDescription, privacy: .public)")
                lifecycle.releaseSlotIfNeeded()
                connection.cancel()
                return
            }

            // Extrai a fase antes de mutar buffers para manter refcount=1 e evitar cópias CoW O(n²).
            let currentPhase = state.phase
            state.phase = .idle

            switch currentPhase {
            case .idle:
                lifecycle.releaseSlotIfNeeded()
                connection.cancel()

            case .readingHeaders(var headerBuffer, let scannedOffset):
                if let data, !data.isEmpty {
                    headerBuffer.append(data)
                }

                switch RemoteHTTPParser.parseHead(headerBuffer, searchFromOffset: scannedOffset) {
                case .incomplete:
                    if isComplete {
                        Self.sendAndClose(.error("Requisição HTTP incompleta.", statusCode: 400), on: connection, lifecycle: lifecycle)
                    } else {
                        let nextScanOffset = max(0, headerBuffer.count - 3)
                        state.phase = .readingHeaders(buffer: headerBuffer, scannedOffset: nextScanOffset)
                        self.receiveLoop(connection: connection, state: state, lifecycle: lifecycle, socketKey: socketKey)
                    }

                case .invalid(let statusCode, let message):
                    Self.sendAndClose(.error(message, statusCode: statusCode), on: connection, lifecycle: lifecycle)

                case .complete(let head):
                    // Valida Bearer, rate limit, rota, método e Content-Length ANTES de buffar o body.
                    let validation = self.securityState.validate(
                        head: head,
                        socketKey: socketKey,
                        allowedMethodsByPath: Self.allowedMethodsByPath,
                        maxControlBodyBytes: Self.maxControlBodyBytes
                    )
                    switch validation {
                    case .reject(let response, let blockedIncremented):
                        if blockedIncremented {
                            Task { @MainActor [weak self] in
                                self?.syncBlockedAttemptsCount()
                            }
                        }
                        Self.sendAndClose(response, on: connection, lifecycle: lifecycle)

                    case .proceed(let auth, let maxBodyBytes, let requiresUploadSlot):
                        if requiresUploadSlot {
                            guard self.uploadCounter.tryAcquire(limit: self.maxConcurrentUploads) else {
                                Self.sendAndClose(
                                    .error("Muitos uploads simultâneos. Tente novamente.", statusCode: 503),
                                    on: connection,
                                    lifecycle: lifecycle
                                )
                                return
                            }
                            lifecycle.markUploadSlotAcquired()
                        }

                        let bodyStart = headerBuffer.index(headerBuffer.startIndex, offsetBy: head.bodyStartOffset)
                        let initialBodySlice = headerBuffer[bodyStart..<headerBuffer.endIndex]

                        if head.isChunked {
                            var decoder = RemoteChunkedBodyDecoder(
                                maxBodyBytes: maxBodyBytes,
                                maxTrailerBytes: RemoteHTTPParser.maxHeaderBytes
                            )
                            switch decoder.feed(initialBodySlice) {
                            case .complete(let decodedBody):
                                self.dispatchRequest(head: head, body: decodedBody, auth: auth, connection: connection, lifecycle: lifecycle)
                            case .invalid(let statusCode, let message):
                                Self.sendAndClose(.error(message, statusCode: statusCode), on: connection, lifecycle: lifecycle)
                            case .incomplete:
                                if isComplete {
                                    Self.sendAndClose(.error("Requisição HTTP incompleta.", statusCode: 400), on: connection, lifecycle: lifecycle)
                                } else {
                                    state.phase = .readingChunkedBody(head: head, auth: auth, decoder: decoder)
                                    self.receiveLoop(connection: connection, state: state, lifecycle: lifecycle, socketKey: socketKey)
                                }
                            }
                        } else {
                            let expectedLength = head.contentLength ?? 0
                            if expectedLength == 0 {
                                self.dispatchRequest(head: head, body: Data(), auth: auth, connection: connection, lifecycle: lifecycle)
                            } else if initialBodySlice.count >= expectedLength {
                                let end = headerBuffer.index(bodyStart, offsetBy: expectedLength)
                                let body = Data(headerBuffer[bodyStart..<end])
                                self.dispatchRequest(head: head, body: body, auth: auth, connection: connection, lifecycle: lifecycle)
                            } else if isComplete {
                                Self.sendAndClose(.error("Requisição HTTP incompleta.", statusCode: 400), on: connection, lifecycle: lifecycle)
                            } else {
                                var body = Data()
                                body.reserveCapacity(min(expectedLength, 256 * 1024))
                                body.append(initialBodySlice)
                                state.phase = .readingFixedBody(head: head, auth: auth, expectedLength: expectedLength, body: body)
                                self.receiveLoop(connection: connection, state: state, lifecycle: lifecycle, socketKey: socketKey)
                            }
                        }
                    }
                }

            case .readingFixedBody(let head, let auth, let expectedLength, var body):
                if let data, !data.isEmpty {
                    let needed = max(0, expectedLength - body.count)
                    if data.count <= needed {
                        body.append(data)
                    } else {
                        body.append(data.prefix(needed))
                    }
                }

                if body.count >= expectedLength {
                    self.dispatchRequest(head: head, body: body, auth: auth, connection: connection, lifecycle: lifecycle)
                } else if isComplete {
                    Self.sendAndClose(.error("Requisição HTTP incompleta.", statusCode: 400), on: connection, lifecycle: lifecycle)
                } else {
                    state.phase = .readingFixedBody(head: head, auth: auth, expectedLength: expectedLength, body: body)
                    self.receiveLoop(connection: connection, state: state, lifecycle: lifecycle, socketKey: socketKey)
                }

            case .readingChunkedBody(let head, let auth, var decoder):
                let chunkSlice = (data ?? Data())[...]
                switch decoder.feed(chunkSlice) {
                case .complete(let decodedBody):
                    self.dispatchRequest(head: head, body: decodedBody, auth: auth, connection: connection, lifecycle: lifecycle)
                case .invalid(let statusCode, let message):
                    Self.sendAndClose(.error(message, statusCode: statusCode), on: connection, lifecycle: lifecycle)
                case .incomplete:
                    if isComplete {
                        Self.sendAndClose(.error("Requisição HTTP incompleta.", statusCode: 400), on: connection, lifecycle: lifecycle)
                    } else {
                        state.phase = .readingChunkedBody(head: head, auth: auth, decoder: decoder)
                        self.receiveLoop(connection: connection, state: state, lifecycle: lifecycle, socketKey: socketKey)
                    }
                }
            }
        }
    }

    private nonisolated func dispatchRequest(
        head: RemoteHTTPHead,
        body: Data,
        auth: RemoteValidatedAuthContext,
        connection: NWConnection,
        lifecycle: RemoteConnectionLifecycle
    ) {
        lifecycle.cancelReadTimeout()
        let request = RemoteHTTPRequest(
            method: head.method,
            path: head.path,
            queryItems: head.queryItems,
            headers: head.headers,
            body: body
        )
        let requestTask = Task { @MainActor [weak self] in
            let response: RemoteHTTPResponse
            if let self {
                response = await self.route(request, auth: auth)
            } else {
                response = .error("Servidor indisponível.", statusCode: 503)
            }
            guard !Task.isCancelled else { return }
            Self.sendAndClose(response, on: connection, lifecycle: lifecycle)
        }
        lifecycle.setRequestTask(requestTask)
        if Self.isLongPollPath(request.path) {
            Self.watchForClientDisconnect(on: connection, lifecycle: lifecycle)
        }
    }

    /// Observa fechamento antecipado (FIN/RST) do cliente durante long-poll para cancelar waiters órfãos imediatamente.
    private nonisolated static func watchForClientDisconnect(
        on connection: NWConnection,
        lifecycle: RemoteConnectionLifecycle
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, isComplete, error in
            guard !lifecycle.hasResponded else { return }
            if error != nil || isComplete {
                lifecycle.cancelRequestIfUnresponded()
                lifecycle.releaseSlotIfNeeded()
                connection.cancel()
            } else {
                watchForClientDisconnect(on: connection, lifecycle: lifecycle)
            }
        }
    }

    private nonisolated static func sendAndClose(
        _ response: RemoteHTTPResponse,
        on connection: NWConnection,
        lifecycle: RemoteConnectionLifecycle
    ) {
        guard lifecycle.tryBeginResponse() else { return }
        let payload = response.serialized()
        connection.send(content: payload, completion: .contentProcessed { _ in
            lifecycle.releaseSlotIfNeeded()
            connection.cancel()
        })
    }

    private nonisolated static func socketHostIP(from endpoint: NWEndpoint) -> String {
        if case .hostPort(let host, _) = endpoint {
            switch host {
            case .ipv4(let address):
                let bytes = Array(address.rawValue)
                if bytes.count == 4 {
                    return "\(bytes[0]).\(bytes[1]).\(bytes[2]).\(bytes[3])"
                }
            case .ipv6(let address):
                return address.rawValue.map { String(format: "%02x", $0) }.joined(separator: ":")
            case .name(let name, _):
                return name
            @unknown default:
                break
            }
        }
        return "unknown"
    }

    // MARK: - Roteamento HTTP

    private nonisolated static let allowedMethodsByPath: [String: [String]] = [
        "/v1/ping": ["GET"],
        "/v1/remote/companion/poll": ["GET"],
        "/v1/remote/result": ["GET"],
        "/v1/remote/latest": ["GET"],
        "/v1/remote/preview": ["GET"],
        "/v1/remote/history": ["GET"],
        "/v1/transcribe": ["POST"],
        "/v1/remote/command": ["POST"],
        "/v1/remote/status": ["POST"],
    ]

    private nonisolated static let maxControlBodyBytes = 4 * 1024

    private func route(_ request: RemoteHTTPRequest, auth: RemoteValidatedAuthContext) async -> RemoteHTTPResponse {
        // Revalida revogação caso o dispositivo tenha sido removido entre o fim dos headers e o despacho.
        if let authDeviceID = auth.authenticatedDeviceID, revokedDeviceIDs.contains(authDeviceID) {
            return .error("Dispositivo revogado. Pareie novamente.", statusCode: 401)
        }
        if auth.usedLegacyToken,
           let headerDeviceID = RemoteHeaderSanitizer.sanitize(request.headers["x-device-id"], maxLength: 64),
           revokedDeviceIDs.contains(headerDeviceID) {
            return .error("Dispositivo revogado. Pareie novamente.", statusCode: 401)
        }

        if request.method == "GET", !request.body.isEmpty {
            return .error("Requisições GET não aceitam corpo.", statusCode: 400)
        }

        if (request.path == "/v1/remote/command" || request.path == "/v1/remote/status"),
           request.body.count > Self.maxControlBodyBytes {
            return .error("Corpo da requisição excede o limite de controle.", statusCode: 413)
        }

        let device = extractDevice(from: request, authenticatedDeviceID: auth.authenticatedDeviceID)
        if auth.authenticatedDeviceID != nil || hasExplicitDeviceHeaders(request) || request.path == "/v1/transcribe" {
            touchDevice(device)
        }

        switch (request.method, request.path) {
        case ("GET", "/v1/ping"):
            return await handlePing()

        case ("GET", "/v1/remote/companion/poll"):
            return await handleCompanionPoll(request)

        case ("GET", "/v1/remote/result"):
            return await handleResultPoll(request)

        case ("GET", "/v1/remote/latest"):
            return await handleLatestPoll(request)

        case ("GET", "/v1/remote/preview"):
            return await handlePreviewPoll(request)

        case ("GET", "/v1/remote/history"):
            return handleHistory(request)

        case ("POST", "/v1/transcribe"):
            return await handleTranscribe(request, device: device)

        case ("POST", "/v1/remote/command"):
            return await handleCommand(request)

        case ("POST", "/v1/remote/status"):
            return await handleStatusUpdate(request)

        default:
            return .error("Endpoint não encontrado.", statusCode: 404)
        }
    }

    private func handlePing() async -> RemoteHTTPResponse {
        let status = statusProvider()
        let connected = await broker.isCompanionConnected
        let companionState = await broker.companionState
        let latestSeq = await broker.currentLatestSequence
        isCompanionConnected = connected
        self.companionState = companionState

        return .json(
            RemotePingResponse(
                ok: true,
                app: "zspeak",
                version: status.version,
                modelName: status.modelName,
                modelReady: status.modelReady,
                companionConnected: connected,
                companionState: companionState,
                latestSequence: latestSeq
            )
        )
    }

    private func handleCompanionPoll(_ request: RemoteHTTPRequest) async -> RemoteHTTPResponse {
        let sessionID = request.queryItems["sessionId"] ?? "default"
        let waitSeconds = Double(request.queryItems["wait"] ?? "") ?? 25
        isCompanionConnected = true
        let event = await broker.pollCompanion(sessionID: sessionID, timeoutSeconds: waitSeconds)
        isCompanionConnected = await broker.isCompanionConnected
        companionState = await broker.companionState
        return .json(event)
    }

    private func handleCommand(_ request: RemoteHTTPRequest) async -> RemoteHTTPResponse {
        guard let payload = try? JSONDecoder().decode(RemoteCommandRequest.self, from: request.body) else {
            return .error("JSON de comando inválido.", statusCode: 400)
        }
        let response = await broker.sendCommand(action: payload.action, requestId: payload.requestId)
        isCompanionConnected = await broker.isCompanionConnected
        companionState = await broker.companionState
        return .json(response)
    }

    private func handleStatusUpdate(_ request: RemoteHTTPRequest) async -> RemoteHTTPResponse {
        guard let payload = try? JSONDecoder().decode(RemoteStatusRequest.self, from: request.body) else {
            return .error("JSON de status inválido.", statusCode: 400)
        }
        await broker.updateStatus(
            requestId: payload.requestId,
            state: payload.state,
            detail: payload.detail
        )
        isCompanionConnected = await broker.isCompanionConnected
        companionState = await broker.companionState
        return .json(RemoteErrorResponse(ok: true, error: ""))
    }

    private func handleResultPoll(_ request: RemoteHTTPRequest) async -> RemoteHTTPResponse {
        guard let requestId = request.queryItems["requestId"], !requestId.isEmpty else {
            return .error("Parâmetro requestId obrigatório.", statusCode: 400)
        }
        let waitSeconds = Double(request.queryItems["wait"] ?? "") ?? 25
        let result = await broker.waitForResult(requestId: requestId, timeoutSeconds: waitSeconds)
        return .json(result)
    }

    private func handleLatestPoll(_ request: RemoteHTTPRequest) async -> RemoteHTTPResponse {
        let afterSeq = Int(request.queryItems["afterSeq"] ?? "") ?? 0
        let waitSeconds = Double(request.queryItems["wait"] ?? "") ?? 20
        let result = await broker.waitForLatest(afterSequence: afterSeq, timeoutSeconds: waitSeconds)
        return .json(result)
    }

    private func handlePreviewPoll(_ request: RemoteHTTPRequest) async -> RemoteHTTPResponse {
        guard let requestId = request.queryItems["requestId"], !requestId.isEmpty else {
            return .error("Parâmetro requestId obrigatório.", statusCode: 400)
        }
        let afterVersion = Int(request.queryItems["afterVersion"] ?? "") ?? 0
        let waitSeconds = Double(request.queryItems["wait"] ?? "") ?? 8
        let preview = await broker.waitForPreview(
            requestId: requestId,
            afterVersion: afterVersion,
            timeoutSeconds: waitSeconds
        )
        return .json(preview)
    }

    private func handleHistory(_ request: RemoteHTTPRequest) -> RemoteHTTPResponse {
        let offset = max(0, Int(request.queryItems["offset"] ?? "") ?? 0)
        let limit = min(max(1, Int(request.queryItems["limit"] ?? "") ?? 20), 100)
        if let historyProvider {
            return .json(historyProvider(offset, limit))
        }
        return .json(
            RemoteHistoryResponse(
                ok: true,
                items: [],
                offset: offset,
                limit: limit,
                total: 0,
                hasMore: false
            )
        )
    }

    private func handleTranscribe(_ request: RemoteHTTPRequest, device: RemoteRequestDevice) async -> RemoteHTTPResponse {
        let requestId = RemoteHeaderSanitizer.sanitize(request.headers["x-request-id"], maxLength: 64)
        let sourceApp = RemoteHeaderSanitizer.sanitize(request.headers["x-source-app"], maxLength: 64) ?? device.name
        let mode = (request.headers["x-mode"] ?? request.queryItems["mode"] ?? "final")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let isPreview = mode == "preview"
        let audioFormatHeader = request.headers["x-audio-format"]?.lowercased()
        let contentType = request.headers["content-type"]

        let samples: [Float]
        do {
            if audioFormatHeader == RemoteAudioFormat.pcm16LE16kMono.rawValue {
                samples = try RemoteAudioDecoder.decodePCM16LE(request.body)
            } else if let ext = RemoteAudioDecoder.extensionForContentType(contentType) {
                samples = try RemoteAudioDecoder.decodeContainer(request.body, fileExtension: ext)
            } else if audioFormatHeader == nil && (contentType == nil || contentType?.contains("octet-stream") == true) {
                // Fallback direto para PCM16 quando enviado como octet-stream
                samples = try RemoteAudioDecoder.decodePCM16LE(request.body)
            } else {
                throw RemoteAudioDecoderError.unsupportedContentType(contentType ?? audioFormatHeader ?? "desconhecido")
            }
        } catch {
            if !isPreview, let requestId, !requestId.isEmpty {
                _ = await broker.publishResult(
                    requestId: requestId,
                    text: "",
                    durationSeconds: 0,
                    processingMs: 0,
                    error: error.localizedDescription
                )
            }
            return .error(error.localizedDescription, statusCode: 400)
        }

        if isPreview {
            do {
                let outcome: RemoteTranscriptionOutcome
                if let previewHandler = transcribePreviewSamples {
                    outcome = try await previewHandler(samples)
                } else {
                    outcome = try await transcribeSamples(samples, sourceApp)
                }
                if let requestId, !requestId.isEmpty {
                    await broker.publishPreview(requestId: requestId, text: outcome.text)
                }
                return .json(
                    RemoteTranscribeResponse(
                        ok: true,
                        requestId: requestId,
                        text: outcome.text,
                        durationSeconds: outcome.durationSeconds,
                        processingMs: outcome.processingMs,
                        sequence: 0
                    )
                )
            } catch {
                return .error(error.localizedDescription, statusCode: 503)
            }
        }

        do {
            let outcome: RemoteTranscriptionOutcome
            if let deviceHandler = transcribeDeviceSamples {
                outcome = try await deviceHandler(samples, sourceApp, device)
            } else {
                outcome = try await transcribeSamples(samples, sourceApp)
            }
            lastRemoteTranscriptionAt = Date()
            lastRemoteProcessingMs = outcome.processingMs
            lastRemoteSourceApp = sourceApp
            recordDeviceTranscription(deviceId: device.id, processingMs: outcome.processingMs)

            let seq = await broker.publishResult(
                requestId: requestId,
                text: outcome.text,
                durationSeconds: outcome.durationSeconds,
                processingMs: outcome.processingMs,
                error: nil
            )
            companionState = await broker.companionState

            return .json(
                RemoteTranscribeResponse(
                    ok: true,
                    requestId: requestId,
                    text: outcome.text,
                    durationSeconds: outcome.durationSeconds,
                    processingMs: outcome.processingMs,
                    sequence: seq
                )
            )
        } catch {
            let message = error.localizedDescription
            if let requestId, !requestId.isEmpty {
                _ = await broker.publishResult(
                    requestId: requestId,
                    text: "",
                    durationSeconds: 0,
                    processingMs: 0,
                    error: message
                )
            }
            return .error(message, statusCode: 503)
        }
    }

    // MARK: - Helpers

    nonisolated private static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
