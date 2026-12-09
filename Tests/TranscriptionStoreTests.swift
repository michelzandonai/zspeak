import Foundation
import Testing
@testable import zspeak

@Suite("TranscriptionStore")
@MainActor
struct TranscriptionStoreTests {

    // MARK: - Helpers

    private func makeTmpDir() throws -> URL {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        return tmp
    }

    private func makeDefaults(limit: Int? = nil, audioLimit: Int? = nil) -> TestUserDefaults {
        let isolated = TestUserDefaults(prefix: "com.zspeak.tests.history")
        if let limit {
            isolated.defaults.set(limit, forKey: TranscriptionStoreRetention.limitKey)
        }
        if let audioLimit {
            isolated.defaults.set(audioLimit, forKey: TranscriptionStoreRetention.audioLimitKey)
        }
        return isolated
    }

    private func makeStore(in dir: URL, defaults: UserDefaults) -> TranscriptionStore {
        TranscriptionStore(baseDirectory: dir, userDefaults: defaults)
    }

    private func addRecord(to store: TranscriptionStore, text: String = "texto", samples: [Float]? = nil) {
        store.addRecord(
            text: text,
            modelName: "TestModel",
            duration: 1.0,
            targetAppName: nil,
            samples: samples
        )
    }

    // MARK: - Testes básicos

    @Test("addRecord insere no topo")
    func testAddRecordInsertsAtTop() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let isolated = makeDefaults()
        defer { isolated.cleanup() }

        let store = makeStore(in: tmpDir, defaults: isolated.defaults)
        addRecord(to: store, text: "primeiro")
        addRecord(to: store, text: "segundo")

        #expect(store.records.count == 2)
        #expect(store.records[0].text == "segundo")
        #expect(store.records[1].text == "primeiro")
    }

    @Test("deleteRecord remove registro")
    func testDeleteRecordRemovesEntry() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let isolated = makeDefaults()
        defer { isolated.cleanup() }

        let store = makeStore(in: tmpDir, defaults: isolated.defaults)
        addRecord(to: store, text: "para deletar")

        let record = try #require(store.records.first)
        store.deleteRecord(record)

        #expect(store.records.isEmpty)
    }

    @Test("deleteRecord apaga arquivo WAV")
    func testDeleteRecordRemovesWAVFile() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let isolated = makeDefaults()
        defer { isolated.cleanup() }

        let store = makeStore(in: tmpDir, defaults: isolated.defaults)
        let samples: [Float] = [0.1, 0.2, -0.1, 0.0]
        addRecord(to: store, samples: samples)

        let record = try #require(store.records.first)
        let wavURL = store.audioURL(for: record)
        #expect(wavURL != nil)

        store.deleteRecord(record)

        if let url = wavURL {
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
    }

    @Test("Persistência JSON round-trip")
    func testJSONPersistenceRoundTrip() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let isolated = makeDefaults()
        defer { isolated.cleanup() }

        let store1 = makeStore(in: tmpDir, defaults: isolated.defaults)
        addRecord(to: store1, text: "persistência")

        let store2 = makeStore(in: tmpDir, defaults: isolated.defaults)
        #expect(store2.records.count == 1)
        #expect(store2.records[0].text == "persistência")
    }

    @Test("audioURL retorna nil quando sem áudio")
    func testAudioURLNilWhenNoSamples() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let isolated = makeDefaults()
        defer { isolated.cleanup() }

        let store = makeStore(in: tmpDir, defaults: isolated.defaults)
        addRecord(to: store, samples: nil)

        let record = try #require(store.records.first)
        #expect(store.audioURL(for: record) == nil)
    }

    @Test("audioURL retorna URL válida com áudio")
    func testAudioURLValidWhenHasSamples() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let isolated = makeDefaults()
        defer { isolated.cleanup() }

        let store = makeStore(in: tmpDir, defaults: isolated.defaults)
        let samples: [Float] = [0.1, -0.2, 0.3, 0.0]
        addRecord(to: store, samples: samples)

        let record = try #require(store.records.first)
        let url = store.audioURL(for: record)
        #expect(url != nil)
        if let url {
            #expect(FileManager.default.fileExists(atPath: url.path))
        }
    }

    @Test("WAV header válido: RIFF/WAVE, PCM 16-bit 16kHz")
    func testWAVHeaderValid() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let isolated = makeDefaults()
        defer { isolated.cleanup() }

        let store = makeStore(in: tmpDir, defaults: isolated.defaults)
        let samples: [Float] = Array(repeating: 0.5, count: 100)
        addRecord(to: store, samples: samples)

        let record = try #require(store.records.first)
        let url = try #require(store.audioURL(for: record))
        let data = try Data(contentsOf: url)

        #expect(String(bytes: data[0..<4], encoding: .utf8) == "RIFF")
        #expect(String(bytes: data[8..<12], encoding: .utf8) == "WAVE")
        #expect(String(bytes: data[12..<16], encoding: .utf8) == "fmt ")
        #expect(data[20...21].withUnsafeBytes { $0.load(as: UInt16.self).littleEndian } == 1)
        #expect(data[22...23].withUnsafeBytes { $0.load(as: UInt16.self).littleEndian } == 1)
        #expect(data[24...27].withUnsafeBytes { $0.load(as: UInt32.self).littleEndian } == 16000)
        #expect(data[34...35].withUnsafeBytes { $0.load(as: UInt16.self).littleEndian } == 16)
    }

    // MARK: - Retenção desacoplada (Texto vs WAVs)

    @Test("Limites padrão desacoplados: 1000 textos em history.json e 100 WAVs em audio/")
    func testDefaultDecoupledRetentionLimits() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let isolated = makeDefaults()
        defer { isolated.cleanup() }

        let store = makeStore(in: tmpDir, defaults: isolated.defaults)
        #expect(TranscriptionStoreRetention.defaultLimit == 1000)
        #expect(TranscriptionStoreRetention.defaultAudioLimit == 100)
        #expect(store.retentionLimit == 1000)
        #expect(store.audioRetentionLimit == 100)
    }

    @Test("Rotação de WAVs apaga áudios antigos mantendo todos os registros de texto")
    func testAudioRetentionRotatesWAVsWithoutDroppingTextRecords() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let isolated = makeDefaults(limit: 10, audioLimit: 2)
        defer { isolated.cleanup() }

        let store = makeStore(in: tmpDir, defaults: isolated.defaults)
        let samples: [Float] = [0.1, -0.2, 0.3, 0.0]

        var createdAudioURLs: [URL] = []
        for i in 1...5 {
            addRecord(to: store, text: "registro \(i)", samples: samples)
            if let rec = store.records.first, let url = store.audioURL(for: rec) {
                createdAudioURLs.append(url)
            }
        }

        // Drena a fila de persistência para garantir que as remoções assíncronas terminaram
        if let newest = store.records.first {
            _ = store.audioURL(for: newest)
        }

        // Todos os 5 registros de texto permanecem no histórico
        #expect(store.records.count == 5)
        #expect(store.records.map(\.text) == ["registro 5", "registro 4", "registro 3", "registro 2", "registro 1"])

        // Apenas os 2 mais recentes retêm audioFileName e arquivo WAV em disco
        #expect(store.records[0].audioFileName != nil)
        #expect(store.records[1].audioFileName != nil)
        #expect(store.records[2].audioFileName == nil)
        #expect(store.records[3].audioFileName == nil)
        #expect(store.records[4].audioFileName == nil)

        #expect(FileManager.default.fileExists(atPath: createdAudioURLs[4].path))
        #expect(FileManager.default.fileExists(atPath: createdAudioURLs[3].path))
        #expect(!FileManager.default.fileExists(atPath: createdAudioURLs[2].path))
        #expect(!FileManager.default.fileExists(atPath: createdAudioURLs[1].path))
        #expect(!FileManager.default.fileExists(atPath: createdAudioURLs[0].path))
    }

    @Test("addRecord além do limite descarta os registros mais antigos")
    func testRetentionPrunesOldestOnAdd() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let isolated = makeDefaults(limit: 3)
        defer { isolated.cleanup() }

        let store = makeStore(in: tmpDir, defaults: isolated.defaults)
        for i in 1...5 {
            addRecord(to: store, text: "registro \(i)")
        }

        #expect(store.records.count == 3)
        #expect(store.records.map(\.text) == ["registro 5", "registro 4", "registro 3"])
    }

    @Test("retenção apaga os WAVs dos registros descartados")
    func testRetentionDeletesPrunedWAVs() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let isolated = makeDefaults(limit: 1)
        defer { isolated.cleanup() }

        let store = makeStore(in: tmpDir, defaults: isolated.defaults)
        let samples: [Float] = [0.1, -0.2, 0.3, 0.0]

        addRecord(to: store, text: "antigo", samples: samples)
        let oldRecord = try #require(store.records.first)
        let oldURL = try #require(store.audioURL(for: oldRecord))

        addRecord(to: store, text: "novo", samples: samples)
        let newRecord = try #require(store.records.first)
        _ = store.audioURL(for: newRecord)

        #expect(store.records.count == 1)
        #expect(!FileManager.default.fileExists(atPath: oldURL.path))
    }

    @Test("limite 0 significa ilimitado")
    func testRetentionZeroMeansUnlimited() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let isolated = makeDefaults(limit: 0)
        defer { isolated.cleanup() }

        let store = makeStore(in: tmpDir, defaults: isolated.defaults)
        for i in 1...10 {
            addRecord(to: store, text: "registro \(i)")
        }

        #expect(store.records.count == 10)
    }

    @Test("init aplica retenção a histórico pré-existente maior que o limite")
    func testRetentionAppliedOnLoad() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let unlimited = makeDefaults(limit: 0)
        let limit2 = makeDefaults(limit: 2)
        defer {
            unlimited.cleanup()
            limit2.cleanup()
        }

        let storeA = makeStore(in: tmpDir, defaults: unlimited.defaults)
        for i in 1...6 {
            addRecord(to: storeA, text: "registro \(i)")
        }

        let storeB = makeStore(in: tmpDir, defaults: limit2.defaults)
        #expect(storeB.records.count == 2)

        let storeC = makeStore(in: tmpDir, defaults: unlimited.defaults)
        #expect(storeC.records.count == 2)
    }

    @Test("applyRetentionLimit responde a redução do limite em runtime")
    func testApplyRetentionAfterLimitChange() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let isolated = makeDefaults(limit: 10)
        defer { isolated.cleanup() }

        let store = makeStore(in: tmpDir, defaults: isolated.defaults)
        for i in 1...5 {
            addRecord(to: store, text: "registro \(i)")
        }
        #expect(store.records.count == 5)

        isolated.defaults.set(2, forKey: TranscriptionStoreRetention.limitKey)
        store.applyRetentionLimit()

        #expect(store.records.count == 2)
        #expect(store.records.map(\.text) == ["registro 5", "registro 4"])
    }

    @Test("init remove WAVs órfãos sem registro correspondente")
    func testOrphanWAVsCleanedOnInit() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let isolated = makeDefaults()
        defer { isolated.cleanup() }

        let audioDir = tmpDir.appendingPathComponent("audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        let orphanURL = audioDir.appendingPathComponent("\(UUID().uuidString).wav")
        try Data([0x52, 0x49, 0x46, 0x46]).write(to: orphanURL)

        let store = makeStore(in: tmpDir, defaults: isolated.defaults)

        addRecord(to: store, text: "com áudio", samples: [0.1, 0.2, 0.3])
        let record = try #require(store.records.first)
        let legitURL = try #require(store.audioURL(for: record))

        #expect(!FileManager.default.fileExists(atPath: orphanURL.path))
        #expect(FileManager.default.fileExists(atPath: legitURL.path))
    }

    // MARK: - Proteção de WAVs no logout / 401 e compactação de tombstones

    @Test("resetForAccountSwitch preserva WAVs locais inclusive após restart do app")
    func testResetForAccountSwitchPreservesAudioFilesAcrossRestarts() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let isolated = makeDefaults()
        defer { isolated.cleanup() }

        let store1 = makeStore(in: tmpDir, defaults: isolated.defaults)
        let recordID = store1.addRecord(
            text: "áudio importante",
            modelName: "Parakeet Ultra",
            duration: 4.0,
            targetAppName: "Antigravity",
            samples: [0.2, -0.3, 0.4, 0.0]
        )
        let record = try #require(store1.records.first)
        let wavURL = try #require(store1.audioURL(for: record))
        #expect(FileManager.default.fileExists(atPath: wavURL.path))

        // Logout / 401: limpa records mas preserva WAVs locais (default preserveAudioFiles: true)
        store1.resetForAccountSwitch()
        #expect(store1.records.isEmpty)
        #expect(store1.preservedAudioFileCount == 1)
        #expect(FileManager.default.fileExists(atPath: wavURL.path))

        // Simula restart do app: cleanupOrphanAudioFiles() no init NÃO pode apagar o WAV preservado
        let store2 = makeStore(in: tmpDir, defaults: isolated.defaults)
        // Drena a fila do cleanup assíncrono adicionando um registro sem áudio ou consultando via reload
        let store3 = makeStore(in: tmpDir, defaults: isolated.defaults)
        #expect(store2.preservedAudioFileCount == 1)
        #expect(store3.preservedAudioFileCount == 1)
        #expect(FileManager.default.fileExists(atPath: wavURL.path))

        // Ao logar de volta e puxar o registro remoto, o WAV preservado é reconectado automaticamente
        let now = Date()
        let dto = MacCloudTranscriptionDTO(
            id: recordID.uuidString.lowercased(),
            sourceRecordId: nil,
            text: "áudio importante",
            recordedAt: CloudISO8601.string(from: now),
            modelName: "Parakeet Ultra",
            durationSeconds: 4.0,
            processingMs: nil,
            targetAppName: "Antigravity",
            origin: "local",
            deviceName: nil,
            devicePlatform: "macos",
            speakerNames: nil,
            updatedAt: CloudISO8601.string(from: now),
            deletedAt: nil
        )
        _ = store3.applyRemoteRecords([dto])
        let restored = try #require(store3.records.first)
        #expect(store3.audioURL(for: restored) == wavURL)
    }

    @Test("compactDeletedTombstones remove tombstones com mais de 30 dias")
    func testCompactsTombstonesOlderThan30Days() throws {
        let tmpDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let isolated = makeDefaults()
        defer { isolated.cleanup() }

        let store = makeStore(in: tmpDir, defaults: isolated.defaults)
        let oldDate = Date().addingTimeInterval(-(40 * 24 * 60 * 60))
        let recentDate = Date().addingTimeInterval(-(3 * 24 * 60 * 60))

        let dtos = [
            MacCloudTranscriptionDTO(
                id: UUID().uuidString.lowercased(),
                sourceRecordId: nil,
                text: "tombstone antigo",
                recordedAt: CloudISO8601.string(from: oldDate),
                modelName: "Test",
                durationSeconds: 1.0,
                processingMs: nil,
                targetAppName: nil,
                origin: "local",
                deviceName: nil,
                devicePlatform: "macos",
                speakerNames: nil,
                updatedAt: CloudISO8601.string(from: oldDate),
                deletedAt: CloudISO8601.string(from: oldDate)
            ),
            MacCloudTranscriptionDTO(
                id: UUID().uuidString.lowercased(),
                sourceRecordId: nil,
                text: "tombstone recente",
                recordedAt: CloudISO8601.string(from: recentDate),
                modelName: "Test",
                durationSeconds: 1.0,
                processingMs: nil,
                targetAppName: nil,
                origin: "local",
                deviceName: nil,
                devicePlatform: "macos",
                speakerNames: nil,
                updatedAt: CloudISO8601.string(from: recentDate),
                deletedAt: CloudISO8601.string(from: recentDate)
            ),
        ]

        _ = store.applyRemoteRecords(dtos)
        #expect(store.tombstoneCount == 1)
        let syncedTexts = store.syncableRecords().map(\.text)
        #expect(!syncedTexts.contains("tombstone antigo"))
        #expect(syncedTexts.contains("tombstone recente"))
    }
}
