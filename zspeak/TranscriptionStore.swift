import Foundation
import os.log

/// Camada de persistência para histórico de transcrições.
@Observable
@MainActor
final class TranscriptionStore {
    /// Janela de retenção de tombstones de exclusão (30 dias) antes da compactação.
    static let tombstoneRetentionInterval: TimeInterval = 30 * 24 * 60 * 60

    var records: [TranscriptionRecord] = [] {
        didSet { invalidateLookupCache() }
    }

    var onLocalMutation: (@MainActor () -> Void)?

    private var deletedTombstones: [TranscriptionRecord] = []

    /// Nomes de arquivos WAV preservados explicitamente durante troca de conta / logout (`401`).
    /// `cleanupOrphanAudioFiles()` nunca apaga arquivos listados aqui, respeitando a garantia
    /// de `AccountPage.swift` de que áudios locais não são apagados ao sair da conta.
    private var preservedAudioFileNames: Set<String> = []

    /// Quantidade atual de tombstones retidos para sincronização.
    var tombstoneCount: Int { deletedTombstones.count }

    /// Quantidade de arquivos WAV preservados em disco após troca de conta / logout.
    var preservedAudioFileCount: Int { preservedAudioFileNames.count }

    /// Cache do lookup O(1) por ID. Invalidado automaticamente quando `records` muda.
    @ObservationIgnored
    private var _cachedRecordsByID: [UUID: TranscriptionRecord]?

    /// Lookup O(1) por ID. Cacheado; rebuild sob demanda após mutação de `records`.
    var recordsByID: [UUID: TranscriptionRecord] {
        if let cached = _cachedRecordsByID { return cached }
        let built = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
        _cachedRecordsByID = built
        return built
    }

    private func invalidateLookupCache() {
        _cachedRecordsByID = nil
    }

    private let appSupportDir: URL
    private let audioDir: URL
    private let historyFile: URL

    /// Defaults de onde os limites de retenção são lidos (injetável para testes).
    @ObservationIgnored
    private let userDefaults: UserDefaults

    /// Fila serial dedicada a encode + I/O. Fora da main thread.
    @ObservationIgnored
    private let persistQueue: DispatchQueue

    /// - Parameter applyMaintenanceOnLoad: quando true (app em produção), aplica
    ///   retenção de texto/WAV, compacta tombstones e remove WAVs órfãos não preservados.
    ///   Leitores externos do diretório de produção DEVEM passar false.
    init(applyMaintenanceOnLoad: Bool = true) {
        let base = SafePath.firstURL(for: .applicationSupportDirectory)
        let defaultBase = base.appendingPathComponent("zspeak", isDirectory: true)
        appSupportDir = defaultBase
        audioDir = defaultBase.appendingPathComponent("audio", isDirectory: true)
        historyFile = defaultBase.appendingPathComponent("history.json")
        userDefaults = .standard
        persistQueue = StorePersistQueue.shared(forFileAt: historyFile)
        try? FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        records = loadRecords()
        if applyMaintenanceOnLoad {
            let compacted = compactDeletedTombstones()
            let pruned = applyRetentionLimitReturningChanged()
            if compacted > 0 && !pruned {
                saveJSON()
            }
            cleanupOrphanAudioFiles()
        }
    }

    init(baseDirectory: URL, userDefaults: UserDefaults = .standard) {
        appSupportDir = baseDirectory
        audioDir = baseDirectory.appendingPathComponent("audio", isDirectory: true)
        historyFile = baseDirectory.appendingPathComponent("history.json")
        self.userDefaults = userDefaults
        persistQueue = StorePersistQueue.shared(forFileAt: historyFile)

        try? FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)

        records = loadRecords()
        let compacted = compactDeletedTombstones()
        let pruned = applyRetentionLimitReturningChanged()
        if compacted > 0 && !pruned {
            saveJSON()
        }
        cleanupOrphanAudioFiles()
    }

    // MARK: - API pública

    /// Adiciona um registro de transcrição e salva o áudio como WAV.
    /// Retorna o UUID gerado para que o caller possa linkar correções LLM ao registro original.
    @discardableResult
    func addRecord(
        text: String,
        modelName: String,
        duration: TimeInterval,
        targetAppName: String?,
        samples: [Float]?,
        sourceRecordID: UUID? = nil,
        origin: TranscriptionOrigin = .local,
        deviceName: String? = nil,
        devicePlatform: String? = nil
    ) -> UUID {
        let id = UUID()
        var audioFileName: String? = nil

        if let samples, !samples.isEmpty {
            let fileName = "\(id.uuidString).wav"
            enqueueSaveWAV(samples: samples, fileName: fileName)
            audioFileName = fileName
        }

        let now = Date()
        let record = TranscriptionRecord(
            id: id,
            text: text,
            timestamp: now,
            modelName: modelName,
            duration: duration,
            processingMs: nil,
            targetAppName: targetAppName,
            audioFileName: audioFileName,
            sourceRecordID: sourceRecordID,
            origin: origin,
            deviceName: deviceName ?? (origin == .local ? Host.current().localizedName : nil),
            devicePlatform: devicePlatform ?? (origin == .local ? "macos" : nil),
            updatedAt: now,
            deletedAt: nil
        )

        records.insert(record, at: 0)
        _ = pruneExcessRecords()
        _ = pruneExcessAudioFiles()
        saveJSON()
        onLocalMutation?()
        return id
    }

    // MARK: - Retenção desacoplada (Texto em history.json vs WAVs em audio/)

    /// Limite efetivo de registros de texto mantidos em `history.json` (0 = ilimitado, padrão = 1000).
    var retentionLimit: Int {
        guard userDefaults.object(forKey: TranscriptionStoreRetention.limitKey) != nil else {
            return TranscriptionStoreRetention.defaultLimit
        }
        return userDefaults.integer(forKey: TranscriptionStoreRetention.limitKey)
    }

    /// Limite efetivo de arquivos WAV mantidos em `audio/` (0 = ilimitado, padrão = 100).
    /// Desacoplado de `retentionLimit`: registros de texto mais antigos permanecem no histórico
    /// mesmo depois de seus arquivos WAV serem rotacionados para economizar disco.
    var audioRetentionLimit: Int {
        guard userDefaults.object(forKey: TranscriptionStoreRetention.audioLimitKey) != nil else {
            return TranscriptionStoreRetention.defaultAudioLimit
        }
        return userDefaults.integer(forKey: TranscriptionStoreRetention.audioLimitKey)
    }

    /// Aplica os limites de retenção (texto + áudio) imediatamente e persiste se algo mudou.
    func applyRetentionLimit() {
        _ = applyRetentionLimitReturningChanged()
    }

    @discardableResult
    private func applyRetentionLimitReturningChanged() -> Bool {
        let textPruned = pruneExcessRecords()
        let audioPruned = pruneExcessAudioFiles()
        if textPruned || audioPruned {
            saveJSON()
            return true
        }
        return false
    }

    /// Remove os registros de texto além de `retentionLimit` e seus respectivos WAVs.
    @discardableResult
    private func pruneExcessRecords() -> Bool {
        let limit = retentionLimit
        guard limit > 0, records.count > limit else { return false }

        let excess = Array(records[limit...])
        records.removeSubrange(limit...)

        let urls = excess.compactMap(\.audioFileName).map { audioDir.appendingPathComponent($0) }
        if !urls.isEmpty {
            persistQueue.async {
                for url in urls {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
        return true
    }

    /// Rotaciona os arquivos WAV em `audio/` mantendo apenas os últimos `audioRetentionLimit`
    /// áudios mais recentes, sem descartar os registros de texto correspondentes.
    @discardableResult
    private func pruneExcessAudioFiles() -> Bool {
        let limit = audioRetentionLimit
        guard limit > 0 else { return false }

        var keptAudioCount = 0
        var urlsToRemove: [URL] = []
        var mutated = false

        for idx in records.indices {
            guard let fileName = records[idx].audioFileName else { continue }
            if keptAudioCount < limit {
                keptAudioCount += 1
            } else {
                urlsToRemove.append(audioDir.appendingPathComponent(fileName))
                records[idx].audioFileName = nil
                mutated = true
            }
        }

        if !urlsToRemove.isEmpty {
            persistQueue.async {
                for url in urlsToRemove {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
        return mutated
    }

    /// Remove tombstones de exclusão com mais de 30 dias para evitar crescimento infinito do JSON.
    @discardableResult
    func compactDeletedTombstones(referenceDate: Date = Date()) -> Int {
        let cutoff = referenceDate.addingTimeInterval(-Self.tombstoneRetentionInterval)
        let before = deletedTombstones.count
        deletedTombstones.removeAll { tombstone in
            let timestamp = tombstone.deletedAt ?? tombstone.updatedAt
            return timestamp < cutoff
        }
        return before - deletedTombstones.count
    }

    /// Remove WAVs órfãos (sem registro no histórico E fora de `preservedAudioFileNames`).
    private func cleanupOrphanAudioFiles() {
        let referenced = Set(records.compactMap(\.audioFileName)).union(preservedAudioFileNames)
        let dir = audioDir
        persistQueue.async {
            let fm = FileManager.default
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
            for url in files
            where url.pathExtension.lowercased() == "wav" && !referenced.contains(url.lastPathComponent) {
                try? fm.removeItem(at: url)
            }
        }
    }

    /// Atualiza o map de nomes de speakers de um registro existente.
    func updateSpeakerNames(recordID: UUID, names: [String: String]) {
        guard let idx = records.firstIndex(where: { $0.id == recordID }) else { return }
        records[idx].speakerNames = names
        records[idx].updatedAt = Date()
        saveJSON()
        onLocalMutation?()
    }

    /// Remove um registro e seu arquivo de áudio.
    func deleteRecord(_ record: TranscriptionRecord) {
        let now = Date()
        var tombstone = record
        tombstone.updatedAt = now
        tombstone.deletedAt = now
        deletedTombstones.removeAll { $0.id == record.id }
        deletedTombstones.append(tombstone)
        _ = compactDeletedTombstones(referenceDate: now)

        records.removeAll { $0.id == record.id }

        if let fileName = record.audioFileName {
            preservedAudioFileNames.remove(fileName)
            let fileURL = audioDir.appendingPathComponent(fileName)
            try? FileManager.default.removeItem(at: fileURL)
        }

        saveJSON()
        onLocalMutation?()
    }

    func syncableRecords(since: Date? = nil) -> [MacCloudTranscriptionDTO] {
        let combined = records + deletedTombstones
        return combined
            .filter { record in
                guard let since else { return true }
                return record.updatedAt >= since
            }
            .map { record in
                MacCloudTranscriptionDTO(
                    id: record.id.uuidString.lowercased(),
                    sourceRecordId: record.sourceRecordID?.uuidString.lowercased(),
                    text: record.text,
                    recordedAt: CloudISO8601.string(from: record.timestamp),
                    modelName: record.modelName,
                    durationSeconds: record.duration,
                    processingMs: record.processingMs,
                    targetAppName: record.targetAppName,
                    origin: record.origin.rawValue,
                    deviceName: record.deviceName,
                    devicePlatform: record.devicePlatform,
                    speakerNames: record.speakerNames,
                    updatedAt: CloudISO8601.string(from: record.updatedAt),
                    deletedAt: record.deletedAt.map { CloudISO8601.string(from: $0) }
                )
            }
    }

    @discardableResult
    func applyRemoteRecords(_ remoteItems: [MacCloudTranscriptionDTO]) -> Bool {
        guard !remoteItems.isEmpty else { return false }
        var changed = false

        for remote in remoteItems {
            guard let remoteID = UUID(uuidString: remote.id) else { continue }
            let recordedAt = CloudISO8601.parse(remote.recordedAt) ?? Date()
            let updatedAt = CloudISO8601.parse(remote.updatedAt) ?? recordedAt
            let deletedAt = remote.deletedAt.flatMap(CloudISO8601.parse)

            if let deletedAt {
                if let existingIdx = records.firstIndex(where: { $0.id == remoteID }) {
                    if updatedAt >= records[existingIdx].updatedAt {
                        let existing = records.remove(at: existingIdx)
                        if let fileName = existing.audioFileName {
                            preservedAudioFileNames.remove(fileName)
                            try? FileManager.default.removeItem(at: audioDir.appendingPathComponent(fileName))
                        }
                        changed = true
                    } else {
                        continue
                    }
                }
                let tomb = TranscriptionRecord(
                    id: remoteID,
                    text: remote.text,
                    timestamp: recordedAt,
                    modelName: remote.modelName,
                    duration: remote.durationSeconds ?? 0,
                    processingMs: remote.processingMs,
                    targetAppName: remote.targetAppName,
                    audioFileName: nil,
                    sourceRecordID: remote.sourceRecordId.flatMap(UUID.init(uuidString:)),
                    speakerNames: remote.speakerNames,
                    origin: TranscriptionOrigin(rawValue: remote.origin) ?? .local,
                    deviceName: remote.deviceName,
                    devicePlatform: remote.devicePlatform,
                    updatedAt: updatedAt,
                    deletedAt: deletedAt
                )
                if let tombIdx = deletedTombstones.firstIndex(where: { $0.id == remoteID }) {
                    if updatedAt >= deletedTombstones[tombIdx].updatedAt {
                        deletedTombstones[tombIdx] = tomb
                        changed = true
                    }
                } else {
                    deletedTombstones.append(tomb)
                    changed = true
                }
                continue
            }

            if let existingIdx = records.firstIndex(where: { $0.id == remoteID }) {
                let existing = records[existingIdx]
                if updatedAt > existing.updatedAt {
                    records[existingIdx] = TranscriptionRecord(
                        id: remoteID,
                        text: remote.text,
                        timestamp: recordedAt,
                        modelName: remote.modelName,
                        duration: remote.durationSeconds ?? existing.duration,
                        processingMs: remote.processingMs ?? existing.processingMs,
                        targetAppName: remote.targetAppName,
                        audioFileName: existing.audioFileName,
                        sourceRecordID: remote.sourceRecordId.flatMap(UUID.init(uuidString:)),
                        speakerNames: remote.speakerNames ?? existing.speakerNames,
                        origin: TranscriptionOrigin(rawValue: remote.origin) ?? existing.origin,
                        deviceName: remote.deviceName ?? existing.deviceName,
                        devicePlatform: remote.devicePlatform ?? existing.devicePlatform,
                        updatedAt: updatedAt,
                        deletedAt: nil
                    )
                    changed = true
                }
            } else {
                // Se havia um WAV local preservado com o mesmo ID, reconecta automaticamente
                let candidateFileName = "\(remoteID.uuidString).wav"
                let restoredAudioFileName: String?
                if preservedAudioFileNames.contains(candidateFileName),
                   FileManager.default.fileExists(atPath: audioDir.appendingPathComponent(candidateFileName).path) {
                    restoredAudioFileName = candidateFileName
                    preservedAudioFileNames.remove(candidateFileName)
                } else {
                    restoredAudioFileName = nil
                }

                let inserted = TranscriptionRecord(
                    id: remoteID,
                    text: remote.text,
                    timestamp: recordedAt,
                    modelName: remote.modelName,
                    duration: remote.durationSeconds ?? 0,
                    processingMs: remote.processingMs,
                    targetAppName: remote.targetAppName,
                    audioFileName: restoredAudioFileName,
                    sourceRecordID: remote.sourceRecordId.flatMap(UUID.init(uuidString:)),
                    speakerNames: remote.speakerNames,
                    origin: TranscriptionOrigin(rawValue: remote.origin) ?? .mobile,
                    deviceName: remote.deviceName,
                    devicePlatform: remote.devicePlatform,
                    updatedAt: updatedAt,
                    deletedAt: nil
                )
                records.append(inserted)
                changed = true
            }
            deletedTombstones.removeAll { $0.id == remoteID }
        }

        if compactDeletedTombstones() > 0 {
            changed = true
        }

        if changed {
            records.sort { $0.timestamp > $1.timestamp }
            _ = pruneExcessRecords()
            _ = pruneExcessAudioFiles()
            saveJSON()
        }
        return changed
    }

    /// Limpa o histórico em memória/JSON na troca de conta ou logout/`401`.
    ///
    /// Por padrão (`preserveAudioFiles: true`), preserva todos os WAVs locais em `audio/`
    /// registrando-os em `preservedAudioFileNames` para que nem o logout imediato nem o
    /// `cleanupOrphanAudioFiles()` em reinicializações futuras apaguem arquivos de áudio locais
    /// (respeitando `AccountPage.swift:64`).
    func resetForAccountSwitch(preserveAudioFiles: Bool = true) {
        if preserveAudioFiles {
            // Drena gravações de WAV pendentes para catalogar todos os arquivos existentes
            persistQueue.sync { }
            for fileName in records.compactMap(\.audioFileName) {
                preservedAudioFileNames.insert(fileName)
            }
            if let existingFiles = try? FileManager.default.contentsOfDirectory(
                at: audioDir,
                includingPropertiesForKeys: nil
            ) {
                for url in existingFiles where url.pathExtension.lowercased() == "wav" {
                    preservedAudioFileNames.insert(url.lastPathComponent)
                }
            }
        } else {
            let urls = records.compactMap(\.audioFileName).map { audioDir.appendingPathComponent($0) }
            preservedAudioFileNames.removeAll()
            if !urls.isEmpty {
                persistQueue.async {
                    for url in urls {
                        try? FileManager.default.removeItem(at: url)
                    }
                }
            }
        }

        records.removeAll()
        deletedTombstones.removeAll()
        saveJSON()
    }

    /// Retorna URL do arquivo WAV se existir.
    func audioURL(for record: TranscriptionRecord) -> URL? {
        guard let fileName = record.audioFileName else { return nil }
        persistQueue.sync { }
        let url = audioDir.appendingPathComponent(fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: - Persistência JSON

    /// Envelope versionado em disco: `{ schemaVersion: 1, records: [...], tombstones?: [...], preservedAudioFiles?: [...] }`.
    fileprivate struct Envelope: Codable {
        let schemaVersion: Int
        let records: [TranscriptionRecord]
        let tombstones: [TranscriptionRecord]?
        let preservedAudioFiles: [String]?
    }

    /// Captura snapshot no main e enfileira encode+write no background.
    private func saveJSON() {
        let snapshot = records
        let tombstoneSnapshot = deletedTombstones
        let preservedSnapshot = preservedAudioFileNames.sorted()
        let file = historyFile

        persistQueue.async {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

            let envelope = Envelope(
                schemaVersion: TranscriptionStoreSchema.currentVersion,
                records: snapshot,
                tombstones: tombstoneSnapshot.isEmpty ? nil : tombstoneSnapshot,
                preservedAudioFiles: preservedSnapshot.isEmpty ? nil : preservedSnapshot
            )

            guard let data = try? encoder.encode(envelope) else { return }
            try? data.write(to: file, options: .atomic)
        }
    }

    private func loadRecords() -> [TranscriptionRecord] {
        persistQueue.sync { }

        guard FileManager.default.fileExists(atPath: historyFile.path) else {
            return []
        }

        let data: Data
        do {
            data = try Data(contentsOf: historyFile)
        } catch {
            StoreLog.shared.log("TranscriptionStore: falha ao ler \(historyFile.lastPathComponent): \(error)")
            return []
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        if let envelope = try? decoder.decode(Envelope.self, from: data) {
            if envelope.schemaVersion == TranscriptionStoreSchema.currentVersion {
                deletedTombstones = envelope.tombstones ?? []
                preservedAudioFileNames = Set(envelope.preservedAudioFiles ?? [])
                return envelope.records.filter { $0.deletedAt == nil }.sorted { $0.timestamp > $1.timestamp }
            }
            StoreLog.shared.log("TranscriptionStore: schemaVersion desconhecida \(envelope.schemaVersion); fazendo backup e começando vazio")
            StoreLog.shared.backup(fileURL: historyFile)
            return []
        }

        if let legacy = try? decoder.decode([TranscriptionRecord].self, from: data) {
            return legacy.sorted { $0.timestamp > $1.timestamp }
        }

        StoreLog.shared.log("TranscriptionStore: JSON malformado em \(historyFile.lastPathComponent); fazendo backup")
        StoreLog.shared.backup(fileURL: historyFile)
        return []
    }

    // MARK: - WAV

    private func enqueueSaveWAV(samples: [Float], fileName: String) {
        let url = audioDir.appendingPathComponent(fileName)
        persistQueue.async {
            let data = encodeWAV(samples: samples)
            try? data.write(to: url, options: .atomic)
        }
    }
}

// MARK: - Constants / schema

/// Versão corrente do schema persistido de `TranscriptionStore`.
enum TranscriptionStoreSchema {
    static let currentVersion = 1
}

/// Configuração de retenção do histórico (texto em `history.json` desacoplado dos WAVs em `audio/`).
enum TranscriptionStoreRetention {
    /// Limite de registros de texto mantidos em `history.json`.
    static let limitKey = "historyRetentionLimit"
    /// Padrão: 1.000 registros de texto leves (meses de histórico).
    static let defaultLimit = 1000
    /// Opções de retenção de texto expostas na UI (0 = ilimitado).
    static let options: [Int] = [200, 500, 1000, 2500, 0]

    /// Limite de arquivos WAV mantidos em `audio/` (desacoplado dos registros de texto).
    static let audioLimitKey = "historyAudioRetentionLimit"
    /// Padrão: últimos 100 WAVs (~40 MB).
    static let defaultAudioLimit = 100
    /// Opções de retenção de áudio expostas na UI (0 = ilimitado).
    static let audioOptions: [Int] = [50, 100, 200, 500, 0]

    static func label(for limit: Int) -> String {
        limit == 0 ? "Ilimitado" : "\(limit) transcrições"
    }

    static func audioLabel(for limit: Int) -> String {
        limit == 0 ? "Ilimitado" : "\(limit) áudios"
    }
}

/// Codifica samples Float 16kHz mono como WAV PCM 16-bit. Pure, safe off-main.
fileprivate func encodeWAV(samples: [Float]) -> Data {
    let sampleRate: UInt32 = 16000
    let numChannels: UInt16 = 1
    let bitsPerSample: UInt16 = 16
    let bytesPerSample = bitsPerSample / 8
    let dataSize = UInt32(samples.count) * UInt32(bytesPerSample)
    let fileSize = 36 + dataSize

    var header = Data()

    // RIFF header
    header.append(contentsOf: "RIFF".utf8)
    header.append(littleEndian: fileSize)
    header.append(contentsOf: "WAVE".utf8)

    // fmt chunk
    header.append(contentsOf: "fmt ".utf8)
    header.append(littleEndian: UInt32(16))
    header.append(littleEndian: UInt16(1))
    header.append(littleEndian: numChannels)
    header.append(littleEndian: sampleRate)
    header.append(littleEndian: sampleRate * UInt32(numChannels) * UInt32(bytesPerSample))
    header.append(littleEndian: numChannels * bytesPerSample)
    header.append(littleEndian: bitsPerSample)

    // data chunk
    header.append(contentsOf: "data".utf8)
    header.append(littleEndian: dataSize)

    var pcmData = Data(capacity: Int(dataSize))
    for sample in samples {
        let clamped = max(-1.0, min(1.0, sample))
        let int16Value = Int16(clamped * 32767.0)
        pcmData.append(littleEndian: int16Value)
    }

    var fileData = header
    fileData.append(pcmData)
    return fileData
}

// MARK: - Registry de filas de persistência (uma por path)

enum StorePersistQueue {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var queues: [String: DispatchQueue] = [:]

    static func shared(forFileAt url: URL) -> DispatchQueue {
        let key = url.standardizedFileURL.path
        lock.lock()
        defer { lock.unlock() }
        if let existing = queues[key] {
            return existing
        }
        let q = DispatchQueue(label: "com.zspeak.Store.persist[\(key.hashValue)]", qos: .utility)
        queues[key] = q
        return q
    }
}

// MARK: - Logger compartilhado para falhas de persistência dos stores

final class StoreLog: @unchecked Sendable {
    static let shared = StoreLog()
    private let logger = Logger(subsystem: "com.zspeak", category: "Store")

    func log(_ message: String) {
        logger.error("\(message, privacy: .public)")
    }

    /// Renomeia `fileURL` para `<nome>.<ext>.bak-<timestamp>` preservando o arquivo
    /// corrompido antes de qualquer sobrescrita. Falhas de backup não propagam.
    func backup(fileURL: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else { return }
        let ts = Int(Date().timeIntervalSince1970)
        let backupURL = fileURL.appendingPathExtension("bak-\(ts)")
        do {
            try fm.moveItem(at: fileURL, to: backupURL)
            log("Backup criado: \(backupURL.lastPathComponent)")
        } catch {
            log("Falha ao criar backup de \(fileURL.lastPathComponent): \(error)")
        }
    }
}

// MARK: - Data helper para escrever little-endian

private extension Data {
    mutating func append<T: FixedWidthInteger>(littleEndian value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { self.append(contentsOf: $0) }
    }
}
