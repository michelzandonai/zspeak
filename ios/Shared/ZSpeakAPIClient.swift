import Foundation

// MARK: - DTOs

public struct RemotePingResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let app: String
    public let version: String
    public let modelName: String
    public let modelReady: Bool
    public let companionConnected: Bool
    public let companionState: String
    public let latestSequence: Int
}

public struct RemoteCommandRequest: Codable, Sendable, Equatable {
    public let action: String
    public let requestId: String
}

public struct RemoteCommandResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let state: String
    public let reason: String?
    public let requestId: String
}

public struct RemoteCompanionEvent: Codable, Sendable, Equatable {
    public let type: String
    public let requestId: String?
}

public struct RemoteTranscribeResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let requestId: String?
    public let text: String
    public let durationSeconds: Double
    public let processingMs: Int
    public let sequence: Int
}

public struct RemoteResultResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let ready: Bool
    public let requestId: String?
    public let text: String?
    public let durationSeconds: Double?
    public let processingMs: Int?
    public let sequence: Int
    public let error: String?
}

public struct RemoteStatusRequest: Codable, Sendable, Equatable {
    public let requestId: String?
    public let state: String
    public let detail: String?
}

public struct RemotePreviewResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let requestId: String
    public let text: String
    public let version: Int
    public let finished: Bool
}

public struct RemoteHistoryItem: Codable, Sendable, Equatable {
    public let id: String
    public let text: String
    public let timestampEpochSeconds: Double
    public let durationSeconds: Double
    public let processingMs: Int?
    public let sourceApp: String?
    public let origin: String

    public init(
        id: String,
        text: String,
        timestampEpochSeconds: Double,
        durationSeconds: Double,
        processingMs: Int? = nil,
        sourceApp: String? = nil,
        origin: String = "mobile"
    ) {
        self.id = id
        self.text = text
        self.timestampEpochSeconds = timestampEpochSeconds
        self.durationSeconds = durationSeconds
        self.processingMs = processingMs
        self.sourceApp = sourceApp
        self.origin = origin
    }
}

public struct RemoteHistoryResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let items: [RemoteHistoryItem]
    public let offset: Int
    public let limit: Int
    public let total: Int
    public let hasMore: Bool

    public init(
        ok: Bool,
        items: [RemoteHistoryItem],
        offset: Int,
        limit: Int,
        total: Int,
        hasMore: Bool
    ) {
        self.ok = ok
        self.items = items
        self.offset = offset
        self.limit = limit
        self.total = total
        self.hasMore = hasMore
    }
}

public struct RemoteOTAIOSInfo: Codable, Sendable, Equatable {
    public let version: String
    public let build: Int
    public let manifestUrl: String
    public let installUrl: String
    public let pageUrl: String
}

public struct RemoteOTAAndroidInfo: Codable, Sendable, Equatable {
    public let version: String
    public let versionCode: Int
    public let apkUrl: String
    public let sha256: String
}

public struct RemoteOTAReleaseInfo: Codable, Sendable, Equatable {
    public let ok: Bool
    public let version: String
    public let build: Int
    public let publishedAt: String?
    public let notes: String?
    public let ios: RemoteOTAIOSInfo?
    public let android: RemoteOTAAndroidInfo?
}

public enum AppVersionComparator {
    /// Compara versões semânticas segmentadas por ponto e desempata pelo número de build.
    public static func isNewer(
        remoteVersion: String,
        remoteBuild: Int,
        thanVersion currentVersion: String,
        currentBuild: Int
    ) -> Bool {
        let remoteParts = parseSegments(remoteVersion)
        let currentParts = parseSegments(currentVersion)
        let count = max(remoteParts.count, currentParts.count)
        for index in 0..<count {
            let r = index < remoteParts.count ? remoteParts[index] : 0
            let c = index < currentParts.count ? currentParts[index] : 0
            if r != c {
                return r > c
            }
        }
        return remoteBuild > currentBuild
    }

    private static func parseSegments(_ raw: String) -> [Int] {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("v") {
            trimmed.removeFirst()
        }
        return trimmed.split(separator: ".").map { part in
            let digits = part.prefix { $0.isNumber }
            return Int(digits) ?? 0
        }
    }
}

private struct RemoteAPIErrorPayload: Codable {
    let ok: Bool?
    let error: String?
}

// MARK: - Erros

public enum ZSpeakAPIError: LocalizedError, Equatable {
    case unpaired
    case invalidURL
    case unauthorized
    case rateLimited(Int?)
    case serverError(String)
    case networkError(String)

    public var errorDescription: String? {
        switch self {
        case .unpaired:
            return "iPhone não pareado com o Mac."
        case .invalidURL:
            return "Endereço do servidor inválido."
        case .unauthorized:
            return "Token inválido. Refaça o pareamento no Mac."
        case .rateLimited(let retryAfter):
            if let retryAfter {
                return "Muitas tentativas inválidas. Aguarde \(retryAfter)s."
            }
            return "Muitas tentativas inválidas. Aguarde antes de tentar novamente."
        case .serverError(let message):
            return message
        case .networkError(let message):
            return "Sem conexão com o Mac: \(message)"
        }
    }
}

// MARK: - Protocolo para injeção e testes

public protocol ZSpeakRemoteClientProtocol: Sendable {
    func ping(config: PairingConfig) async throws -> RemotePingResponse
    func sendCommand(config: PairingConfig, action: String, requestId: String) async throws -> RemoteCommandResponse
    func transcribePCM16(
        config: PairingConfig,
        pcmData: Data,
        requestId: String?,
        sourceApp: String,
        mode: String
    ) async throws -> RemoteTranscribeResponse
    func transcribeAudio(
        config: PairingConfig,
        audioData: Data,
        contentType: String,
        audioFormatHeader: String?,
        requestId: String?,
        sourceApp: String,
        mode: String
    ) async throws -> RemoteTranscribeResponse
    func waitForResult(config: PairingConfig, requestId: String, waitSeconds: Int) async throws -> RemoteResultResponse
    func waitForLatest(config: PairingConfig, afterSequence: Int, waitSeconds: Int) async throws -> RemoteResultResponse
    func waitForPreview(config: PairingConfig, requestId: String, afterVersion: Int, waitSeconds: Int) async throws -> RemotePreviewResponse
    func fetchHistory(config: PairingConfig, offset: Int, limit: Int) async throws -> RemoteHistoryResponse?
}

public extension ZSpeakRemoteClientProtocol {
    func fetchHistory(config: PairingConfig, offset: Int, limit: Int) async throws -> RemoteHistoryResponse? {
        nil
    }

    func transcribeAudio(
        config: PairingConfig,
        audioData: Data,
        contentType: String,
        audioFormatHeader: String?,
        requestId: String?,
        sourceApp: String,
        mode: String
    ) async throws -> RemoteTranscribeResponse {
        try await transcribePCM16(
            config: config,
            pcmData: audioData,
            requestId: requestId,
            sourceApp: sourceApp,
            mode: mode
        )
    }
}

// MARK: - Cliente HTTP/Long-Poll

public final class ZSpeakAPIClient: ZSpeakRemoteClientProtocol, @unchecked Sendable {
    private let session: URLSession
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.default
            config.urlCache = nil
            config.httpMaximumConnectionsPerHost = 6
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.timeoutIntervalForRequest = 45
            config.timeoutIntervalForResource = 60
            config.waitsForConnectivity = false
            self.session = URLSession(configuration: config)
        }
    }

    public func ping(config: PairingConfig) async throws -> RemotePingResponse {
        let request = try makeRequest(config: config, path: "/v1/ping", method: "GET", timeout: 10)
        return try await execute(request, decodeAs: RemotePingResponse.self)
    }

    public func fetchLatestOTA(config: PairingConfig) async throws -> RemoteOTAReleaseInfo? {
        let request = try makeRequest(config: config, path: "/v1/ota/latest", method: "GET", timeout: 8)
        let (http, data) = try await performHTTP(request)
        if http.statusCode == 404 || http.statusCode == 405 {
            return nil
        }
        try validateHTTPStatus(http, data: data)
        do {
            return try decoder.decode(RemoteOTAReleaseInfo.self, from: data)
        } catch {
            throw ZSpeakAPIError.serverError("Resposta inválida de atualização.")
        }
    }

    public func fetchHistory(config: PairingConfig, offset: Int, limit: Int) async throws -> RemoteHistoryResponse? {
        let query = [
            URLQueryItem(name: "offset", value: String(max(0, offset))),
            URLQueryItem(name: "limit", value: String(max(1, limit))),
        ]
        let request = try makeRequest(
            config: config,
            path: "/v1/remote/history",
            queryItems: query,
            method: "GET",
            timeout: 8
        )
        let (http, data) = try await performHTTP(request)
        if http.statusCode == 404 || http.statusCode == 405 {
            return nil
        }
        try validateHTTPStatus(http, data: data)
        do {
            return try decoder.decode(RemoteHistoryResponse.self, from: data)
        } catch {
            throw ZSpeakAPIError.serverError("Resposta inválida de histórico.")
        }
    }

    public func pollCompanion(
        config: PairingConfig,
        sessionID: String,
        waitSeconds: Int = 25
    ) async throws -> RemoteCompanionEvent {
        let query = [
            URLQueryItem(name: "sessionId", value: sessionID),
            URLQueryItem(name: "wait", value: String(waitSeconds)),
        ]
        let request = try makeRequest(
            config: config,
            path: "/v1/remote/companion/poll",
            queryItems: query,
            method: "GET",
            timeout: TimeInterval(waitSeconds + 6)
        )
        return try await execute(request, decodeAs: RemoteCompanionEvent.self)
    }

    public func sendCommand(
        config: PairingConfig,
        action: String,
        requestId: String
    ) async throws -> RemoteCommandResponse {
        var request = try makeRequest(config: config, path: "/v1/remote/command", method: "POST", timeout: 10)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try encoder.encode(RemoteCommandRequest(action: action, requestId: requestId))
        return try await execute(request, decodeAs: RemoteCommandResponse.self)
    }

    public func transcribePCM16(
        config: PairingConfig,
        pcmData: Data,
        requestId: String?,
        sourceApp: String = "iPhone",
        mode: String = "final"
    ) async throws -> RemoteTranscribeResponse {
        try await transcribeAudio(
            config: config,
            audioData: pcmData,
            contentType: "application/octet-stream",
            audioFormatHeader: "pcm16le-16000-mono",
            requestId: requestId,
            sourceApp: sourceApp,
            mode: mode
        )
    }

    public func transcribeAudio(
        config: PairingConfig,
        audioData: Data,
        contentType: String,
        audioFormatHeader: String? = nil,
        requestId: String?,
        sourceApp: String = "iPhone",
        mode: String = "final"
    ) async throws -> RemoteTranscribeResponse {
        let isPreview = mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "preview"
        var request = try makeRequest(
            config: config,
            path: "/v1/transcribe",
            method: "POST",
            timeout: isPreview ? 10 : 45
        )
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        if let audioFormatHeader, !audioFormatHeader.isEmpty {
            request.setValue(audioFormatHeader, forHTTPHeaderField: "X-Audio-Format")
        }
        request.setValue(sourceApp, forHTTPHeaderField: "X-Source-App")
        request.setValue(isPreview ? "preview" : "final", forHTTPHeaderField: "X-Mode")
        if let requestId, !requestId.isEmpty {
            request.setValue(requestId, forHTTPHeaderField: "X-Request-Id")
        }
        request.httpBody = audioData
        return try await execute(request, decodeAs: RemoteTranscribeResponse.self)
    }

    public func waitForPreview(
        config: PairingConfig,
        requestId: String,
        afterVersion: Int = 0,
        waitSeconds: Int = 5
    ) async throws -> RemotePreviewResponse {
        let query = [
            URLQueryItem(name: "requestId", value: requestId),
            URLQueryItem(name: "afterVersion", value: String(afterVersion)),
            URLQueryItem(name: "wait", value: String(waitSeconds)),
        ]
        let request = try makeRequest(
            config: config,
            path: "/v1/remote/preview",
            queryItems: query,
            method: "GET",
            timeout: TimeInterval(waitSeconds + 6)
        )
        return try await execute(request, decodeAs: RemotePreviewResponse.self)
    }

    public func waitForResult(
        config: PairingConfig,
        requestId: String,
        waitSeconds: Int = 25
    ) async throws -> RemoteResultResponse {
        let query = [
            URLQueryItem(name: "requestId", value: requestId),
            URLQueryItem(name: "wait", value: String(waitSeconds)),
        ]
        let request = try makeRequest(
            config: config,
            path: "/v1/remote/result",
            queryItems: query,
            method: "GET",
            timeout: TimeInterval(waitSeconds + 6)
        )
        return try await execute(request, decodeAs: RemoteResultResponse.self)
    }

    public func waitForLatest(
        config: PairingConfig,
        afterSequence: Int,
        waitSeconds: Int = 15
    ) async throws -> RemoteResultResponse {
        let query = [
            URLQueryItem(name: "afterSeq", value: String(afterSequence)),
            URLQueryItem(name: "wait", value: String(waitSeconds)),
        ]
        let request = try makeRequest(
            config: config,
            path: "/v1/remote/latest",
            queryItems: query,
            method: "GET",
            timeout: TimeInterval(waitSeconds + 6)
        )
        return try await execute(request, decodeAs: RemoteResultResponse.self)
    }

    public func sendStatus(
        config: PairingConfig,
        requestId: String?,
        state: String,
        detail: String? = nil
    ) async throws {
        var request = try makeRequest(config: config, path: "/v1/remote/status", method: "POST", timeout: 10)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try encoder.encode(RemoteStatusRequest(requestId: requestId, state: state, detail: detail))
        _ = try await executeRaw(request)
    }

    // MARK: - Helpers HTTP

    private func makeRequest(
        config: PairingConfig,
        path: String,
        queryItems: [URLQueryItem] = [],
        method: String,
        timeout: TimeInterval
    ) throws -> URLRequest {
        guard var components = URLComponents(string: config.baseURL) else {
            throw ZSpeakAPIError.invalidURL
        }
        components.path = path
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let url = components.url else {
            throw ZSpeakAPIError.invalidURL
        }

        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        request.setValue(Self.persistedDeviceID(), forHTTPHeaderField: "X-Device-Id")
        request.setValue(Self.cachedDeviceName(), forHTTPHeaderField: "X-Device-Name")
        request.setValue("iOS", forHTTPHeaderField: "X-Device-Platform")
        return request
    }

    private static func persistedDeviceID() -> String {
        let key = "zspeak.remote.deviceId"
        let shared = PairingConfigStore.sharedUserDefaults()
        if let existing = shared.string(forKey: key), !existing.isEmpty {
            return existing
        }
        if shared !== UserDefaults.standard,
           let legacy = UserDefaults.standard.string(forKey: key), !legacy.isEmpty {
            shared.set(legacy, forKey: key)
            return legacy
        }
        let created = UUID().uuidString
        shared.set(created, forKey: key)
        return created
    }

    private static func cachedDeviceName() -> String {
        let key = "zspeak.remote.deviceName"
        let shared = PairingConfigStore.sharedUserDefaults()
        if let name = shared.string(forKey: key), !name.isEmpty {
            return name
        }
        if let legacy = UserDefaults.standard.string(forKey: key), !legacy.isEmpty {
            shared.set(legacy, forKey: key)
            return legacy
        }
        return "iPhone"
    }

    private func execute<T: Decodable>(_ request: URLRequest, decodeAs type: T.Type) async throws -> T {
        let data = try await executeRaw(request)
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw ZSpeakAPIError.serverError("Resposta inválida do Mac.")
        }
    }

    private func executeRaw(_ request: URLRequest) async throws -> Data {
        let (http, data) = try await performHTTP(request)
        try validateHTTPStatus(http, data: data)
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
            throw ZSpeakAPIError.networkError(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw ZSpeakAPIError.networkError("Resposta HTTP ausente.")
        }
        return (http, data)
    }

    private func validateHTTPStatus(_ http: HTTPURLResponse, data: Data) throws {
        if http.statusCode == 401 {
            throw ZSpeakAPIError.unauthorized
        }
        if http.statusCode == 429 {
            let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            throw ZSpeakAPIError.rateLimited(retryAfter)
        }

        guard (200..<300).contains(http.statusCode) else {
            if let payload = try? decoder.decode(RemoteAPIErrorPayload.self, from: data),
               let message = payload.error, !message.isEmpty {
                throw ZSpeakAPIError.serverError(message)
            }
            throw ZSpeakAPIError.serverError("Erro HTTP \(http.statusCode)")
        }
    }
}
