import Foundation

private struct MacCloudErrorPayload: Codable {
    let error: String?
    let message: String?
    let code: String?
}

protocol MacCloudSyncClientProtocol: Sendable {
    func authConfig(baseURL: String) async throws -> MacCloudAuthConfigResponse
    func register(
        baseURL: String,
        name: String,
        email: String,
        password: String,
        inviteCode: String?
    ) async throws -> MacCloudAuthResponse
    func login(baseURL: String, email: String, password: String) async throws -> MacCloudAuthResponse
    func logout(baseURL: String, token: String) async throws
    func me(baseURL: String, token: String) async throws -> MacCloudMeResponse
    func changePassword(
        baseURL: String,
        token: String,
        currentPassword: String,
        newPassword: String,
        revokeOtherSessions: Bool
    ) async throws
    func listSessions(baseURL: String, token: String) async throws -> [MacCloudSessionInfo]
    func revokeSession(baseURL: String, token: String, sessionId: String) async throws
    func pullSync(
        baseURL: String,
        token: String,
        since: String?,
        cursor: String?,
        limit: Int?
    ) async throws -> MacCloudSyncPullResponse
    func pushSync(baseURL: String, token: String, payload: MacCloudSyncPushRequest) async throws -> MacCloudSyncPushResponse
}

extension MacCloudSyncClientProtocol {
    func authConfig(baseURL: String) async throws -> MacCloudAuthConfigResponse {
        MacCloudAuthConfigResponse(ok: true, registrationMode: "invite_only", passwordPolicy: nil)
    }

    func register(baseURL: String, name: String, email: String, password: String) async throws -> MacCloudAuthResponse {
        try await register(baseURL: baseURL, name: name, email: email, password: password, inviteCode: nil)
    }

    func pullSync(baseURL: String, token: String, since: String?) async throws -> MacCloudSyncPullResponse {
        try await pullSync(baseURL: baseURL, token: token, since: since, cursor: nil, limit: nil)
    }
}

final class MacCloudSyncClient: MacCloudSyncClientProtocol, @unchecked Sendable {
    private let session: URLSession
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let deviceName: String
    private let appVersion: String

    init(
        session: URLSession? = nil,
        deviceName: String? = nil,
        appVersion: String? = nil
    ) {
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
        self.deviceName = deviceName ?? (Host.current().localizedName ?? "Mac")
        self.appVersion = appVersion ?? (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.114")
    }

    func authConfig(baseURL: String) async throws -> MacCloudAuthConfigResponse {
        let request = try makeRequest(baseURL: baseURL, path: "/api/auth/config", method: "GET")
        return try await execute(request, decodeAs: MacCloudAuthConfigResponse.self)
    }

    func register(
        baseURL: String,
        name: String,
        email: String,
        password: String,
        inviteCode: String? = nil
    ) async throws -> MacCloudAuthResponse {
        struct Body: Encodable {
            let name: String
            let email: String
            let password: String
            let inviteCode: String?
            let deviceName: String
            let devicePlatform: String
            let appVersion: String
        }
        let trimmedInvite = inviteCode?.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = try makeJSONRequest(
            baseURL: baseURL,
            path: "/api/auth/register",
            method: "POST",
            body: Body(
                name: name,
                email: email,
                password: password,
                inviteCode: (trimmedInvite?.isEmpty == false) ? trimmedInvite : nil,
                deviceName: deviceName,
                devicePlatform: "macos",
                appVersion: appVersion
            )
        )
        return try await execute(request, decodeAs: MacCloudAuthResponse.self, treat401AsSessionExpired: false)
    }

    func login(baseURL: String, email: String, password: String) async throws -> MacCloudAuthResponse {
        struct Body: Encodable {
            let email: String
            let password: String
            let deviceName: String
            let devicePlatform: String
            let appVersion: String
        }
        let request = try makeJSONRequest(
            baseURL: baseURL,
            path: "/api/auth/login",
            method: "POST",
            body: Body(
                email: email,
                password: password,
                deviceName: deviceName,
                devicePlatform: "macos",
                appVersion: appVersion
            )
        )
        return try await execute(request, decodeAs: MacCloudAuthResponse.self, treat401AsSessionExpired: false)
    }

    func logout(baseURL: String, token: String) async throws {
        let request = try makeRequest(baseURL: baseURL, path: "/api/auth/logout", method: "POST", token: token)
        _ = try await executeRaw(request)
    }

    func me(baseURL: String, token: String) async throws -> MacCloudMeResponse {
        let request = try makeRequest(baseURL: baseURL, path: "/api/auth/me", method: "GET", token: token)
        return try await execute(request, decodeAs: MacCloudMeResponse.self)
    }

    func changePassword(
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
        // Em change-password: 400/422 indicam senha atual inválida ou nova senha fraca (NÃO derrubam sessão);
        // 401 indica sessão expirada/inválida.
        _ = try await executeRaw(request, isChangePasswordEndpoint: true)
    }

    func listSessions(baseURL: String, token: String) async throws -> [MacCloudSessionInfo] {
        let request = try makeRequest(baseURL: baseURL, path: "/api/auth/sessions", method: "GET", token: token)
        let res = try await execute(request, decodeAs: MacCloudSessionsResponse.self)
        return res.sessions
    }

    func revokeSession(baseURL: String, token: String, sessionId: String) async throws {
        let encodedSessionID = try Self.validatedSessionIDPathComponent(sessionId)
        let request = try makeRequest(
            baseURL: baseURL,
            path: "/api/auth/sessions/\(encodedSessionID)",
            percentEncodedPath: "/api/auth/sessions/\(encodedSessionID)",
            method: "DELETE",
            token: token
        )
        _ = try await executeRaw(request)
    }

    func pullSync(
        baseURL: String,
        token: String,
        since: String?,
        cursor: String? = nil,
        limit: Int? = nil
    ) async throws -> MacCloudSyncPullResponse {
        var query: [URLQueryItem] = []
        let cleanCursor = cursor?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSince = since?.trimmingCharacters(in: .whitespacesAndNewlines)

        if let cleanCursor, !cleanCursor.isEmpty {
            query.append(URLQueryItem(name: "cursor", value: cleanCursor))
            // Retrocompatibilidade com servidores antigos que leem apenas `since` quando o cursor ainda é ISO-8601.
            if !cleanCursor.hasPrefix("v1.") {
                query.append(URLQueryItem(name: "since", value: cleanCursor))
            }
        } else if let cleanSince, !cleanSince.isEmpty {
            query.append(URLQueryItem(name: "since", value: cleanSince))
        }

        if let limit, limit > 0 {
            query.append(URLQueryItem(name: "limit", value: String(min(limit, 500))))
        }

        let request = try makeRequest(baseURL: baseURL, path: "/api/sync", queryItems: query, method: "GET", token: token)
        return try await execute(request, decodeAs: MacCloudSyncPullResponse.self)
    }

    func pushSync(baseURL: String, token: String, payload: MacCloudSyncPushRequest) async throws -> MacCloudSyncPushResponse {
        let request = try makeJSONRequest(baseURL: baseURL, path: "/api/sync/push", method: "POST", token: token, body: payload)
        return try await execute(request, decodeAs: MacCloudSyncPushResponse.self)
    }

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

    static func isAllowedBaseURL(_ raw: String) -> Bool {
        (try? validatedBaseURLComponents(raw)) != nil
    }

    static func validatedBaseURLComponents(_ raw: String) throws -> URLComponents {
        let normalized = MacCloudAccountStore.normalizeBaseURL(raw)
        guard !normalized.isEmpty,
              let components = URLComponents(string: normalized),
              let scheme = components.scheme?.lowercased(),
              let rawHost = components.host?.lowercased(),
              !rawHost.isEmpty
        else {
            throw MacCloudAPIError.invalidURL
        }

        let host = rawHost
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))

        if scheme == "https" {
            return components
        }

        if scheme == "http" && (host == "localhost" || host == "127.0.0.1" || host == "::1") {
            return components
        }

        throw MacCloudAPIError.invalidURL
    }

    static func validatedSessionIDPathComponent(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("?"),
              !trimmed.contains("#"),
              !trimmed.contains("%")
        else {
            throw MacCloudAPIError.invalidURL
        }

        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        guard trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }),
              let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: allowed),
              !encoded.isEmpty
        else {
            throw MacCloudAPIError.invalidURL
        }
        return encoded
    }

    private func makeRequest(
        baseURL: String,
        path: String,
        percentEncodedPath: String? = nil,
        queryItems: [URLQueryItem] = [],
        method: String,
        token: String? = nil
    ) throws -> URLRequest {
        var components = try Self.validatedBaseURLComponents(baseURL)
        if let percentEncodedPath {
            components.percentEncodedPath = percentEncodedPath
        } else {
            components.path = path
        }
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let url = components.url else {
            throw MacCloudAPIError.invalidURL
        }

        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = method
        if let token, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func execute<T: Decodable>(
        _ request: URLRequest,
        decodeAs type: T.Type,
        treat401AsSessionExpired: Bool = true
    ) async throws -> T {
        let data = try await executeRaw(request, treat401AsSessionExpired: treat401AsSessionExpired)
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw MacCloudAPIError.serverError("Resposta inválida do servidor na nuvem.")
        }
    }

    private func executeRaw(
        _ request: URLRequest,
        treat401AsSessionExpired: Bool = true,
        isChangePasswordEndpoint: Bool = false
    ) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as CancellationError {
            throw error
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch {
            throw MacCloudAPIError.networkError(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw MacCloudAPIError.networkError("Resposta HTTP ausente.")
        }

        let payload = try? decoder.decode(MacCloudErrorPayload.self, from: data)
        let payloadMessage = [payload?.message, payload?.error]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty })
        let payloadCode = payload?.code?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()

        if http.statusCode == 401 {
            if !treat401AsSessionExpired {
                throw MacCloudAPIError.invalidCredentials(payloadMessage ?? "E-mail ou senha inválidos.")
            }
            if isChangePasswordEndpoint && payloadCode == "INVALID_CURRENT_PASSWORD" {
                throw MacCloudAPIError.invalidCredentials(payloadMessage ?? "Senha atual incorreta.")
            }
            throw MacCloudAPIError.unauthenticated
        }

        if isChangePasswordEndpoint && (http.statusCode == 400 || http.statusCode == 422) {
            if http.statusCode == 400 || payloadCode == "INVALID_CURRENT_PASSWORD" {
                throw MacCloudAPIError.invalidCredentials(payloadMessage ?? "Senha atual incorreta.")
            }
            throw MacCloudAPIError.serverError(payloadMessage ?? "Nova senha inválida.")
        }

        if http.statusCode == 403 {
            if payloadCode == "REGISTRATION_CLOSED" {
                throw MacCloudAPIError.registrationClosed(payloadMessage ?? "Novos cadastros estão desativados neste servidor.")
            }
            if payloadCode == "INVALID_INVITE_CODE" {
                throw MacCloudAPIError.invalidInviteCode(payloadMessage ?? "Código de convite inválido ou ausente.")
            }
        }

        if http.statusCode == 429 {
            let retryAfter = http.value(forHTTPHeaderField: "Retry-After")
                .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            throw MacCloudAPIError.rateLimited(retryAfter)
        }

        if http.statusCode == 408 || (500...599).contains(http.statusCode) {
            throw MacCloudAPIError.transientServerError(payloadMessage ?? "Servidor indisponível (HTTP \(http.statusCode)).")
        }

        guard (200..<300).contains(http.statusCode) else {
            throw MacCloudAPIError.serverError(payloadMessage ?? "Erro HTTP \(http.statusCode)")
        }
        return data
    }
}
