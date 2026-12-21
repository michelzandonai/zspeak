import Foundation

public struct CloudAuthResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let token: String
    public let expiresAt: String
    public let user: CloudUserProfile
    public let session: CloudSessionInfo?
}

public struct CloudMeResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let user: CloudUserProfile
    public let session: CloudSessionInfo?
}

public struct CloudSessionsResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let currentSessionId: String?
    public let sessions: [CloudSessionInfo]
}

public struct CloudSyncPullResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let serverTime: String
    public let nextCursor: String?
    public let hasMore: Bool?
    public let vocabulary: [CloudVocabularyDTO]
    public let transcriptions: [CloudTranscriptionDTO]
    public let correctionPrompts: [CloudPromptDTO]
    public let preferences: CloudPreferencesDTO?

    public init(
        ok: Bool,
        serverTime: String,
        nextCursor: String? = nil,
        hasMore: Bool? = nil,
        vocabulary: [CloudVocabularyDTO],
        transcriptions: [CloudTranscriptionDTO],
        correctionPrompts: [CloudPromptDTO],
        preferences: CloudPreferencesDTO?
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

public struct CloudSyncPushRequest: Codable, Sendable, Equatable {
    public let vocabulary: [CloudVocabularyDTO]
    public let transcriptions: [CloudTranscriptionDTO]
    public let correctionPrompts: [CloudPromptDTO]
    public let preferences: CloudPreferencesDTO?

    public init(
        vocabulary: [CloudVocabularyDTO] = [],
        transcriptions: [CloudTranscriptionDTO] = [],
        correctionPrompts: [CloudPromptDTO] = [],
        preferences: CloudPreferencesDTO? = nil
    ) {
        self.vocabulary = vocabulary
        self.transcriptions = transcriptions
        self.correctionPrompts = correctionPrompts
        self.preferences = preferences
    }
}

extension CloudSyncPushRequest {
    public static let defaultMaxBatchBytes = 3 * 1_024 * 1_024
    public static let defaultMaxTotalItems = 5_000
    public static let defaultMaxVocabularyItems = 3_000
    public static let defaultMaxTranscriptionItems = 3_000
    public static let defaultMaxPromptItems = 500

    /// O tamanho é medido como JSON em UTF-8 e também respeita os limites de contagem do servidor.
    func batches(
        maxBytes: Int = defaultMaxBatchBytes,
        maxTotalItems: Int = defaultMaxTotalItems,
        maxVocabularyItems: Int = defaultMaxVocabularyItems,
        maxTranscriptionItems: Int = defaultMaxTranscriptionItems,
        maxPromptItems: Int = defaultMaxPromptItems
    ) throws -> [Self] {
        let encoder = JSONEncoder()
        var result: [Self] = []
        var terms: [CloudVocabularyDTO] = []
        var texts: [CloudTranscriptionDTO] = []
        var prompts: [CloudPromptDTO] = []
        var prefs = preferences
        let emptySize = try encoder.encode(Self()).count
        var size = try encoder.encode(Self(preferences: prefs)).count
        func flush() {
            result.append(Self(vocabulary: terms, transcriptions: texts, correctionPrompts: prompts, preferences: prefs))
            terms = []
            texts = []
            prompts = []
            prefs = nil
            size = emptySize
        }
        func ensureCountCapacity(bucketCount: Int, bucketLimit: Int) {
            let totalCount = terms.count + texts.count + prompts.count
            if totalCount >= maxTotalItems || bucketCount >= bucketLimit {
                if totalCount > 0 || prefs != nil {
                    flush()
                }
            }
        }
        func reserve(_ bytes: Int, comma: Bool) throws {
            if size + bytes + (comma ? 1 : 0) > maxBytes {
                if size > emptySize { flush() }
                guard size + bytes <= maxBytes else {
                    throw CloudAPIError.serverError("Um item excede o limite de sincronização e foi mantido no aparelho.")
                }
            } else if comma { size += 1 }
            size += bytes
        }
        guard size <= maxBytes else { throw CloudAPIError.serverError("Preferências acima do limite de envio.") }
        for term in vocabulary {
            ensureCountCapacity(bucketCount: terms.count, bucketLimit: maxVocabularyItems)
            try reserve(encoder.encode(term).count, comma: !terms.isEmpty)
            terms.append(term)
        }
        for text in transcriptions {
            ensureCountCapacity(bucketCount: texts.count, bucketLimit: maxTranscriptionItems)
            try reserve(encoder.encode(text).count, comma: !texts.isEmpty)
            texts.append(text)
        }
        for prompt in correctionPrompts {
            ensureCountCapacity(bucketCount: prompts.count, bucketLimit: maxPromptItems)
            try reserve(encoder.encode(prompt).count, comma: !prompts.isEmpty)
            prompts.append(prompt)
        }
        if size > emptySize { flush() }
        return result
    }
}

public struct CloudSyncPushApplied: Codable, Sendable, Equatable {
    public let vocabulary: Int
    public let transcriptions: Int
    public let correctionPrompts: Int
    public let preferences: Bool
    public let skippedCrossTenant: Int?
}

public struct CloudSyncPushResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let serverTime: String
    public let applied: CloudSyncPushApplied
    public let rekeyedVocabularyIds: [String: String]?
}

private struct CloudErrorPayload: Codable {
    let error: String?
    let message: String?
    let code: String?
    let fields: [String: String]?
}

public enum CloudAPIError: LocalizedError, Equatable {
    case unauthenticated
    case invalidCurrentPassword(String)
    case registrationClosed(String)
    case invalidURL
    case rateLimited(Int?)
    case serverError(String)
    case networkError(String)

    public var errorDescription: String? {
        switch self {
        case .unauthenticated:
            return "Sessão expirada ou inválida. Entre novamente na sua conta (seus dados locais permanecem salvos)."
        case .invalidCurrentPassword(let message):
            return message
        case .registrationClosed(let message):
            return message
        case .invalidURL:
            return "URL do servidor na nuvem inválida."
        case .rateLimited(let seconds):
            if let seconds {
                return "Muitas tentativas. Aguarde \(seconds)s."
            }
            return "Muitas tentativas. Aguarde antes de tentar novamente."
        case .serverError(let message):
            return message
        case .networkError(let message):
            return "Sem conexão com a nuvem: \(message)"
        }
    }
}

public protocol CloudSyncClientProtocol: Sendable {
    func register(
        baseURL: String,
        name: String,
        email: String,
        password: String,
        inviteCode: String?,
        deviceName: String,
        appVersion: String
    ) async throws -> CloudAuthResponse

    func login(
        baseURL: String,
        email: String,
        password: String,
        deviceName: String,
        appVersion: String
    ) async throws -> CloudAuthResponse

    func logout(baseURL: String, token: String) async throws
    func me(baseURL: String, token: String) async throws -> CloudMeResponse
    func changePassword(
        baseURL: String,
        token: String,
        currentPassword: String,
        newPassword: String,
        revokeOtherSessions: Bool
    ) async throws
    func listSessions(baseURL: String, token: String) async throws -> [CloudSessionInfo]
    func revokeSession(baseURL: String, token: String, sessionId: String) async throws
    func pullSync(
        baseURL: String,
        token: String,
        since: String?,
        cursor: String?,
        limit: Int?
    ) async throws -> CloudSyncPullResponse
    func pushSync(baseURL: String, token: String, payload: CloudSyncPushRequest) async throws -> CloudSyncPushResponse
    func fetchLatestOTA(baseURL: String, token: String) async throws -> RemoteOTAReleaseInfo?
}

public extension CloudSyncClientProtocol {
    func register(
        baseURL: String,
        name: String,
        email: String,
        password: String,
        deviceName: String,
        appVersion: String
    ) async throws -> CloudAuthResponse {
        try await register(
            baseURL: baseURL,
            name: name,
            email: email,
            password: password,
            inviteCode: nil,
            deviceName: deviceName,
            appVersion: appVersion
        )
    }

    func pullSync(baseURL: String, token: String, since: String?) async throws -> CloudSyncPullResponse {
        try await pullSync(baseURL: baseURL, token: token, since: since, cursor: nil, limit: nil)
    }
}

public final class CloudSyncClient: CloudSyncClientProtocol, @unchecked Sendable {
    private let session: URLSession
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.default
            config.urlCache = nil
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 45
            config.waitsForConnectivity = false
            self.session = URLSession(configuration: config)
        }
    }

    public func register(
        baseURL: String,
        name: String,
        email: String,
        password: String,
        inviteCode: String? = nil,
        deviceName: String,
        appVersion: String
    ) async throws -> CloudAuthResponse {
        struct Body: Encodable {
            let name: String
            let email: String
            let password: String
            let inviteCode: String?
            let deviceName: String
            let devicePlatform: String
            let appVersion: String
        }
        let cleanInvite = inviteCode?.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = Body(
            name: name,
            email: email,
            password: password,
            inviteCode: cleanInvite?.isEmpty == false ? cleanInvite : nil,
            deviceName: deviceName,
            devicePlatform: "ios",
            appVersion: appVersion
        )
        let request = try makeJSONRequest(baseURL: baseURL, path: "/api/auth/register", method: "POST", body: body)
        return try await execute(request, decodeAs: CloudAuthResponse.self, endpoint: .register)
    }

    public func login(
        baseURL: String,
        email: String,
        password: String,
        deviceName: String,
        appVersion: String
    ) async throws -> CloudAuthResponse {
        struct Body: Encodable {
            let email: String
            let password: String
            let deviceName: String
            let devicePlatform: String
            let appVersion: String
        }
        let body = Body(
            email: email,
            password: password,
            deviceName: deviceName,
            devicePlatform: "ios",
            appVersion: appVersion
        )
        let request = try makeJSONRequest(baseURL: baseURL, path: "/api/auth/login", method: "POST", body: body)
        return try await execute(request, decodeAs: CloudAuthResponse.self, endpoint: .login)
    }

    public func logout(baseURL: String, token: String) async throws {
        let request = try makeRequest(baseURL: baseURL, path: "/api/auth/logout", method: "POST", token: token)
        _ = try await executeRaw(request)
    }

    public func me(baseURL: String, token: String) async throws -> CloudMeResponse {
        let request = try makeRequest(baseURL: baseURL, path: "/api/auth/me", method: "GET", token: token)
        return try await execute(request, decodeAs: CloudMeResponse.self)
    }

    public func changePassword(
        baseURL: String,
        token: String,
        currentPassword: String,
        newPassword: String,
        revokeOtherSessions: Bool
    ) async throws {
        struct Body: Encodable {
            let currentPassword: String
            let newPassword: String
            let revokeOtherSessions: Bool
        }
        let request = try makeJSONRequest(
            baseURL: baseURL,
            path: "/api/auth/change-password",
            method: "POST",
            token: token,
            body: Body(
                currentPassword: currentPassword,
                newPassword: newPassword,
                revokeOtherSessions: revokeOtherSessions
            )
        )
        _ = try await executeRaw(request, endpoint: .changePassword)
    }

    public func listSessions(baseURL: String, token: String) async throws -> [CloudSessionInfo] {
        let request = try makeRequest(baseURL: baseURL, path: "/api/auth/sessions", method: "GET", token: token)
        let res = try await execute(request, decodeAs: CloudSessionsResponse.self)
        return res.sessions
    }

    public func revokeSession(baseURL: String, token: String, sessionId: String) async throws {
        let request = try makeRequest(
            baseURL: baseURL,
            path: "/api/auth/sessions/\(sessionId)",
            method: "DELETE",
            token: token
        )
        _ = try await executeRaw(request)
    }

    public func pullSync(
        baseURL: String,
        token: String,
        since: String? = nil,
        cursor: String? = nil,
        limit: Int? = nil
    ) async throws -> CloudSyncPullResponse {
        var query: [URLQueryItem] = []
        if let cursor, !cursor.isEmpty {
            query.append(URLQueryItem(name: "cursor", value: cursor))
        } else if let since, !since.isEmpty {
            query.append(URLQueryItem(name: "since", value: since))
        }
        if let limit {
            let clamped = max(1, min(500, limit))
            query.append(URLQueryItem(name: "limit", value: String(clamped)))
        }
        let request = try makeRequest(baseURL: baseURL, path: "/api/sync", queryItems: query, method: "GET", token: token)
        return try await execute(request, decodeAs: CloudSyncPullResponse.self)
    }

    public func pushSync(baseURL: String, token: String, payload: CloudSyncPushRequest) async throws -> CloudSyncPushResponse {
        let request = try makeJSONRequest(baseURL: baseURL, path: "/api/sync/push", method: "POST", token: token, body: payload)
        return try await execute(request, decodeAs: CloudSyncPushResponse.self)
    }

    public func fetchLatestOTA(baseURL: String, token: String) async throws -> RemoteOTAReleaseInfo? {
        let request = try makeRequest(baseURL: baseURL, path: "/api/ota/latest", method: "GET", token: token)
        let (http, data) = try await performHTTP(request)
        if http.statusCode == 404 || http.statusCode == 405 {
            return nil
        }
        try validateHTTPStatus(http, data: data)
        return try? decoder.decode(RemoteOTAReleaseInfo.self, from: data)
    }

    // MARK: - HTTP Helpers

    private func makeJSONRequest<T: Encodable>(
        baseURL: String,
        path: String,
        method: String,
        token: String? = nil,
        body: T
    ) throws -> URLRequest {
        var request = try makeRequest(baseURL: baseURL, path: path, method: method, token: token)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try encoder.encode(body)
        return request
    }

    private func makeRequest(
        baseURL: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        method: String,
        token: String? = nil
    ) throws -> URLRequest {
        guard var components = URLComponents(string: PairingConfig.normalizeBaseURL(baseURL)) else {
            throw CloudAPIError.invalidURL
        }
        components.path = path
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let url = components.url else {
            throw CloudAPIError.invalidURL
        }

        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = method
        if let token, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private enum RequestEndpoint {
        case standard
        case login
        case register
        case changePassword
    }

    private func execute<T: Decodable>(
        _ request: URLRequest,
        decodeAs type: T.Type,
        endpoint: RequestEndpoint = .standard
    ) async throws -> T {
        let data = try await executeRaw(request, endpoint: endpoint)
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw CloudAPIError.serverError("Resposta inválida do servidor na nuvem.")
        }
    }

    private func executeRaw(_ request: URLRequest, endpoint: RequestEndpoint = .standard) async throws -> Data {
        let (http, data) = try await performHTTP(request)
        try validateHTTPStatus(http, data: data, endpoint: endpoint)
        return data
    }

    private func performHTTP(_ request: URLRequest) async throws -> (HTTPURLResponse, Data) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as CancellationError {
            throw error
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch {
            throw CloudAPIError.networkError(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw CloudAPIError.networkError("Resposta HTTP ausente.")
        }
        return (http, data)
    }

    private func validateHTTPStatus(
        _ http: HTTPURLResponse,
        data: Data,
        endpoint: RequestEndpoint = .standard
    ) throws {
        if (200..<300).contains(http.statusCode) {
            return
        }
        let payload = try? decoder.decode(CloudErrorPayload.self, from: data)
        let firstFieldError = payload?.fields?.values.first(where: { !$0.isEmpty })
        let serverMessage = firstFieldError ?? payload?.message ?? payload?.error

        if http.statusCode == 429 {
            let retryAfter = http.value(forHTTPHeaderField: "Retry-After")
                .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            throw CloudAPIError.rateLimited(retryAfter)
        }

        if endpoint == .changePassword,
           http.statusCode == 400 || http.statusCode == 422 || payload?.code == "INVALID_CURRENT_PASSWORD" {
            throw CloudAPIError.invalidCurrentPassword(serverMessage ?? "Senha atual incorreta.")
        }

        if endpoint == .register, http.statusCode == 403 {
            let friendly: String
            switch payload?.code {
            case "INVALID_INVITE_CODE":
                friendly = "Código de convite inválido ou ausente."
            case "REGISTRATION_CLOSED":
                friendly = "Cadastro fechado no servidor. Solicite um código de convite."
            default:
                friendly = serverMessage ?? "Cadastro não autorizado."
            }
            throw CloudAPIError.registrationClosed(friendly)
        }

        if endpoint == .login, http.statusCode == 401 {
            throw CloudAPIError.serverError(serverMessage ?? "E-mail ou senha inválidos.")
        }

        if http.statusCode == 401 {
            throw CloudAPIError.unauthenticated
        }

        throw CloudAPIError.serverError(serverMessage ?? "Erro HTTP \(http.statusCode)")
    }
}
