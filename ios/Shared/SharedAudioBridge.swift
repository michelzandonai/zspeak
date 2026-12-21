import CoreGraphics
import CryptoKit
import Foundation
import Darwin

/// Eventos interprocesso em submilissegundo via `CFNotificationCenterGetDarwinNotifyCenter` entre App e Keyboard.
public enum SharedDarwinEvent: String, Sendable, CaseIterable {
    case localCommand = "com.michelzandonai.zspeak.localCommand"
    case companionStateChanged = "com.michelzandonai.zspeak.companionStateChanged"
    case previewUpdated = "com.michelzandonai.zspeak.previewUpdated"
    case resultReady = "com.michelzandonai.zspeak.resultReady"
}

/// Despachante de notificações Darwin (cross-process) para wakeups em < 1 ms no iOS.
public enum SharedDarwinBridge {
    public static func post(_ event: SharedDarwinEvent) {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(
            center,
            CFNotificationName(event.rawValue as CFString),
            nil,
            nil,
            true
        )
    }
}

/// Observador de eventos Darwin que encaminha cada evento recebido para a `@MainActor`.
public final class SharedDarwinObserver {
    private final class HandlerBox: @unchecked Sendable {
        let onEvent: @MainActor (SharedDarwinEvent) -> Void
        init(onEvent: @escaping @MainActor (SharedDarwinEvent) -> Void) {
            self.onEvent = onEvent
        }
    }

    private let box: HandlerBox
    private var registeredNames: [CFString] = []

    public init(events: [SharedDarwinEvent], onEvent: @escaping @MainActor (SharedDarwinEvent) -> Void) {
        self.box = HandlerBox(onEvent: onEvent)
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observerPtr = Unmanaged.passUnretained(box).toOpaque()
        for event in events {
            let name = event.rawValue as CFString
            registeredNames.append(name)
            CFNotificationCenterAddObserver(
                center,
                observerPtr,
                { _, observer, name, _, _ in
                    guard let observer, let rawName = name?.rawValue as String?,
                          let parsed = SharedDarwinEvent(rawValue: rawName) else {
                        return
                    }
                    let box = Unmanaged<HandlerBox>.fromOpaque(observer).takeUnretainedValue()
                    Task { @MainActor in
                        box.onEvent(parsed)
                    }
                },
                name,
                nil,
                .deliverImmediately
            )
        }
    }

    deinit {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observerPtr = Unmanaged.passUnretained(box).toOpaque()
        CFNotificationCenterRemoveEveryObserver(center, observerPtr)
    }
}

/// Canal binário de baixíssima latência via App Group para transmitir o nível RMS real do microfone
/// do app companheiro (`ZSpeakIOS`) para o teclado (`ZSpeakKeyboard`) sem alocações na thread de áudio.
public final class SharedAudioLevelChannel: @unchecked Sendable {
    public static let shared = SharedAudioLevelChannel()

    private let lock = NSLock()
    private let fileURL: URL?
    private var fileDescriptor: Int32 = -1
    private var lastPublishTime: TimeInterval = 0

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else if let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: PairingConfigStore.appGroupID
        ) {
            self.fileURL = container.appendingPathComponent("live-audio-level.bin")
        } else if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            self.fileURL = caches.appendingPathComponent("zspeak-live-audio-level.bin")
        } else {
            self.fileURL = nil
        }
    }

    deinit {
        lock.lock()
        if fileDescriptor >= 0 {
            close(fileDescriptor)
            fileDescriptor = -1
        }
        lock.unlock()
    }

    /// Prepara o descritor na main thread com proteção desabilitada para leitura em segundo plano.
    public func prepare() {
        lock.lock()
        defer { lock.unlock() }
        _ = ensureFileDescriptorLocked()
        if let url = fileURL {
            try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.none],
                ofItemAtPath: url.path
            )
        }
    }

    /// Publica o nível RMS atual `[0, 1]` de forma segura em threads real-time de áudio.
    public func publish(level: Float, now: TimeInterval = CFAbsoluteTimeGetCurrent()) {
        let clamped = level.isFinite ? max(0, min(1, level)) : 0

        lock.lock()
        defer { lock.unlock() }

        if clamped > 0, (now - lastPublishTime) < 0.025 {
            return
        }
        lastPublishTime = now
        writePayloadLocked(level: clamped, timestamp: now)
    }

    /// Zera imediatamente o nível publicado (ex.: fim ou cancelamento da captura).
    public func reset() {
        lock.lock()
        lastPublishTime = 0
        writePayloadLocked(level: 0, timestamp: 0)
        lock.unlock()
    }

    /// Lê o último nível publicado caso esteja dentro da janela de frescor (`maxAge`).
    public func readLevel(maxAge: TimeInterval = 0.35, now: TimeInterval = CFAbsoluteTimeGetCurrent()) -> Float {
        lock.lock()
        defer { lock.unlock() }

        guard let fd = ensureFileDescriptorLocked() else { return 0 }
        var level: Float32 = 0
        var reserved: Float32 = 0
        var timestamp: Double = 0

        var buffer = [UInt8](repeating: 0, count: 16)
        let bytesRead = buffer.withUnsafeMutableBytes { raw -> ssize_t in
            guard let base = raw.baseAddress else { return -1 }
            return pread(fd, base, 16, 0)
        }
        guard bytesRead == 16 else { return 0 }

        buffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            level = base.load(fromByteOffset: 0, as: Float32.self)
            reserved = base.load(fromByteOffset: 4, as: Float32.self)
            timestamp = base.load(fromByteOffset: 8, as: Double.self)
        }
        _ = reserved

        guard level.isFinite, timestamp.isFinite, timestamp > 0, (now - timestamp) <= maxAge else {
            return 0
        }
        return max(0, min(1, level))
    }

    private func writePayloadLocked(level: Float32, timestamp: Double) {
        guard let fd = ensureFileDescriptorLocked() else { return }
        var buffer = [UInt8](repeating: 0, count: 16)
        var lvl = level
        var ts = timestamp
        buffer.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            memcpy(base, &lvl, 4)
            memset(base.advanced(by: 4), 0, 4)
            memcpy(base.advanced(by: 8), &ts, 8)
        }
        _ = buffer.withUnsafeBytes { raw -> ssize_t in
            guard let base = raw.baseAddress else { return -1 }
            return pwrite(fd, base, 16, 0)
        }
    }

    private func ensureFileDescriptorLocked() -> Int32? {
        if fileDescriptor >= 0 {
            return fileDescriptor
        }
        guard let url = fileURL else { return nil }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fd = open(url.path, O_RDWR | O_CREAT, 0o666)
        guard fd >= 0 else { return nil }
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.none],
            ofItemAtPath: url.path
        )
        fileDescriptor = fd
        return fd
    }
}

/// Metadados da gravação pendente preservada para reenvio após falha.
public struct PendingRetryMetadata: Codable, Equatable, Sendable {
    public let requestId: String
    public let durationSeconds: Double
    public let errorMessage: String?

    public init(requestId: String, durationSeconds: Double, errorMessage: String?) {
        self.requestId = requestId
        self.durationSeconds = durationSeconds
        self.errorMessage = errorMessage
    }
}

/// A confirmação de uma transcrição só remove o áudio correspondente na conta ativa.
public final class PendingAudioRetryStore: @unchecked Sendable {
    public static let defaultMaxItems = 5
    public static let defaultMaxTotalBytes = 32 * 1_024 * 1_024
    public static let defaultMaxAgeSeconds: TimeInterval = 7 * 24 * 60 * 60

    private let root: URL?
    private let account: CloudAccountStore
    private let maxItems: Int
    private let maxTotalBytes: Int
    private let maxAgeSeconds: TimeInterval
    private let now: () -> Date
    private static let lock = NSLock()

    public init(
        directory: URL? = nil,
        configStore: PairingConfigStore = PairingConfigStore(),
        cloudAccountStore: CloudAccountStore = CloudAccountStore(),
        maxItems: Int = PendingAudioRetryStore.defaultMaxItems,
        maxTotalBytes: Int = PendingAudioRetryStore.defaultMaxTotalBytes,
        maxAgeSeconds: TimeInterval = PendingAudioRetryStore.defaultMaxAgeSeconds,
        now: @escaping () -> Date = Date.init
    ) {
        account = cloudAccountStore
        self.maxItems = max(1, maxItems)
        self.maxTotalBytes = max(1, maxTotalBytes)
        self.maxAgeSeconds = max(1, maxAgeSeconds)
        self.now = now
        let container = directory ?? FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: PairingConfigStore.appGroupID
        )
        root = container ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        // O formato anterior tinha apenas um arquivo com metadados no App Group.
        guard let legacy = root?.appendingPathComponent(container == nil ? "zspeak-pending-retry.pcm" : "pending-retry.pcm"),
              FileManager.default.fileExists(atPath: legacy.path) else { return }
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let id = configStore.pendingRetryRequestID ?? UUID().uuidString
        guard let url = location(id), !FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            let size = try legacy.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            let duration = configStore.pendingRetryDurationSeconds
            let metadata = PendingRetryMetadata(
                requestId: id,
                durationSeconds: duration > 0 ? duration : Double(size) / 2 / PCM16AudioEncoder.targetSampleRate,
                errorMessage: configStore.pendingRetryError
            )
            try writeMetadata(metadata, to: url)
            try FileManager.default.moveItem(at: legacy, to: url)
            configStore.clearPendingRetryMetadata()
        } catch {
            // Mantém o arquivo original para uma próxima tentativa de migração.
        }
    }

    private func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private var folder: URL? {
        let owner = account.currentUser.map { account.baseURL + "\n" + $0.id } ?? "local"
        return root?.appendingPathComponent("pending-audio-" + digest(owner), isDirectory: true)
    }

    private func location(_ requestID: String) -> URL? {
        folder?.appendingPathComponent(digest(requestID) + ".pcm")
    }

    private func audioEntriesLocked() -> [(url: URL, date: Date, size: Int)] {
        guard let folder, let files = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]
        ) else { return [] }
        var entries: [(url: URL, date: Date, size: Int)] = []
        for url in files where url.pathExtension == "pcm" {
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) else { continue }
            let size = values.fileSize ?? 0
            guard size > 0 else {
                removeEntryLocked(url)
                continue
            }
            let date = values.contentModificationDate ?? .distantPast
            entries.append((url: url, date: date, size: size))
        }
        return entries.sorted { $0.date > $1.date }
    }

    private func removeEntryLocked(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: url.appendingPathExtension("json"))
    }

    /// Aplica TTL, contagem máxima e teto total de bytes preservando (quando possível) o item recém-gravado.
    private func pruneLocked(keeping protectedURL: URL? = nil) {
        let cutoff = now().addingTimeInterval(-maxAgeSeconds)
        let entries = audioEntriesLocked()
        var kept: [(url: URL, date: Date, size: Int)] = []
        var totalBytes = 0

        for entry in entries {
            let isProtected = protectedURL != nil && entry.url.standardizedFileURL == protectedURL?.standardizedFileURL
            if !isProtected && entry.date < cutoff {
                removeEntryLocked(entry.url)
                continue
            }
            kept.append(entry)
            totalBytes += entry.size
        }

        // Remove dos mais antigos para os mais novos até respeitar cota de contagem e bytes.
        var idx = kept.count - 1
        while idx >= 0 && (kept.count > maxItems || totalBytes > maxTotalBytes) {
            let candidate = kept[idx]
            let isProtected = protectedURL != nil && candidate.url.standardizedFileURL == protectedURL?.standardizedFileURL
            if isProtected {
                idx -= 1
                continue
            }
            removeEntryLocked(candidate.url)
            totalBytes -= candidate.size
            kept.remove(at: idx)
            idx -= 1
        }
    }

    private func latest() -> URL? {
        pruneLocked()
        return audioEntriesLocked().first?.url
    }

    private func writeMetadata(_ data: PendingRetryMetadata, to audio: URL) throws {
        try FileManager.default.createDirectory(at: audio.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(data).write(
            to: audio.appendingPathExtension("json"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
    }

    private func readMetadata(_ url: URL) -> PendingRetryMetadata? {
        guard let data = try? Data(contentsOf: url.appendingPathExtension("json")) else { return nil }
        return try? JSONDecoder().decode(PendingRetryMetadata.self, from: data)
    }

    public var hasPendingAudio: Bool { metadata != nil }

    public var metadata: PendingRetryMetadata? {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        return latest().flatMap(readMetadata)
    }

    public func save(pcmData: Data, requestId: String, durationSeconds: Double, errorMessage: String? = nil) {
        guard !pcmData.isEmpty, pcmData.count <= maxTotalBytes else { return }
        Self.lock.lock()
        defer { Self.lock.unlock() }
        guard let url = location(requestId) else { return }
        do {
            let meta = PendingRetryMetadata(requestId: requestId, durationSeconds: durationSeconds, errorMessage: errorMessage)
            try writeMetadata(meta, to: url)
            try pcmData.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            let stamp = now()
            try? FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: url.path)
            pruneLocked(keeping: url)
        } catch {
            // A tentativa imediata continua mesmo se o aparelho estiver sem espaço.
        }
    }

    /// Retorna o tamanho do áudio pendente em bytes sem mapear o arquivo em memória.
    public func fileSize(ifMatching requestID: String? = nil) -> Int? {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        guard let url = requestID.map({ location($0) }) ?? latest() else { return nil }
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        guard let size = values?.fileSize, size > 0 else { return nil }
        return size
    }

    public func updateError(_ message: String?, ifMatching requestID: String? = nil) {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        guard let url = requestID.map({ location($0) }) ?? latest(), let meta = readMetadata(url) else { return }
        let updated = PendingRetryMetadata(requestId: meta.requestId, durationSeconds: meta.durationSeconds, errorMessage: message)
        try? writeMetadata(updated, to: url)
    }

    public func load(ifMatching requestID: String? = nil) -> Data? {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        guard let url = requestID.map({ location($0) }) ?? latest(),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe), !data.isEmpty else { return nil }
        return data
    }

    public func clear(ifMatching requestID: String? = nil) {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        guard let url = requestID.map({ location($0) }) ?? latest() else { return }
        do {
            try FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: url.appendingPathExtension("json"))
        } catch {
            // Não descarta metadados se a remoção do áudio falhar.
        }
    }
}

/// Curva perceptual, suavização e envelope usados pela fita luminosa do teclado iOS.
public enum VoiceRibbonDynamics {
    public static func nextSmoothedLevel(rawLevel: Float, previous: Float) -> Float {
        let clamped = rawLevel.isFinite ? max(0, min(1, rawLevel)) : 0
        let gate: Float = 0.10
        let normalized: Float
        if clamped <= gate {
            normalized = 0
        } else {
            let rescaled = (clamped - gate) / (1 - gate)
            normalized = pow(rescaled, 1.15)
        }
        let alpha: Float = normalized >= previous ? 0.50 : 0.26
        return max(0, min(1, previous + (normalized - previous) * alpha))
    }

    public static func smoothedProfile(_ samples: [Float]) -> [Float] {
        guard samples.count >= 3 else { return samples }
        var out = samples
        for idx in 1..<(samples.count - 1) {
            let value = samples[idx - 1] * 0.22 + samples[idx] * 0.56 + samples[idx + 1] * 0.22
            out[idx] = max(0, min(1, value))
        }
        return out
    }

    public static func edgeEnvelope(_ normalizedX: Double) -> Double {
        let x = max(0, min(1, normalizedX))
        let fadeIn = smoothstep(0.0, 0.18, x)
        let fadeOut = smoothstep(0.0, 0.18, 1.0 - x)
        return fadeIn * fadeOut
    }

    private static func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
        let t = min(max((x - edge0) / (edge1 - edge0), 0.0), 1.0)
        return t * t * (3.0 - 2.0 * t)
    }
}

/// Geometria calculada para cada barra do equalizador nativo do teclado.
public struct VoiceBarGeometry: Equatable, Sendable {
    public let frame: CGRect
    public let opacity: Float

    public init(frame: CGRect, opacity: Float) {
        self.frame = frame
        self.opacity = opacity
    }
}

/// Layout determinístico das barras verticais de equalizador para rasterização nativa em UIKit (`CALayer`).
public enum VoiceEqualizerLayout {
    public static let defaultBarCount = 32

    public static func bars(
        in size: CGSize,
        profile: [Float],
        barCount: Int = defaultBarCount,
        barWidth: CGFloat = 2.8,
        minBarHeight: CGFloat = 3.0
    ) -> [VoiceBarGeometry] {
        guard size.width > 16, size.height > 4, barCount > 0 else { return [] }

        let totalBarsWidth = CGFloat(barCount) * barWidth
        let spacing = max(1.5, (size.width - totalBarsWidth) / CGFloat(max(1, barCount - 1)))
        let centerY = size.height / 2
        let maxBarHeight = max(minBarHeight, size.height - 2)

        var result: [VoiceBarGeometry] = []
        result.reserveCapacity(barCount)

        for idx in 0..<barCount {
            let level = idx < profile.count ? Double(profile[idx]) : 0
            let t = Double(idx) / Double(max(1, barCount - 1))
            let envelope = 0.65 + 0.35 * VoiceRibbonDynamics.edgeEnvelope(t)
            let normalized = min(1.0, max(0.0, level * envelope))
            let barHeight = minBarHeight + (maxBarHeight - minBarHeight) * CGFloat(normalized)
            let x = CGFloat(idx) * (barWidth + spacing)
            let rect = CGRect(
                x: x,
                y: centerY - barHeight / 2,
                width: barWidth,
                height: barHeight
            )
            let opacity: Float = level > 0.04 ? Float(0.70 + 0.30 * normalized) : 0.45
            result.append(VoiceBarGeometry(frame: rect, opacity: opacity))
        }
        return result
    }
}

/// Registro persistido de uma transcrição exibida no histórico do teclado.
public struct TranscriptionHistoryItem: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let text: String
    public let timestampEpochSeconds: Double
    public let durationSeconds: Double?
    public let processingMs: Int?
    public let sourceApp: String?
    public let modelName: String?
    public let origin: String?
    public let deviceName: String?
    public let devicePlatform: String?
    public let updatedAtEpochSeconds: Double?
    public let deletedAtEpochSeconds: Double?

    public init(
        id: String,
        text: String,
        timestampEpochSeconds: Double,
        durationSeconds: Double? = nil,
        processingMs: Int? = nil,
        sourceApp: String? = nil,
        modelName: String? = nil,
        origin: String? = nil,
        deviceName: String? = nil,
        devicePlatform: String? = nil,
        updatedAtEpochSeconds: Double? = nil,
        deletedAtEpochSeconds: Double? = nil
    ) {
        self.id = id
        self.text = text
        self.timestampEpochSeconds = timestampEpochSeconds
        self.durationSeconds = durationSeconds
        self.processingMs = processingMs
        self.sourceApp = sourceApp
        self.modelName = modelName
        self.origin = origin
        self.deviceName = deviceName
        self.devicePlatform = devicePlatform
        self.updatedAtEpochSeconds = updatedAtEpochSeconds
        self.deletedAtEpochSeconds = deletedAtEpochSeconds
    }

    /// Prévia compacta em uma linha para listagem com reticências (sem regex para zero pico de RAM na extensão de teclado).
    public var singleLinePreview: String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// Página de histórico retornada em consultas paginadas locais.
public struct TranscriptionHistoryPage: Equatable, Sendable {
    public let items: [TranscriptionHistoryItem]
    public let hasMore: Bool
    public let total: Int

    public init(items: [TranscriptionHistoryItem], hasMore: Bool, total: Int) {
        self.items = items
        self.hasMore = hasMore
        self.total = total
    }
}

/// Persistência local compartilhada (App Group) do histórico de transcrições em ordem do mais novo ao mais antigo.
public final class TranscriptionHistoryStore: @unchecked Sendable {
    private let fileURL: URL?
    private let maxItems: Int
    private let lock = NSLock()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var cachedHasItems: Bool?
    private var cachedFileStamp: (modified: Date?, size: Int)?

    public init(directory: URL? = nil, maxItems: Int = 500) {
        self.maxItems = max(1, maxItems)
        if let directory {
            self.fileURL = directory.appendingPathComponent("transcription-history.json")
        } else if let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: PairingConfigStore.appGroupID
        ) {
            self.fileURL = container.appendingPathComponent("transcription-history.json")
        } else if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            self.fileURL = caches.appendingPathComponent("zspeak-transcription-history.json")
        } else {
            self.fileURL = nil
        }
    }

    public var hasItems: Bool {
        lock.lock()
        defer { lock.unlock() }
        let stamp = fileStampLocked()
        if let cachedHasItems,
           let cachedFileStamp,
           cachedFileStamp.size == stamp.size,
           cachedFileStamp.modified == stamp.modified {
            return cachedHasItems
        }
        let result = stamp.size > 4 && loadLocked().contains { $0.deletedAtEpochSeconds == nil }
        cachedHasItems = result
        cachedFileStamp = stamp
        return result
    }

    public func append(
        id: String = UUID().uuidString,
        text: String,
        timestampEpochSeconds: Double = Date().timeIntervalSince1970,
        durationSeconds: Double? = nil,
        processingMs: Int? = nil,
        sourceApp: String? = nil,
        modelName: String? = nil,
        origin: String? = "mobile",
        deviceName: String? = nil,
        devicePlatform: String? = "ios",
        preservingIDs: Set<String> = []
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let normalizedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveID = normalizedID.isEmpty ? UUID().uuidString : normalizedID
        let incoming = TranscriptionHistoryItem(
            id: effectiveID,
            text: trimmed,
            timestampEpochSeconds: timestampEpochSeconds,
            durationSeconds: durationSeconds,
            processingMs: processingMs,
            sourceApp: sourceApp,
            modelName: modelName,
            origin: origin,
            deviceName: deviceName,
            devicePlatform: devicePlatform,
            updatedAtEpochSeconds: Date().timeIntervalSince1970,
            deletedAtEpochSeconds: nil
        )

        lock.lock()
        defer { lock.unlock() }
        let existing = loadLocked()
        let merged = Self.mergeUniqueNewestFirst(existing: existing, incoming: [incoming])
        saveLocked(retainingPending(merged, ids: preservingIDs))
    }

    public func syncableItems(sinceEpochSeconds: Double? = nil) -> [CloudTranscriptionDTO] {
        syncableItems(ids: nil, sinceEpochSeconds: sinceEpochSeconds)
    }

    public func syncableItems(ids: Set<String>?, sinceEpochSeconds: Double? = nil) -> [CloudTranscriptionDTO] {
        let formatter = Self.isoFormatter()
        let normalizedIDs = ids.map { Set($0.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }) }
        lock.lock()
        let all = loadLocked()
        lock.unlock()
        return all.compactMap { item in
            guard UUID(uuidString: item.id) != nil else { return nil }
            let lowerID = item.id.lowercased()
            if let normalizedIDs, !normalizedIDs.contains(lowerID) {
                return nil
            }
            let updatedAt = item.updatedAtEpochSeconds ?? item.timestampEpochSeconds
            if normalizedIDs == nil, let sinceEpochSeconds, updatedAt < sinceEpochSeconds {
                return nil
            }
            return CloudTranscriptionDTO(
                id: lowerID,
                sourceRecordId: nil,
                text: item.text,
                recordedAt: formatter.string(from: Date(timeIntervalSince1970: item.timestampEpochSeconds)),
                modelName: item.modelName ?? "Parakeet Ultra",
                durationSeconds: item.durationSeconds,
                processingMs: item.processingMs,
                targetAppName: item.sourceApp,
                origin: item.origin ?? "mobile",
                deviceName: item.deviceName,
                devicePlatform: item.devicePlatform ?? "ios",
                speakerNames: nil,
                updatedAt: formatter.string(from: Date(timeIntervalSince1970: updatedAt)),
                deletedAt: item.deletedAtEpochSeconds.map { formatter.string(from: Date(timeIntervalSince1970: $0)) }
            )
        }
    }

    private func retainingPending(_ items: [TranscriptionHistoryItem], ids: Set<String>) -> [TranscriptionHistoryItem] {
        guard items.count > maxItems else { return items }
        return Array(items.prefix(maxItems)) + items.dropFirst(maxItems).filter { ids.contains($0.id.lowercased()) }
    }

    public func applyRemoteItems(_ remoteItems: [CloudTranscriptionDTO], preservingIDs: Set<String> = []) {
        guard !remoteItems.isEmpty else { return }
        let mapped: [TranscriptionHistoryItem] = remoteItems.compactMap { remote in
            guard let recorded = Self.parseISO(remote.recordedAt) else { return nil }
            let updated = Self.parseISO(remote.updatedAt) ?? recorded
            let deleted = remote.deletedAt.flatMap(Self.parseISO)
            return TranscriptionHistoryItem(
                id: remote.id,
                text: remote.text,
                timestampEpochSeconds: recorded.timeIntervalSince1970,
                durationSeconds: remote.durationSeconds,
                processingMs: remote.processingMs,
                sourceApp: remote.targetAppName,
                modelName: remote.modelName,
                origin: remote.origin,
                deviceName: remote.deviceName,
                devicePlatform: remote.devicePlatform,
                updatedAtEpochSeconds: updated.timeIntervalSince1970,
                deletedAtEpochSeconds: deleted?.timeIntervalSince1970
            )
        }
        guard !mapped.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        let existing = loadLocked()
        let merged = Self.mergeUniqueNewestFirst(existing: existing, incoming: mapped)
        saveLocked(retainingPending(merged, ids: preservingIDs))
    }

    public func clearAll() {
        lock.lock()
        defer { lock.unlock() }
        saveLocked([])
    }

    private static func isoFormatter() -> ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }

    private static func parseISO(_ raw: String) -> Date? {
        if let d = isoFormatter().date(from: raw) { return d }
        return ISO8601DateFormatter().date(from: raw)
    }

    public func seedFromLastTextIfEmpty(_ lastText: String?, latencyMs: Int? = nil) {
        guard let raw = lastText?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return
        }
        lock.lock()
        defer { lock.unlock() }
        // Evita decodificar o JSON inteiro (até 500 itens) na abertura do teclado quando já há registros salvos.
        if fileHasNonEmptyPayloadLocked() {
            return
        }
        guard loadLocked().isEmpty else { return }
        let seeded = TranscriptionHistoryItem(
            id: "seed-last",
            text: raw,
            timestampEpochSeconds: Date().timeIntervalSince1970,
            durationSeconds: nil,
            processingMs: latencyMs,
            sourceApp: nil
        )
        saveLocked([seeded])
    }

    public func page(offset: Int, limit: Int) -> TranscriptionHistoryPage {
        let safeOffset = max(0, offset)
        let safeLimit = max(1, limit)
        lock.lock()
        let all = loadLocked()
            .filter { $0.deletedAtEpochSeconds == nil }
            .sorted { $0.timestampEpochSeconds > $1.timestampEpochSeconds }
        lock.unlock()

        let total = all.count
        let start = min(safeOffset, total)
        let end = min(start + safeLimit, total)
        return TranscriptionHistoryPage(
            items: Array(all[start..<end]),
            hasMore: end < total,
            total: total
        )
    }

    public static func mergeUniqueNewestFirst(
        existing: [TranscriptionHistoryItem],
        incoming: [TranscriptionHistoryItem]
    ) -> [TranscriptionHistoryItem] {
        let estimatedCount = existing.count + incoming.count
        var result: [TranscriptionHistoryItem] = []
        result.reserveCapacity(estimatedCount)
        var norms: [String] = []
        norms.reserveCapacity(estimatedCount)
        var idToIndex: [String: Int] = [:]
        idToIndex.reserveCapacity(estimatedCount)
        var normToIndices: [String: [Int]] = [:]
        normToIndices.reserveCapacity(estimatedCount)

        func process(_ candidate: TranscriptionHistoryItem) {
            let candidateNorm = normalizeForDedup(candidate.text)
            if candidateNorm.isEmpty && candidate.deletedAtEpochSeconds == nil { return }

            let candidateIDKey = candidate.id.lowercased()
            var dupIndex = idToIndex[candidateIDKey]
            if dupIndex == nil, candidate.deletedAtEpochSeconds == nil,
               !candidateNorm.isEmpty, let indices = normToIndices[candidateNorm] {
                for idx in indices {
                    if let currentDup = dupIndex, idx >= currentDup {
                        break
                    }
                    if result[idx].deletedAtEpochSeconds == nil,
                       abs(result[idx].timestampEpochSeconds - candidate.timestampEpochSeconds) <= 15.0 {
                        dupIndex = idx
                        break
                    }
                }
            }

            if let idx = dupIndex {
                let previous = result[idx]
                let previousIDKey = previous.id.lowercased()
                let previousNorm = norms[idx]
                let chosen = preferRicherItem(previous, candidate)
                result[idx] = chosen

                let chosenIDKey = chosen.id.lowercased()
                if chosenIDKey != previousIDKey {
                    if idToIndex[previousIDKey] == idx {
                        idToIndex.removeValue(forKey: previousIDKey)
                    }
                    idToIndex[chosenIDKey] = idx
                }

                let chosenNorm = normalizeForDedup(chosen.text)
                if chosenNorm != previousNorm {
                    if !previousNorm.isEmpty, var list = normToIndices[previousNorm] {
                        list.removeAll { $0 == idx }
                        if list.isEmpty {
                            normToIndices.removeValue(forKey: previousNorm)
                        } else {
                            normToIndices[previousNorm] = list
                        }
                    }
                    norms[idx] = chosenNorm
                    if !chosenNorm.isEmpty {
                        var list = normToIndices[chosenNorm] ?? []
                        if let insertPos = list.firstIndex(where: { $0 > idx }) {
                            list.insert(idx, at: insertPos)
                        } else {
                            list.append(idx)
                        }
                        normToIndices[chosenNorm] = list
                    }
                }
            } else {
                let newIndex = result.count
                result.append(candidate)
                norms.append(candidateNorm)
                idToIndex[candidateIDKey] = newIndex
                if !candidateNorm.isEmpty {
                    normToIndices[candidateNorm, default: []].append(newIndex)
                }
            }
        }

        for candidate in existing {
            process(candidate)
        }
        for candidate in incoming {
            process(candidate)
        }

        return result.sorted { lhs, rhs in
            if lhs.timestampEpochSeconds != rhs.timestampEpochSeconds {
                return lhs.timestampEpochSeconds > rhs.timestampEpochSeconds
            }
            return lhs.id < rhs.id
        }
    }

    private static func normalizeForDedup(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .lowercased()
    }

    private static func preferRicherItem(
        _ a: TranscriptionHistoryItem,
        _ b: TranscriptionHistoryItem
    ) -> TranscriptionHistoryItem {
        let updatedA = a.updatedAtEpochSeconds ?? a.timestampEpochSeconds
        let updatedB = b.updatedAtEpochSeconds ?? b.timestampEpochSeconds
        if a.id.caseInsensitiveCompare(b.id) == .orderedSame {
            if updatedA != updatedB { return updatedA > updatedB ? a : b }
            if a.deletedAtEpochSeconds != nil { return a }
            if b.deletedAtEpochSeconds != nil { return b }
        }
        let scoreA = (a.processingMs != nil ? 2 : 0) + (a.durationSeconds != nil ? 1 : 0) + (a.sourceApp != nil ? 1 : 0)
        let scoreB = (b.processingMs != nil ? 2 : 0) + (b.durationSeconds != nil ? 1 : 0) + (b.sourceApp != nil ? 1 : 0)
        if scoreB >= scoreA {
            return b
        }
        return a
    }

    private func fileStampLocked() -> (modified: Date?, size: Int) {
        guard let url = fileURL,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return (nil, 0)
        }
        let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
        let modified = attrs[.modificationDate] as? Date
        return (modified, size)
    }

    private func fileHasNonEmptyPayloadLocked() -> Bool {
        // Array JSON vazio ("[]") ocupa 2 bytes; acima de 4 bytes já contém registros serializados.
        return fileStampLocked().size > 4
    }

    private func loadLocked() -> [TranscriptionHistoryItem] {
        autoreleasepool {
            guard let url = fileURL,
                  let data = try? Data(contentsOf: url),
                  !data.isEmpty,
                  let decoded = try? decoder.decode([TranscriptionHistoryItem].self, from: data)
            else {
                return []
            }
            return decoded
        }
    }

    private func saveLocked(_ items: [TranscriptionHistoryItem]) {
        autoreleasepool {
            guard let url = fileURL else { return }
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            guard let data = try? encoder.encode(items) else { return }
            do {
                try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                cachedHasItems = items.contains { $0.deletedAtEpochSeconds == nil }
                cachedFileStamp = fileStampLocked()
            } catch {
                // Falha pontual em disco não interrompe fluxo do teclado.
            }
        }
    }
}
