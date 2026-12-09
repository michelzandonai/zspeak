import Foundation
import FluidAudio

// MARK: - HTTP Primitives

/// Requisição HTTP/1.1 recebida pelo servidor remoto do zspeak.
struct RemoteHTTPRequest: Sendable, Equatable {
    let method: String
    let path: String
    let queryItems: [String: String]
    let headers: [String: String]
    let body: Data
}

/// Escopo de escuta de rede do servidor remoto no Mac.
enum RemoteBindScope: String, CaseIterable, Codable, Sendable {
    case localNetwork = "localNetwork"
    case loopbackOnly = "loopbackOnly"

    var displayName: String {
        switch self {
        case .localNetwork:
            return "Rede local / Tailscale"
        case .loopbackOnly:
            return "Apenas local (Túnel VPS)"
        }
    }

    var subtitle: String {
        switch self {
        case .localNetwork:
            return "Aceita conexões pela rede Wi-Fi e Tailscale na porta configurada."
        case .loopbackOnly:
            return "Escuta somente em 127.0.0.1 no Mac (ideal com túnel SSH reverso ou proxy local)."
        }
    }
}

/// Resposta HTTP/1.1 serializada pelo servidor remoto.
struct RemoteHTTPResponse: Sendable {
    let statusCode: Int
    let reasonPhrase: String
    let headers: [String: String]
    let body: Data

    private static let defaultSecurityHeaders: [String: String] = [
        "Cache-Control": "no-store",
        "X-Content-Type-Options": "nosniff",
        "X-Frame-Options": "DENY",
        "Referrer-Policy": "no-referrer",
    ]

    static func json<T: Encodable>(
        _ value: T,
        statusCode: Int = 200,
        additionalHeaders: [String: String] = [:]
    ) -> RemoteHTTPResponse {
        let encoder = JSONEncoder()
        let data = (try? encoder.encode(value)) ?? Data("{}".utf8)
        var mergedHeaders = defaultSecurityHeaders
        mergedHeaders["Content-Type"] = "application/json; charset=utf-8"
        for (key, value) in additionalHeaders {
            mergedHeaders[key] = value
        }
        return RemoteHTTPResponse(
            statusCode: statusCode,
            reasonPhrase: Self.defaultReason(for: statusCode),
            headers: mergedHeaders,
            body: data
        )
    }

    static func error(
        _ message: String,
        statusCode: Int,
        additionalHeaders: [String: String] = [:]
    ) -> RemoteHTTPResponse {
        json(
            RemoteErrorResponse(ok: false, error: message),
            statusCode: statusCode,
            additionalHeaders: additionalHeaders
        )
    }

    func serialized() -> Data {
        var headerLines = [
            "HTTP/1.1 \(statusCode) \(reasonPhrase)",
            "Content-Length: \(body.count)",
            "Connection: close",
        ]
        for (key, value) in headers.sorted(by: { $0.key < $1.key }) {
            headerLines.append("\(key): \(value)")
        }
        let headerString = headerLines.joined(separator: "\r\n") + "\r\n\r\n"
        var result = Data(headerString.utf8)
        result.append(body)
        return result
    }

    private static func defaultReason(for statusCode: Int) -> String {
        switch statusCode {
        case 200: "OK"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 408: "Request Timeout"
        case 413: "Payload Too Large"
        case 422: "Unprocessable Entity"
        case 429: "Too Many Requests"
        case 500: "Internal Server Error"
        case 503: "Service Unavailable"
        default: "OK"
        }
    }
}

/// Resultado do parsing incremental de bytes HTTP em buffer TCP.
enum RemoteHTTPParseResult: Sendable, Equatable {
    case incomplete
    case complete(RemoteHTTPRequest)
    case invalid(statusCode: Int, message: String)
}

/// Parser HTTP/1.1 incremental sem dependências externas.
enum RemoteHTTPParser {
    static let defaultMaxBodyBytes = 25 * 1024 * 1024
    private static let maxHeaderBytes = 64 * 1024
    private static let maxChunkLineBytes = 1024
    private static let headerSeparator = Data("\r\n\r\n".utf8)
    private static let crlf = Data("\r\n".utf8)

    private enum ChunkedBodyParseResult {
        case incomplete
        case complete(Data)
        case invalid(statusCode: Int, message: String)
    }

    static func parse(
        _ buffer: Data,
        maxBodyBytes: Int = defaultMaxBodyBytes
    ) -> RemoteHTTPParseResult {
        guard let separatorRange = buffer.range(of: headerSeparator) else {
            if buffer.count > maxHeaderBytes {
                return .invalid(statusCode: 400, message: "Cabeçalho HTTP excedeu o limite permitido.")
            }
            return .incomplete
        }

        let headerData = buffer.subdata(in: buffer.startIndex..<separatorRange.lowerBound)
        guard let headerString = String(data: headerData, encoding: .utf8) else {
            return .invalid(statusCode: 400, message: "Cabeçalho HTTP inválido.")
        }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            return .invalid(statusCode: 400, message: "Linha de requisição ausente.")
        }

        let parts = requestLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            return .invalid(statusCode: 400, message: "Linha de requisição malformada.")
        }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard !line.isEmpty else { continue }
            guard let colon = line.firstIndex(of: ":") else {
                return .invalid(statusCode: 400, message: "Cabeçalho malformado.")
            }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if name == "transfer-encoding", let existing = headers[name], !existing.isEmpty {
                headers[name] = "\(existing), \(value)"
            } else {
                headers[name] = value
            }
        }

        let bodyStart = separatorRange.upperBound
        let body: Data

        if let rawTransferEncoding = headers["transfer-encoding"] {
            let codings = rawTransferEncoding
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                .filter { !$0.isEmpty }
            guard codings == ["chunked"] else {
                return .invalid(statusCode: 400, message: "Transfer-Encoding não suportado.")
            }
            switch parseChunkedBody(buffer, from: bodyStart, maxBodyBytes: maxBodyBytes) {
            case .incomplete:
                return .incomplete
            case .invalid(let statusCode, let message):
                return .invalid(statusCode: statusCode, message: message)
            case .complete(let decodedBody):
                body = decodedBody
            }
        } else {
            let contentLength: Int
            if let rawLength = headers["content-length"] {
                guard let parsed = Int(rawLength), parsed >= 0 else {
                    return .invalid(statusCode: 400, message: "Content-Length inválido.")
                }
                contentLength = parsed
            } else {
                contentLength = 0
            }

            if contentLength > maxBodyBytes {
                return .invalid(statusCode: 413, message: "Áudio excede o limite de \(maxBodyBytes / (1024 * 1024)) MB.")
            }

            let availableBody = buffer.endIndex - bodyStart
            guard availableBody >= contentLength else {
                return .incomplete
            }

            body = buffer.subdata(in: bodyStart..<(bodyStart + contentLength))
        }

        let (path, queryItems) = splitTarget(rawTarget)
        return .complete(
            RemoteHTTPRequest(
                method: method,
                path: path,
                queryItems: queryItems,
                headers: headers,
                body: body
            )
        )
    }

    /// Decodifica incrementalmente corpo HTTP `Transfer-Encoding: chunked` conforme RFC 9112.
    private static func parseChunkedBody(
        _ buffer: Data,
        from startIndex: Data.Index,
        maxBodyBytes: Int
    ) -> ChunkedBodyParseResult {
        var cursor = startIndex
        var decoded = Data()

        while true {
            guard let sizeLineRange = buffer.range(of: crlf, options: [], in: cursor..<buffer.endIndex) else {
                if buffer.endIndex - cursor > maxChunkLineBytes {
                    return .invalid(statusCode: 400, message: "Linha de tamanho de chunk HTTP excedeu o limite.")
                }
                return .incomplete
            }

            let sizeLineData = buffer.subdata(in: cursor..<sizeLineRange.lowerBound)
            guard let sizeLine = String(data: sizeLineData, encoding: .utf8) else {
                return .invalid(statusCode: 400, message: "Linha de chunk HTTP inválida.")
            }

            // Remove extensões opcionais de chunk após `;` (ex.: `4;ext=1`).
            let sizeToken = sizeLine
                .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
                .first?
                .trimmingCharacters(in: .whitespaces) ?? ""

            guard !sizeToken.isEmpty,
                  sizeToken.unicodeScalars.allSatisfy({
                      ($0 >= "0" && $0 <= "9")
                          || ($0 >= "a" && $0 <= "f")
                          || ($0 >= "A" && $0 <= "F")
                  }),
                  let chunkSize = Int(sizeToken, radix: 16),
                  chunkSize >= 0 else {
                return .invalid(statusCode: 400, message: "Tamanho de chunk HTTP inválido.")
            }

            cursor = sizeLineRange.upperBound

            if chunkSize == 0 {
                // Consome eventuais trailer headers até a linha vazia terminadora (`\r\n`).
                var trailerBytes = 0
                while true {
                    guard let trailerRange = buffer.range(of: crlf, options: [], in: cursor..<buffer.endIndex) else {
                        if trailerBytes + (buffer.endIndex - cursor) > maxHeaderBytes {
                            return .invalid(statusCode: 400, message: "Trailers HTTP excederam o limite permitido.")
                        }
                        return .incomplete
                    }
                    let lineLength = trailerRange.lowerBound - cursor
                    trailerBytes += lineLength + 2
                    if trailerBytes > maxHeaderBytes {
                        return .invalid(statusCode: 400, message: "Trailers HTTP excederam o limite permitido.")
                    }
                    cursor = trailerRange.upperBound
                    if lineLength == 0 {
                        return .complete(decoded)
                    }
                }
            }

            if chunkSize > maxBodyBytes || decoded.count > maxBodyBytes - chunkSize {
                return .invalid(statusCode: 413, message: "Áudio excede o limite de \(maxBodyBytes / (1024 * 1024)) MB.")
            }

            guard buffer.endIndex - cursor >= chunkSize + 2 else {
                return .incomplete
            }

            let dataEnd = cursor + chunkSize
            guard buffer[dataEnd] == 0x0D, buffer[dataEnd + 1] == 0x0A else {
                return .invalid(statusCode: 400, message: "Delimitador de chunk HTTP inválido.")
            }

            decoded.append(buffer[cursor..<dataEnd])
            cursor = dataEnd + 2
        }
    }

    private static func splitTarget(_ target: String) -> (String, [String: String]) {
        guard let components = URLComponents(string: "http://localhost" + target) else {
            let base = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? target
            return (base, [:])
        }
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] {
            if let value = item.value {
                query[item.name] = value
            }
        }
        return (components.path, query)
    }
}

// MARK: - Autenticação

enum RemoteTokenAuth {
    /// Compara tokens em tempo constante para evitar vazamento por timing.
    static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let aBytes = Array(a.utf8)
        let bBytes = Array(b.utf8)
        guard aBytes.count == bBytes.count, !aBytes.isEmpty else {
            return false
        }
        var diff: UInt8 = 0
        for index in aBytes.indices {
            diff |= aBytes[index] ^ bBytes[index]
        }
        return diff == 0
    }

    static func extractBearerToken(from headers: [String: String]) -> String? {
        guard let raw = headers["authorization"] else { return nil }
        let prefix = "Bearer "
        guard raw.count > prefix.count,
              raw.prefix(prefix.count).caseInsensitiveCompare(prefix) == .orderedSame
        else {
            return nil
        }
        return String(raw.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
    }
}

/// Sanitiza metadados vindos de headers HTTP para impedir injeção de log/controle e strings gigantes.
enum RemoteHeaderSanitizer {
    static func sanitize(_ raw: String?, maxLength: Int = 64) -> String? {
        guard let raw else { return nil }
        var filtered = String()
        filtered.reserveCapacity(min(raw.count, maxLength))
        for scalar in raw.unicodeScalars {
            if CharacterSet.controlCharacters.contains(scalar) || scalar == "\r" || scalar == "\n" {
                continue
            }
            filtered.unicodeScalars.append(scalar)
        }
        let trimmed = filtered.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.count > maxLength {
            return String(trimmed.prefix(maxLength))
        }
        return trimmed
    }
}

/// Limitador de taxa por cliente contra ataques de força bruta de token Bearer.
final class RemoteAuthRateLimiter: @unchecked Sendable {
    private struct Entry {
        var failureTimestamps: [Date] = []
        var blockedUntil: Date?
    }

    private let maxFailures: Int
    private let windowSeconds: TimeInterval
    private let lockoutSeconds: TimeInterval
    private let maxTrackedClients: Int
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    init(
        maxFailures: Int = 10,
        windowSeconds: TimeInterval = 60,
        lockoutSeconds: TimeInterval = 300,
        maxTrackedClients: Int = 256
    ) {
        self.maxFailures = max(1, maxFailures)
        self.windowSeconds = max(1, windowSeconds)
        self.lockoutSeconds = max(1, lockoutSeconds)
        self.maxTrackedClients = max(8, maxTrackedClients)
    }

    func retryAfterSeconds(for clientKey: String, now: Date = Date()) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[clientKey], let blockedUntil = entry.blockedUntil else {
            return nil
        }
        let remaining = blockedUntil.timeIntervalSince(now)
        if remaining > 0 {
            return max(1, Int(ceil(remaining)))
        }
        entries.removeValue(forKey: clientKey)
        return nil
    }

    @discardableResult
    func recordFailure(for clientKey: String, now: Date = Date()) -> Int? {
        lock.lock()
        defer { lock.unlock() }

        pruneExpiredEntries(now: now)
        var entry = entries[clientKey] ?? Entry()
        if let blockedUntil = entry.blockedUntil, blockedUntil > now {
            return max(1, Int(ceil(blockedUntil.timeIntervalSince(now))))
        }

        let cutoff = now.addingTimeInterval(-windowSeconds)
        entry.failureTimestamps.removeAll { $0 < cutoff }
        entry.failureTimestamps.append(now)

        if entry.failureTimestamps.count >= maxFailures {
            entry.failureTimestamps.removeAll()
            entry.blockedUntil = now.addingTimeInterval(lockoutSeconds)
            entries[clientKey] = entry
            evictOverflowIfNeeded()
            return max(1, Int(ceil(lockoutSeconds)))
        }

        entry.blockedUntil = nil
        entries[clientKey] = entry
        evictOverflowIfNeeded()
        return nil
    }

    func recordSuccess(for clientKey: String) {
        lock.lock()
        entries.removeValue(forKey: clientKey)
        lock.unlock()
    }

    private func pruneExpiredEntries(now: Date) {
        let cutoff = now.addingTimeInterval(-windowSeconds)
        for (key, var entry) in entries {
            if let blockedUntil = entry.blockedUntil {
                if blockedUntil <= now {
                    entries.removeValue(forKey: key)
                }
                continue
            }
            entry.failureTimestamps.removeAll { $0 < cutoff }
            if entry.failureTimestamps.isEmpty {
                entries.removeValue(forKey: key)
            } else {
                entries[key] = entry
            }
        }
    }

    private func evictOverflowIfNeeded() {
        while entries.count > maxTrackedClients {
            if let oldestKey = entries.min(by: { lhs, rhs in
                let lDate = lhs.value.blockedUntil ?? lhs.value.failureTimestamps.last ?? .distantPast
                let rDate = rhs.value.blockedUntil ?? rhs.value.failureTimestamps.last ?? .distantPast
                return lDate < rDate
            })?.key {
                entries.removeValue(forKey: oldestKey)
            } else {
                break
            }
        }
    }
}

// MARK: - Decodificação de Áudio

enum RemoteAudioFormat: String, Sendable {
    case pcm16LE16kMono = "pcm16le-16000-mono"
}

enum RemoteAudioDecoderError: LocalizedError, Equatable {
    case emptyAudio
    case oddPCMByteCount
    case durationExceeded
    case unsupportedContentType(String)
    case fileDecodeFailed(String)

    var errorDescription: String? {
        switch self {
        case .emptyAudio:
            return "Áudio recebido está vazio."
        case .oddPCMByteCount:
            return "Buffer PCM16 inválido (número ímpar de bytes)."
        case .durationExceeded:
            return "Áudio excede o limite máximo de 10 minutos."
        case .unsupportedContentType(let type):
            return "Formato de áudio não suportado: \(type)"
        case .fileDecodeFailed(let reason):
            return "Falha ao decodificar arquivo de áudio: \(reason)"
        }
    }
}

enum RemoteAudioDecoder {
    /// Limite de 10 minutos a 16 kHz mono (9.600.000 samples).
    static let maxSampleCount = 16_000 * 60 * 10

    /// Converte PCM 16-bit little-endian 16 kHz mono diretamente em RAM (zero I/O).
    static func decodePCM16LE(_ data: Data) throws -> [Float] {
        guard !data.isEmpty else { throw RemoteAudioDecoderError.emptyAudio }
        guard data.count % 2 == 0 else { throw RemoteAudioDecoderError.oddPCMByteCount }

        let sampleCount = data.count / 2
        guard sampleCount <= maxSampleCount else {
            throw RemoteAudioDecoderError.durationExceeded
        }

        var samples = [Float](repeating: 0, count: sampleCount)
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            for i in 0..<sampleCount {
                let offset = i * 2
                let lo = Int16(bytes[offset])
                let hi = Int16(bytes[offset + 1]) << 8
                let pcm = Int16(bitPattern: UInt16(bitPattern: lo) | UInt16(bitPattern: hi))
                samples[i] = Float(pcm) / 32768.0
            }
        }
        return samples
    }

    /// Decodifica áudio em container (m4a, wav, caf, mp3, aac) usando arquivo temporário isolado e cleanup garantido.
    static func decodeContainer(_ data: Data, fileExtension: String) throws -> [Float] {
        guard !data.isEmpty else { throw RemoteAudioDecoderError.emptyAudio }
        let sanitizedExt = fileExtension.lowercased().filter { $0.isLetter || $0.isNumber }
        let ext = sanitizedExt.isEmpty ? "m4a" : sanitizedExt
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("zspeak-remote-\(UUID().uuidString).\(ext)")

        defer {
            try? FileManager.default.removeItem(at: tempURL)
        }

        do {
            try data.write(to: tempURL, options: .atomic)
            let samples = try AudioConverter().resampleAudioFile(tempURL)
            guard !samples.isEmpty else { throw RemoteAudioDecoderError.emptyAudio }
            guard samples.count <= maxSampleCount else {
                throw RemoteAudioDecoderError.durationExceeded
            }
            return samples
        } catch let error as RemoteAudioDecoderError {
            throw error
        } catch {
            throw RemoteAudioDecoderError.fileDecodeFailed(error.localizedDescription)
        }
    }

    static func extensionForContentType(_ contentType: String?) -> String? {
        let normalized = (contentType ?? "")
            .split(separator: ";")
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""

        switch normalized {
        case "audio/mp4", "audio/m4a", "audio/x-m4a":
            return "m4a"
        case "audio/wav", "audio/x-wav", "audio/wave":
            return "wav"
        case "audio/x-caf", "audio/caf":
            return "caf"
        case "audio/mpeg", "audio/mp3":
            return "mp3"
        case "audio/aac":
            return "aac"
        default:
            return nil
        }
    }
}

// MARK: - DTOs da API Remota

struct RemoteErrorResponse: Codable, Sendable, Equatable {
    let ok: Bool
    let error: String
}

struct RemotePingResponse: Codable, Sendable, Equatable {
    let ok: Bool
    let app: String
    let version: String
    let modelName: String
    let modelReady: Bool
    let companionConnected: Bool
    let companionState: String
    let latestSequence: Int
}

struct RemoteCommandRequest: Codable, Sendable, Equatable {
    let action: String
    let requestId: String
}

struct RemoteCommandResponse: Codable, Sendable, Equatable {
    let ok: Bool
    let state: String
    let reason: String?
    let requestId: String
}

struct RemoteCompanionEvent: Codable, Sendable, Equatable {
    let type: String
    let requestId: String?
}

struct RemoteTranscribeResponse: Codable, Sendable, Equatable {
    let ok: Bool
    let requestId: String?
    let text: String
    let durationSeconds: Double
    let processingMs: Int
    let sequence: Int
}

struct RemoteResultResponse: Codable, Sendable, Equatable {
    let ok: Bool
    let ready: Bool
    let requestId: String?
    let text: String?
    let durationSeconds: Double?
    let processingMs: Int?
    let sequence: Int
    let error: String?
}

struct RemoteStatusRequest: Codable, Sendable, Equatable {
    let requestId: String?
    let state: String
    let detail: String?
}

struct RemotePreviewResponse: Codable, Sendable, Equatable {
    let ok: Bool
    let requestId: String
    let text: String
    let version: Int
    let finished: Bool
}

/// Identificação do dispositivo móvel extraída dos headers de cada requisição.
struct RemoteRequestDevice: Sendable, Equatable {
    let id: String
    let name: String
    let platform: String
}

/// Registro persistido de dispositivo conectado ao zspeak do Mac.
struct RemoteDeviceInfo: Identifiable, Codable, Sendable, Equatable {
    let id: String
    var name: String
    var platform: String
    let firstSeenAt: Date
    var lastSeenAt: Date
    var lastTranscriptionAt: Date?
    var transcriptionCount: Int
    var lastProcessingMs: Int?

    var isOnline: Bool {
        Date().timeIntervalSince(lastSeenAt) <= 120
    }
}

struct RemoteHistoryItem: Codable, Sendable, Equatable {
    let id: String
    let text: String
    let timestampEpochSeconds: Double
    let durationSeconds: Double
    let processingMs: Int?
    let sourceApp: String?
    let origin: String
}

struct RemoteHistoryResponse: Codable, Sendable, Equatable {
    let ok: Bool
    let items: [RemoteHistoryItem]
    let offset: Int
    let limit: Int
    let total: Int
    let hasMore: Bool
}
