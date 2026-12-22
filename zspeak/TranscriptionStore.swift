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

    /// Um índice ilegível não é um histórico vazio. O arquivo original e os
    /// áudios ficam intocados até a recuperação e a próxima abertura.
    private(set) var requiresRecovery = false
    var historyDirectory: URL { appSupportDir }
    private(set) var pendingRemoteRetention: Int?

    private var deletedTombstones: [TranscriptionRecord] = []
    var trackPendingUploads = false
    private var pendingUploads: Set<UUID> = []
    private var deferredAudioRemoval: [URL] = []

    func protectPending(_ items: [MacCloudTranscriptionDTO]) {
        pendingUploads.formUnion(items.compactMap { UUID(uuidString: $0.id) })
    }

    /// Uma edição feita durante o envio continua protegida até a sua própria confirmação.
    func confirmUploaded(_ sent: [MacCloudTranscriptionDTO]) {
        guard !pendingUploads.isEmpty, !sent.isEmpty else { return }
        let before = pendingUploads.count
        let byID = Dictionary(sent.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        for current in syncableRecords() where byID[current.id] == current {
            if let id = UUID(uuidString: current.id) { pendingUploads.remove(id) }
        }
        if before != pendingUploads.count { saveJSON() }
    }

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

    /// Rastreia gravações e remoções de WAV em andamento para evitar `persistQueue.sync` no `@MainActor`
    /// quando o arquivo consultado não possui operação pendente na fila.
    @ObservationIgnored
    private let wavTracker = PendingWAVTracker()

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
        if applyMaintenanceOnLoad && !requiresRecovery {
            let compacted = compactDeletedTombstones()
            cleanupOrphanAudioFiles()
            let pruned = applyRetentionLimitReturningChanged()
            if compacted > 0 && !pruned {
                saveJSON()
            }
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
        guard !requiresRecovery else { return }
        let compacted = compactDeletedTombstones()
        cleanupOrphanAudioFiles()
        let pruned = applyRetentionLimitReturningChanged()
        if compacted > 0 && !pruned {
            saveJSON()
        }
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
        devicePlatform: String? = nil,
        localOnly: Bool = false
    ) -> UUID {
        let id = UUID()
        var audioFileName: String? = nil

        if !requiresRecovery, let samples, !samples.isEmpty {
            let fileName = "\(id.uuidString).wav"
            enqueueSaveWAV(samples: samples, fileName: fileName)
            audioFileName = fileName
        }

        // A transcrição derivada herda a privacidade da original, mesmo se
        // o registro de origem já saiu da lista durante uma operação longa.
        let keepLocal = localOnly || requiresRecovery || (sourceRecordID.map { source in
            recordsByID[source]?.localOnly ?? true
        } ?? false)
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
            deletedAt: nil,
            localOnly: keepLocal
        )

        records.insert(record, at: 0)
        if trackPendingUploads && !keepLocal { pendingUploads.insert(id) }
        guard !requiresRecovery else { return id }
        _ = pruneExcessRecords()
        _ = pruneExcessAudioFiles()
        saveJSON()
        if !keepLocal { onLocalMutation?() }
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

    struct RetentionChange: Equatable {
        let textLimit: Int
        let audioLimit: Int
        let textIDs: [UUID]
        let audioNames: [String]
        var requiresConfirmation: Bool { !textIDs.isEmpty || !audioNames.isEmpty }
    }

    func retentionImpact(text: Int? = nil, audio: Int? = nil) -> RetentionChange {
        let texts = text ?? retentionLimit
        let sounds = audio ?? audioRetentionLimit
        let kept = texts == 0 ? records.count : max(0, min(texts, records.count))
        let removed = records.dropFirst(kept).filter { !pendingUploads.contains($0.id) }
        let removedIDs = Set(removed.map(\.id))
        let remainingAudio = records.filter { !removedIDs.contains($0.id) && $0.audioFileName != nil }
        let excessAudio = sounds > 0 ? remainingAudio.dropFirst(sounds).compactMap {
            pendingUploads.contains($0.id) ? nil : $0.audioFileName
        } : []
        return RetentionChange(
            textLimit: texts, audioLimit: sounds,
            textIDs: removed.map(\.id),
            audioNames: removed.compactMap(\.audioFileName) + excessAudio
        )
    }

    /// Revalida os itens afetados caso o histórico mude com o diálogo aberto.
    @discardableResult
    func confirmRetention(_ choice: RetentionChange) -> Bool {
        guard !requiresRecovery, choice.textLimit >= 0, choice.audioLimit >= 0,
              retentionImpact(text: choice.textLimit, audio: choice.audioLimit) == choice else { return false }
        if choice.textLimit != retentionLimit {
            userDefaults.set(choice.textLimit, forKey: TranscriptionStoreRetention.limitKey)
            pendingRemoteRetention = nil
        }
        if choice.audioLimit != audioRetentionLimit {
            userDefaults.set(choice.audioLimit, forKey: TranscriptionStoreRetention.audioLimitKey)
        }
        applyRetentionLimit()
        return true
    }

    func receiveRemoteRetention(_ limit: Int) {
        guard !requiresRecovery, TranscriptionStoreRetention.options.contains(limit) else { return }
        let impact = retentionImpact(text: limit)
        if impact.requiresConfirmation {
            pendingRemoteRetention = limit
        } else {
            pendingRemoteRetention = nil
            confirmRetention(impact)
        }
    }

    func dismissRemoteRetention() { pendingRemoteRetention = nil }

    /// Aplica os limites de retenção (texto + áudio) imediatamente e persiste se algo mudou.
    func applyRetentionLimit() {
        _ = applyRetentionLimitReturningChanged()
    }

    @discardableResult
    private func applyRetentionLimitReturningChanged() -> Bool {
        guard !requiresRecovery else { return false }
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

        let excess = records.dropFirst(limit).filter { !pendingUploads.contains($0.id) }
        guard !excess.isEmpty else { return false }
        let removed = Set(excess.map(\.id))
        records.removeAll { removed.contains($0.id) }
        deferredAudioRemoval += excess.compactMap(\.audioFileName).map { audioDir.appendingPathComponent($0) }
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
                guard !pendingUploads.contains(records[idx].id) else { continue }
                urlsToRemove.append(audioDir.appendingPathComponent(fileName))
                records[idx].audioFileName = nil
                mutated = true
            }
        }

        deferredAudioRemoval += urlsToRemove
        return mutated
    }

    /// Remove tombstones de exclusão com mais de 30 dias para evitar crescimento infinito do JSON.
    @discardableResult
    func compactDeletedTombstones(referenceDate: Date = Date()) -> Int {
        let cutoff = referenceDate.addingTimeInterval(-Self.tombstoneRetentionInterval)
        let before = deletedTombstones.count
        deletedTombstones.removeAll { tombstone in
            let timestamp = tombstone.deletedAt ?? tombstone.updatedAt
            return timestamp < cutoff && !pendingUploads.contains(tombstone.id)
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
        if trackPendingUploads && !records[idx].localOnly { pendingUploads.insert(recordID) }
        saveJSON()
        if !records[idx].localOnly { onLocalMutation?() }
    }

    /// Remove um registro e seu arquivo de áudio.
    func deleteRecord(_ record: TranscriptionRecord) {
        guard !requiresRecovery, recordsByID[record.id] != nil else { return }
        let now = Date()
        var tombstone = record
        tombstone.updatedAt = now
        tombstone.deletedAt = now
        deletedTombstones.removeAll { $0.id == record.id }
        if !record.localOnly {
            deletedTombstones.append(tombstone)
            if trackPendingUploads { pendingUploads.insert(record.id) }
        }
        _ = compactDeletedTombstones(referenceDate: now)

        records.removeAll { $0.id == record.id }

        if let fileName = record.audioFileName {
            preservedAudioFileNames.remove(fileName)
            deferredAudioRemoval.append(audioDir.appendingPathComponent(fileName))
        }

        saveJSON()
        if record.audioFileName != nil { persistQueue.sync { } }
        if !record.localOnly { onLocalMutation?() }
    }

    /// Versão assíncrona de `deleteRecord` que aguarda a persistência sem bloquear o `@MainActor`.
    func deleteRecordAsync(_ record: TranscriptionRecord) async {
        guard !requiresRecovery, recordsByID[record.id] != nil else { return }
        let now = Date()
        var tombstone = record
        tombstone.updatedAt = now
        tombstone.deletedAt = now
        deletedTombstones.removeAll { $0.id == record.id }
        if !record.localOnly {
            deletedTombstones.append(tombstone)
            if trackPendingUploads { pendingUploads.insert(record.id) }
        }
        _ = compactDeletedTombstones(referenceDate: now)

        records.removeAll { $0.id == record.id }

        if let fileName = record.audioFileName {
            preservedAudioFileNames.remove(fileName)
            deferredAudioRemoval.append(audioDir.appendingPathComponent(fileName))
        }

        saveJSON()
        if record.audioFileName != nil {
            await waitForPendingSavesAsync()
        }
        if !record.localOnly { onLocalMutation?() }
    }

    func syncableRecords(since: Date? = nil) -> [MacCloudTranscriptionDTO] {
        guard !requiresRecovery else { return [] }
        let combined = records + deletedTombstones
        return combined
            .filter { record in
                guard !record.localOnly else { return false }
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
        guard !requiresRecovery, !remoteItems.isEmpty else { return false }
        var changed = false

        let localIDs = Set(records.lazy.filter(\.localOnly).map(\.id))
        for remote in remoteItems {
            guard let remoteID = UUID(uuidString: remote.id) else { continue }
            guard let recordedAt = CloudISO8601.parse(remote.recordedAt),
                  let updatedAt = CloudISO8601.parse(remote.updatedAt),
                  !localIDs.contains(remoteID) else { continue }
            let deletedAt = remote.deletedAt.flatMap(CloudISO8601.parse)

            // Uma versão ativa antiga não pode desfazer a exclusão local
            // ainda não enviada. Em empate, a exclusão também prevalece.
            if deletedAt == nil {
                guard remote.deletedAt == nil else { continue }
                if let tomb = deletedTombstones.first(where: { $0.id == remoteID }),
                   updatedAt <= tomb.updatedAt { continue }
            }
            if let deletedAt {
                if let existingIdx = records.firstIndex(where: { $0.id == remoteID }) {
                    if updatedAt >= records[existingIdx].updatedAt {
                        let existing = records.remove(at: existingIdx)
                        if let fileName = existing.audioFileName {
                            preservedAudioFileNames.remove(fileName)
                            deferredAudioRemoval.append(audioDir.appendingPathComponent(fileName))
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

    /// Reassocia os arquivos privados somente ao reabrir a conta de origem.
    func restorePrivateRecords(_ saved: [TranscriptionRecord]) throws {
        guard !saved.isEmpty else { return }
        guard !requiresRecovery, Self.validRecords(saved), saved.allSatisfy(\.localOnly) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var known = Set(records.map(\.id))
        for record in saved where known.insert(record.id).inserted {
            if let name = record.audioFileName { preservedAudioFileNames.remove(name) }
            records.append(record)
        }
        records.sort { $0.timestamp > $1.timestamp }
        saveJSON()
        persistQueue.sync { }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let reloaded = try decoder.decode(Envelope.self, from: Data(contentsOf: historyFile))
        let privateIDs = Set(reloaded.records.lazy.filter(\.localOnly).map(\.id))
        guard saved.allSatisfy({ privateIDs.contains($0.id) }) else { throw CocoaError(.fileWriteUnknown) }
    }

    /// Limpa o histórico em memória/JSON na troca de conta ou logout/`401`.
    ///
    /// Por padrão (`preserveAudioFiles: true`), preserva todos os WAVs locais em `audio/`
    /// registrando-os em `preservedAudioFileNames` para que nem o logout imediato nem o
    /// `cleanupOrphanAudioFiles()` em reinicializações futuras apaguem arquivos de áudio locais
    /// (respeitando `AccountPage.swift:64`).
    func resetForAccountSwitch(preserveAudioFiles: Bool = true) {
        pendingRemoteRetention = nil
        guard !requiresRecovery else { records.removeAll(); return }
        if preserveAudioFiles {
            // Preserva imediatamente nomes em memória, pendentes de escrita e já existentes em disco
            // sem bloquear o @MainActor com `persistQueue.sync`.
            for fileName in records.compactMap(\.audioFileName) {
                preservedAudioFileNames.insert(fileName)
            }
            for fileName in wavTracker.pendingWriteNames() {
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
        pendingUploads.removeAll()
        trackPendingUploads = false
        saveJSON()
    }

    /// Retorna URL do arquivo WAV se existir.
    /// Evita `persistQueue.sync` no `@MainActor` quando não há gravação/remoção pendente para o arquivo.
    func audioURL(for record: TranscriptionRecord) -> URL? {
        guard let fileName = record.audioFileName else { return nil }
        if wavTracker.hasPendingOperation(for: fileName) {
            persistQueue.sync { }
        }
        let url = audioDir.appendingPathComponent(fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Resolve a URL do arquivo WAV aguardando operações pendentes fora do `@MainActor`.
    func audioURLAsync(for record: TranscriptionRecord) async -> URL? {
        guard let fileName = record.audioFileName else { return nil }
        let url = audioDir.appendingPathComponent(fileName)
        let hasPending = wavTracker.hasPendingOperation(for: fileName)
        let queue = hasPending ? persistQueue : DispatchQueue.global(qos: .userInitiated)
        return await withCheckedContinuation { continuation in
            queue.async {
                let resolved = FileManager.default.fileExists(atPath: url.path) ? url : nil
                continuation.resume(returning: resolved)
            }
        }
    }

    /// Aguarda operações enfileiradas de persistência sem bloquear o `@MainActor`.
    func waitForPendingSavesAsync() async {
        let queue = persistQueue
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume()
            }
        }
    }

    // MARK: - Persistência JSON

    /// Envelope versionado em disco: `{ schemaVersion: 1, records: [...], tombstones?: [...], preservedAudioFiles?: [...] }`.
    fileprivate struct Envelope: Codable {
        let schemaVersion: Int
        let records: [TranscriptionRecord]
        let tombstones: [TranscriptionRecord]?
        let preservedAudioFiles: [String]?
        let pendingUploads: [UUID]?
    }

    /// Captura snapshot no main e enfileira encode+write no background.
    private func saveJSON() {
        guard !requiresRecovery else { return }
        let snapshot = records
        let tombstoneSnapshot = deletedTombstones
        let preservedSnapshot = preservedAudioFileNames.sorted()
        let pending = Array(pendingUploads)
        let removals = deferredAudioRemoval
        let removalNames = removals.map(\.lastPathComponent)
        deferredAudioRemoval.removeAll()
        let file = historyFile
        let tracker = wavTracker
        if !removalNames.isEmpty {
            tracker.beginRemovals(removalNames)
        }

        persistQueue.async { [weak self] in
            defer {
                if !removalNames.isEmpty {
                    tracker.endRemovals(removalNames)
                }
            }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

            let envelope = Envelope(
                schemaVersion: TranscriptionStoreSchema.currentVersion,
                records: snapshot,
                tombstones: tombstoneSnapshot.isEmpty ? nil : tombstoneSnapshot,
                preservedAudioFiles: preservedSnapshot.isEmpty ? nil : preservedSnapshot,
                pendingUploads: pending.isEmpty ? nil : pending
            )

            do {
                let data = try encoder.encode(envelope)
                try data.write(to: file, options: .atomic)
                for url in removals { try? FileManager.default.removeItem(at: url) }
            } catch {
                StoreLog.shared.log("Falha ao gravar o histórico. Áudios preservados.")
                Task { @MainActor [weak self] in self?.requiresRecovery = true }
            }
        }
    }

    private func loadRecords() -> [TranscriptionRecord] {
        persistQueue.sync { }

        let fm = FileManager.default
        let data: Data
        do {
            data = try Data(contentsOf: historyFile)
        } catch {
            // Só é uma instalação nova se não há índice nem áudio anterior.
            if (error as? CocoaError)?.code == .fileReadNoSuchFile,
               let names = try? fm.contentsOfDirectory(atPath: audioDir.path),
               !names.contains(where: { $0.lowercased().hasSuffix(".wav") }) {
                return []
            }
            return protectHistory()
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let envelope = try? decoder.decode(Envelope.self, from: data) {
            guard envelope.schemaVersion == TranscriptionStoreSchema.currentVersion,
                  Self.validRecords(envelope.records) else { return protectHistory() }
            deletedTombstones = envelope.tombstones ?? []
            pendingUploads = Set(envelope.pendingUploads ?? [])
            preservedAudioFileNames = Set(envelope.preservedAudioFiles ?? [])
            return envelope.records.filter { $0.deletedAt == nil }.sorted { $0.timestamp > $1.timestamp }
        }
        if let legacy = try? decoder.decode([TranscriptionRecord].self, from: data), Self.validRecords(legacy) {
            return legacy.sorted { $0.timestamp > $1.timestamp }
        }
        return protectHistory()
    }

    private static func validRecords(_ records: [TranscriptionRecord]) -> Bool {
        var ids = Set<UUID>()
        return records.allSatisfy { record in
            guard ids.insert(record.id).inserted else { return false }
            guard let name = record.audioFileName else { return true }
            return !name.contains("/") && name.lowercased().hasSuffix(".wav")
        }
    }

    private func protectHistory() -> [TranscriptionRecord] {
        requiresRecovery = true
        StoreLog.shared.log("Histórico indisponível. Gravação do índice e limpeza de áudio suspensas.")
        return []
    }

    // MARK: - WAV

    private func enqueueSaveWAV(samples: [Float], fileName: String) {
        let url = audioDir.appendingPathComponent(fileName)
        let tracker = wavTracker
        tracker.beginWrite(fileName)
        persistQueue.async {
            defer { tracker.endWrite(fileName) }
            let data = Self.encodeWAV(samples: samples)
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Codifica samples Float 16kHz mono como WAV PCM 16-bit em buffer único contíguo.
    nonisolated static func encodeWAV(samples: [Float]) -> Data {
        let sampleRate: UInt32 = 16000
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let bytesPerSample = bitsPerSample / 8
        let dataSize = UInt32(samples.count) * UInt32(bytesPerSample)
        let fileSize = 36 + dataSize

        var fileData = Data(count: 44 + Int(dataSize))
        fileData.withUnsafeMutableBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }

            func writeASCII(_ text: StaticString, at offset: Int) {
                base.advanced(by: offset).copyMemory(from: text.utf8Start, byteCount: text.utf8CodeUnitCount)
            }
            func writeUInt32(_ value: UInt32, at offset: Int) {
                var le = value.littleEndian
                withUnsafeBytes(of: &le) { bytes in
                    if let src = bytes.baseAddress {
                        base.advanced(by: offset).copyMemory(from: src, byteCount: 4)
                    }
                }
            }
            func writeUInt16(_ value: UInt16, at offset: Int) {
                var le = value.littleEndian
                withUnsafeBytes(of: &le) { bytes in
                    if let src = bytes.baseAddress {
                        base.advanced(by: offset).copyMemory(from: src, byteCount: 2)
                    }
                }
            }

            // RIFF header
            writeASCII("RIFF", at: 0)
            writeUInt32(fileSize, at: 4)
            writeASCII("WAVE", at: 8)

            // fmt chunk
            writeASCII("fmt ", at: 12)
            writeUInt32(16, at: 16)
            writeUInt16(1, at: 20)
            writeUInt16(numChannels, at: 22)
            writeUInt32(sampleRate, at: 24)
            writeUInt32(sampleRate * UInt32(numChannels) * UInt32(bytesPerSample), at: 28)
            writeUInt16(numChannels * bytesPerSample, at: 32)
            writeUInt16(bitsPerSample, at: 34)

            // data chunk
            writeASCII("data", at: 36)
            writeUInt32(dataSize, at: 40)

            // PCM16 gravado direto no bloco final sem `append(littleEndian:)` amostra a amostra.
            let pcmBytes = rawBuffer.bindMemory(to: UInt8.self)
            samples.withUnsafeBufferPointer { sampleBuffer in
                var byteOffset = 44
                for index in 0..<sampleBuffer.count {
                    let sample = sampleBuffer[index]
                    let clamped = sample.isFinite ? max(-1.0, min(1.0, sample)) : 0
                    let raw = UInt16(bitPattern: Int16(clamped * 32767.0))
                    pcmBytes[byteOffset] = UInt8(truncatingIfNeeded: raw)
                    pcmBytes[byteOffset + 1] = UInt8(truncatingIfNeeded: raw >> 8)
                    byteOffset += 2
                }
            }
        }
        return fileData
    }
}

/// Rastreamento thread-safe de contadores de WAVs em escrita/remoção na `persistQueue`.
private final class PendingWAVTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var writes: [String: Int] = [:]
    private var removals: [String: Int] = [:]

    func beginWrite(_ fileName: String) {
        lock.withLock { writes[fileName, default: 0] += 1 }
    }

    func endWrite(_ fileName: String) {
        lock.withLock {
            guard let count = writes[fileName] else { return }
            if count <= 1 {
                writes.removeValue(forKey: fileName)
            } else {
                writes[fileName] = count - 1
            }
        }
    }

    func beginRemovals(_ fileNames: [String]) {
        lock.withLock {
            for name in fileNames {
                removals[name, default: 0] += 1
            }
        }
    }

    func endRemovals(_ fileNames: [String]) {
        lock.withLock {
            for name in fileNames {
                guard let count = removals[name] else { continue }
                if count <= 1 {
                    removals.removeValue(forKey: name)
                } else {
                    removals[name] = count - 1
                }
            }
        }
    }

    func hasPendingOperation(for fileName: String) -> Bool {
        lock.withLock {
            writes[fileName] != nil || removals[fileName] != nil
        }
    }

    func pendingWriteNames() -> [String] {
        lock.withLock { Array(writes.keys) }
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
