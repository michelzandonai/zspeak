import Foundation

/// Camada de persistência e execução de benchmarks de transcrição.
@Observable
@MainActor
final class BenchmarkStore {
    var fixtures: [BenchmarkFixture] = []

    /// IDs das fixtures cujo `expectedText` foi revisado explicitamente pelo usuário.
    /// Fixtures importadas automaticamente do histórico (texto ASR cru) começam não revisadas
    /// para evitar gravar erros do ASR como gabarito definitivo.
    private(set) var reviewedFixtureIDs: Set<UUID> = []

    /// Último erro de persistência (observável para UI e testes).
    private(set) var lastSaveError: String?

    private let baseDir: URL
    private let audioDir: URL
    private let fixturesFile: URL

    /// Impede que qualquer mutação ou `importFromHistory` no boot sobrescreva `fixtures.json`
    /// antes de carregar as fixtures existentes do disco.
    @ObservationIgnored
    private var hasLoadedFromDisk: Bool = false

    /// Fila serial dedicada a encode + I/O do JSON de fixtures. Fora da main thread.
    @ObservationIgnored
    private let persistQueue: DispatchQueue

    /// Init padrão do app — NÃO faz I/O síncrono na criação; qualquer operação que lê ou
    /// grava (`importFromHistory`, `addFixture`, `cleanupOrphanAudioFiles`, etc.) garante
    /// carregamento prévio via `ensureFixturesLoaded()`.
    init() {
        let base = SafePath.firstURL(for: .applicationSupportDirectory)
        let defaultBase = base.appendingPathComponent("zspeak", isDirectory: true)
            .appendingPathComponent("benchmarks", isDirectory: true)
        baseDir = defaultBase
        audioDir = defaultBase.appendingPathComponent("audio", isDirectory: true)
        fixturesFile = defaultBase.appendingPathComponent("fixtures.json")
        persistQueue = StorePersistQueue.shared(forFileAt: fixturesFile)
        do {
            try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        } catch {
            StoreLog.shared.log("BenchmarkStore: falha ao criar diretório \(audioDir.lastPathComponent): \(error)")
        }
        hasLoadedFromDisk = false
    }

    /// Init usado em testes: carrega síncrono por padrão para preservar semântica determinística,
    /// ou adia o load (`deferLoad: true`) para testar o fluxo assíncrono de boot do app.
    init(baseDirectory: URL, deferLoad: Bool = false) {
        baseDir = baseDirectory
        audioDir = baseDirectory.appendingPathComponent("audio", isDirectory: true)
        fixturesFile = baseDirectory.appendingPathComponent("fixtures.json")
        persistQueue = StorePersistQueue.shared(forFileAt: fixturesFile)
        do {
            try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        } catch {
            StoreLog.shared.log("BenchmarkStore: falha ao criar diretório \(audioDir.lastPathComponent): \(error)")
        }
        if !deferLoad {
            let loaded = loadFixturesFromDisk()
            fixtures = loaded.fixtures
            reviewedFixtureIDs = loaded.reviewedIDs
            hasLoadedFromDisk = true
        }
    }

    /// Carrega fixtures do disco fora da main actor; publica no main sem sobrescrever
    /// caso `ensureFixturesLoaded()` já tenha carregado antes.
    func loadFixturesAsync() async {
        guard !hasLoadedFromDisk else { return }
        let file = fixturesFile
        let queue = persistQueue
        let loaded = await Task.detached(priority: .utility) { () -> DecodedFixturesPayload in
            queue.sync { }
            return decodeFixturesFile(at: file)
        }.value

        guard !hasLoadedFromDisk else { return }
        mergeLoadedPayload(loaded)
        hasLoadedFromDisk = true
    }

    /// Garante que `fixtures.json` foi carregado do disco antes de qualquer leitura/mutação/escrita.
    /// Corrige o bug destrutivo de boot onde `importFromHistory` rodava com `fixtures == []`
    /// e sobrescrevia `fixtures.json` perdendo todas as fixtures anteriores.
    private func ensureFixturesLoaded() {
        guard !hasLoadedFromDisk else { return }
        let loaded = loadFixturesFromDisk()
        mergeLoadedPayload(loaded)
        hasLoadedFromDisk = true
    }

    private func mergeLoadedPayload(_ loaded: DecodedFixturesPayload) {
        if fixtures.isEmpty {
            fixtures = loaded.fixtures
            reviewedFixtureIDs = loaded.reviewedIDs
            return
        }

        // Caso haja fixtures já em memória, mescla preservando as do disco sem duplicar
        let existingIDs = Set(fixtures.map(\.id))
        let existingAudioNames = Set(fixtures.map(\.audioFileName))
        let missingFromMemory = loaded.fixtures.filter {
            !existingIDs.contains($0.id) && !existingAudioNames.contains($0.audioFileName)
        }
        fixtures = missingFromMemory + fixtures
        reviewedFixtureIDs.formUnion(loaded.reviewedIDs)
    }

    /// Retorna conjunto com nomes de arquivo de áudio existentes em disco (uma varredura só).
    func availableAudioFileNames() -> Set<String> {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: audioDir.path) else { return [] }
        return Set(items)
    }

    // MARK: - Revisão explícita (gabarito validado vs ASR cru)

    /// Indica se o gabarito (`expectedText`) desta fixture foi explicitamente revisado.
    func isReviewed(_ fixture: BenchmarkFixture) -> Bool {
        ensureFixturesLoaded()
        return reviewedFixtureIDs.contains(fixture.id)
    }

    /// Indica se o gabarito da fixture com o ID fornecido foi explicitamente revisado.
    func isReviewed(fixtureID: UUID) -> Bool {
        ensureFixturesLoaded()
        return reviewedFixtureIDs.contains(fixtureID)
    }

    /// Fixtures com gabarito revisado pelo usuário.
    var reviewedFixtures: [BenchmarkFixture] {
        fixtures.filter { reviewedFixtureIDs.contains($0.id) }
    }

    /// Fixtures pendentes de revisão (ex.: importadas automaticamente do ASR cru).
    var unreviewedFixtures: [BenchmarkFixture] {
        fixtures.filter { !reviewedFixtureIDs.contains($0.id) }
    }

    /// A lista, o lote e o resumo usam exatamente a mesma seleção.
    func visibleFixtures(onlyReviewed: Bool, highErrorOnly: Bool) -> [BenchmarkFixture] {
        fixtures.filter { fixture in
            if onlyReviewed && !reviewedFixtureIDs.contains(fixture.id) { return false }
            guard highErrorOnly else { return true }
            guard let result = fixture.lastResult else { return false }
            return (result.wordErrorRate ?? (1 - result.accuracyScore)) > 0.1
        }
    }

    /// Os resultados individuais de referências pendentes continuam disponíveis
    /// para inspeção. Só uma referência confirmada participa das médias.
    func scoredFixtures(in visible: [BenchmarkFixture], editing: Set<UUID> = []) -> [BenchmarkFixture] {
        visible.filter {
            $0.lastResult != nil && reviewedFixtureIDs.contains($0.id) && !editing.contains($0.id)
        }
    }

    /// Marca uma fixture como revisada (opcionalmente atualizando seu `expectedText`) e persiste.
    func markReviewed(fixtureID: UUID, expectedText: String? = nil) {
        ensureFixturesLoaded()
        guard let idx = fixtures.firstIndex(where: { $0.id == fixtureID }) else { return }
        let reference = expectedText ?? fixtures[idx].expectedText
        guard !reference.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if reference != fixtures[idx].expectedText {
            fixtures[idx].expectedText = reference
            fixtures[idx].lastResult = nil
        }
        reviewedFixtureIDs.insert(fixtureID)
        saveJSON()
    }

    /// Atualiza explicitamente o status de revisão de uma fixture.
    func setReviewed(_ reviewed: Bool, for fixtureID: UUID) {
        ensureFixturesLoaded()
        if reviewed {
            markReviewed(fixtureID: fixtureID)
        } else if reviewedFixtureIDs.remove(fixtureID) != nil {
            saveJSON()
        }
    }

    // MARK: - Higiene de WAVs órfãos

    /// Calcula quantidade e tamanho total (bytes) de arquivos `.wav` em `benchmarks/audio/`
    /// não referenciados por nenhuma fixture em `fixtures.json`.
    func orphanAudioFilesStats() -> (count: Int, totalBytes: Int64) {
        ensureFixturesLoaded()

        let referenced = Set(fixtures.map(\.audioFileName))
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: audioDir,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return (0, 0)
        }

        var count = 0
        var totalBytes: Int64 = 0
        for url in urls where url.pathExtension.lowercased() == "wav" && !referenced.contains(url.lastPathComponent) {
            count += 1
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                totalBytes += Int64(size)
            }
        }
        return (count, totalBytes)
    }

    /// Remove arquivos `.wav` órfãos em `benchmarks/audio/` não referenciados por `fixtures.json`.
    /// Garante o carregamento de `fixtures.json` antes de remover qualquer arquivo.
    /// Retorna a quantidade de WAVs órfãos removidos.
    @discardableResult
    func cleanupOrphanAudioFiles() -> Int {
        ensureFixturesLoaded()

        let referenced = Set(fixtures.map(\.audioFileName))
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: audioDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }

        var removedCount = 0
        for url in urls where url.pathExtension.lowercased() == "wav" && !referenced.contains(url.lastPathComponent) {
            if (try? fm.removeItem(at: url)) != nil {
                removedCount += 1
            }
        }
        return removedCount
    }

    // MARK: - API pública

    /// Adiciona uma fixture e salva no JSON.
    /// Fixtures criadas manualmente com gabarito explícito entram revisadas por padrão (`isReviewed: true`).
    func addFixture(
        name: String,
        expectedText: String,
        audioFileName: String,
        duration: TimeInterval,
        isReviewed: Bool = true
    ) {
        ensureFixturesLoaded()
        let id = UUID()
        let fixture = BenchmarkFixture(
            id: id,
            name: name,
            expectedText: expectedText,
            audioFileName: audioFileName,
            duration: duration,
            lastResult: nil
        )
        fixtures.append(fixture)
        if isReviewed && !expectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            reviewedFixtureIDs.insert(id)
        }
        saveJSON()
    }

    /// Remove fixture e seu arquivo WAV do disco.
    func deleteFixture(_ fixture: BenchmarkFixture) {
        ensureFixturesLoaded()
        fixtures.removeAll { $0.id == fixture.id }
        reviewedFixtureIDs.remove(fixture.id)
        let fileURL = audioDir.appendingPathComponent(fixture.audioFileName)
        try? FileManager.default.removeItem(at: fileURL)
        saveJSON()
    }

    /// Copia WAV para benchmarks/audio/, retorna fileName (UUID.wav).
    func importWAV(from sourceURL: URL) throws -> String {
        let fileName = "\(UUID().uuidString).wav"
        let destURL = audioDir.appendingPathComponent(fileName)
        try FileManager.default.copyItem(at: sourceURL, to: destURL)
        return fileName
    }

    /// Retorna URL do arquivo WAV se existir (sem bloquear `@MainActor` na fila de JSON).
    func audioURL(for fixture: BenchmarkFixture) -> URL? {
        let url = audioDir.appendingPathComponent(fixture.audioFileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Lê WAV PCM 16-bit LE 16 kHz, retorna samples Float normalizados.
    func loadSamples(for fixture: BenchmarkFixture) throws -> [Float] {
        let url = audioDir.appendingPathComponent(fixture.audioFileName)
        let data = try Data(contentsOf: url)
        return try Self.decodeWAV(data)
    }

    // Função pura — nonisolated para poder decodificar fora da main thread.
    nonisolated static func decodeWAV(_ data: Data) throws -> [Float] {
        try data.withUnsafeBytes { raw in
            guard raw.count >= 44,
                  raw[0] == 0x52, raw[1] == 0x49, raw[2] == 0x46, raw[3] == 0x46, // RIFF
                  raw[8] == 0x57, raw[9] == 0x41, raw[10] == 0x56, raw[11] == 0x45 // WAVE
            else {
                throw BenchmarkError.invalidWAV
            }

            func readUInt32(_ offset: Int) -> UInt32 {
                UInt32(raw[offset])
                    | (UInt32(raw[offset + 1]) << 8)
                    | (UInt32(raw[offset + 2]) << 16)
                    | (UInt32(raw[offset + 3]) << 24)
            }
            func readUInt16(_ offset: Int) -> UInt16 {
                UInt16(raw[offset]) | (UInt16(raw[offset + 1]) << 8)
            }
            func matchesChunkID(_ offset: Int, _ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> Bool {
                raw[offset] == a && raw[offset + 1] == b && raw[offset + 2] == c && raw[offset + 3] == d
            }

            var audioFormat: UInt16 = 0
            var channels = 0
            var sampleRate = 0
            var bitsPerSample = 0
            var pcmRange: Range<Int>?

            var offset = 12
            while offset + 8 <= raw.count {
                let chunkSize = Int(readUInt32(offset + 4))
                let body = offset + 8
                guard chunkSize >= 0, body <= raw.count else { break }
                let remaining = raw.count - body
                let bodyEnd = body + min(chunkSize, remaining)

                if matchesChunkID(offset, 0x66, 0x6D, 0x74, 0x20), bodyEnd - body >= 16 { // "fmt "
                    audioFormat = readUInt16(body)
                    channels = Int(readUInt16(body + 2))
                    sampleRate = Int(readUInt32(body + 4))
                    bitsPerSample = Int(readUInt16(body + 14))
                } else if matchesChunkID(offset, 0x64, 0x61, 0x74, 0x61) { // "data"
                    pcmRange = body..<bodyEnd
                }

                guard chunkSize <= remaining else { break }
                offset = body + chunkSize + (chunkSize & 1)
            }

            guard let pcmRange, channels > 0 else {
                throw BenchmarkError.invalidWAV
            }
            guard audioFormat == 1 || audioFormat == 0xFFFE, bitsPerSample == 16 else {
                throw BenchmarkError.unsupportedFormat(
                    detail: "formato \(audioFormat), \(bitsPerSample)-bit — o benchmark aceita PCM 16-bit"
                )
            }
            guard sampleRate == 16_000 else {
                throw BenchmarkError.unsupportedFormat(
                    detail: "\(sampleRate) Hz — converta para 16 kHz (ex.: afconvert -d LEI16@16000 -c 1)"
                )
            }

            let pcmStart = pcmRange.lowerBound
            let frameCount = pcmRange.count / (2 * channels)
            let scale = Float(1.0 / 32767.0)

            return [Float](unsafeUninitializedCapacity: frameCount) { outBuffer, initializedCount in
                if channels == 1 {
                    for frame in 0..<frameCount {
                        let byteOffset = pcmStart + frame * 2
                        let bits = UInt16(raw[byteOffset]) | (UInt16(raw[byteOffset + 1]) << 8)
                        outBuffer[frame] = Float(Int16(bitPattern: bits)) * scale
                    }
                } else {
                    let invChannels = scale / Float(channels)
                    for frame in 0..<frameCount {
                        var sum: Float = 0
                        let frameBase = pcmStart + frame * channels * 2
                        for channel in 0..<channels {
                            let byteOffset = frameBase + channel * 2
                            let bits = UInt16(raw[byteOffset]) | (UInt16(raw[byteOffset + 1]) << 8)
                            sum += Float(Int16(bitPattern: bits))
                        }
                        outBuffer[frame] = sum * invChannels
                    }
                }
                initializedCount = frameCount
            }
        }
    }

    /// Executa benchmark para uma fixture usando closure de transcrição.
    func runBenchmark(
        fixture: BenchmarkFixture,
        transcribe: ([Float]) async throws -> String
    ) async throws {
        ensureFixturesLoaded()
        let samples = try loadSamples(for: fixture)

        let clock = ContinuousClock()
        let start = clock.now
        let transcribedText = try await transcribe(samples)
        let elapsed = clock.now - start
        let latency = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18

        let wordErrorRate = BenchmarkMetrics.wordErrorRate(
            expected: fixture.expectedText,
            actual: transcribedText
        )
        let characterErrorRate = BenchmarkMetrics.characterErrorRate(
            expected: fixture.expectedText,
            actual: transcribedText
        )
        let similarity = BenchmarkMetrics.accuracyScore(
            expected: fixture.expectedText,
            actual: transcribedText
        )

        let result = BenchmarkResult(
            transcribedText: transcribedText,
            latency: latency,
            timestamp: Date(),
            similarity: similarity,
            wordErrorRate: wordErrorRate,
            characterErrorRate: characterErrorRate
        )

        // A referência pode ter sido corrigida enquanto o ASR estava rodando.
        if let index = fixtures.firstIndex(where: { $0.id == fixture.id }),
           fixtures[index].expectedText == fixture.expectedText {
            fixtures[index].lastResult = result
            saveJSON()
        }
    }

    /// Executa benchmarks sequencialmente. Quando `onlyReviewed == true`, ignora
    /// fixtures não revisadas (texto ASR cru sem validação humana).
    func runAll(
        onlyReviewed: Bool = true,
        transcribe: ([Float]) async throws -> String
    ) async {
        ensureFixturesLoaded()
        let targetFixtures = onlyReviewed ? reviewedFixtures : fixtures
        guard !targetFixtures.isEmpty else { return }

        await warmUpTranscriber(transcribe)
        for fixture in targetFixtures {
            try? await runBenchmark(fixture: fixture, transcribe: transcribe)
        }
    }

    /// Inferência descartada de 1 s de silêncio para aquecer o grafo CoreML.
    private func warmUpTranscriber(_ transcribe: ([Float]) async throws -> String) async {
        _ = try? await transcribe([Float](repeating: 0, count: 16_000))
    }

    /// Avalia um perfil sem sobrescrever `lastResult` das fixtures.
    func evaluateProfile(
        name: String,
        onlyReviewed: Bool = true,
        transcribe: ([Float]) async throws -> String
    ) async -> BenchmarkProfileSummary {
        ensureFixturesLoaded()
        return await evaluateProfile(
            name: name,
            references: onlyReviewed ? reviewedFixtures : fixtures,
            transcribe: transcribe
        )
    }

    private func evaluateProfile(
        name: String,
        references targetFixtures: [BenchmarkFixture],
        transcribe: ([Float]) async throws -> String
    ) async -> BenchmarkProfileSummary {
        if !targetFixtures.isEmpty { await warmUpTranscriber(transcribe) }

        var wordErrorRates: [Double] = []
        var characterErrorRates: [Double] = []
        var latencies: [TimeInterval] = []
        var failedCount = 0

        for fixture in targetFixtures {
            do {
                let result = try await evaluateFixture(fixture, transcribe: transcribe)
                wordErrorRates.append(result.wordErrorRate)
                characterErrorRates.append(result.characterErrorRate)
                latencies.append(result.latency)
            } catch {
                failedCount += 1
            }
        }

        return BenchmarkProfileSummary(
            profileName: name,
            fixtureCount: targetFixtures.count,
            successfulCount: wordErrorRates.count,
            failedCount: failedCount,
            averageWordErrorRate: Self.average(wordErrorRates),
            averageCharacterErrorRate: Self.average(characterErrorRates),
            averageLatency: Self.average(latencies)
        )
    }

    /// Os dois perfis recebem exatamente as mesmas referências humanas, mesmo
    /// que a lista seja alterada enquanto a primeira avaliação estiver rodando.
    func compareProfiles(
        baselineName: String,
        baseline: ([Float]) async throws -> String,
        candidateName: String,
        candidate: ([Float]) async throws -> String
    ) async -> BenchmarkProfileComparison {
        ensureFixturesLoaded()
        let references = reviewedFixtures
        let baselineSummary = await evaluateProfile(name: baselineName, references: references, transcribe: baseline)
        let candidateSummary = await evaluateProfile(name: candidateName, references: references, transcribe: candidate)
        return BenchmarkProfileComparison(
            baseline: baselineSummary,
            candidate: candidateSummary
        )
    }

    /// Promove um registro específico do histórico como fixture já revisada com o
    /// gabarito validado pelo usuário.
    @discardableResult
    func promoteFromHistory(
        record: TranscriptionRecord,
        historyStore: TranscriptionStore,
        reviewedExpectedText: String,
        name: String? = nil
    ) -> BenchmarkFixture? {
        ensureFixturesLoaded()
        let trimmedExpected = reviewedExpectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedExpected.isEmpty, let sourceURL = historyStore.audioURL(for: record) else { return nil }

        let fileName = sourceURL.lastPathComponent
        let destURL = audioDir.appendingPathComponent(fileName)
        let fm = FileManager.default

        if let existingIndex = fixtures.firstIndex(where: { $0.audioFileName == fileName }) {
            if let name, !name.isEmpty {
                fixtures[existingIndex].name = name
            }
            markReviewed(fixtureID: fixtures[existingIndex].id, expectedText: trimmedExpected)
            return fixtures[existingIndex]
        }

        if !fm.fileExists(atPath: destURL.path) {
            do {
                try fm.copyItem(at: sourceURL, to: destURL)
            } catch {
                return nil
            }
        }

        let fixtureName = (name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? String(trimmedExpected.prefix(60))
        let fixture = BenchmarkFixture(
            id: UUID(),
            name: fixtureName,
            expectedText: trimmedExpected,
            audioFileName: fileName,
            duration: record.duration,
            lastResult: nil
        )
        fixtures.append(fixture)
        reviewedFixtureIDs.insert(fixture.id)
        saveJSON()
        return fixture
    }

    /// Importa transcrições do histórico como fixtures de benchmark.
    ///
    /// Garante o carregamento prévio de `fixtures.json` antes de mesclar para nunca
    /// destruir fixtures existentes no boot. Fixtures importadas do histórico entram
    /// por padrão como **não revisadas** (`markAsReviewed: false`), sinalizando que
    /// o `expectedText` ainda é saída crua do ASR e precisa de revisão antes de virar
    /// gabarito definitivo.
    @discardableResult
    func importFromHistory(
        historyStore: TranscriptionStore,
        limit: Int? = nil,
        markAsReviewed: Bool = false
    ) -> Int {
        ensureFixturesLoaded()

        let fm = FileManager.default
        let sortedRecords = historyStore.records
            .filter { $0.sourceRecordID == nil }
            .sorted { $0.timestamp > $1.timestamp }
        let recordsToImport: [TranscriptionRecord]
        if let limit {
            recordsToImport = Array(sortedRecords.prefix(limit))
        } else {
            recordsToImport = sortedRecords
        }

        var existingAudioNames = Set(fixtures.map(\.audioFileName))
        var importedCount = 0

        for record in recordsToImport {
            guard let sourceURL = historyStore.audioURL(for: record) else { continue }

            let fileName = sourceURL.lastPathComponent
            let destURL = audioDir.appendingPathComponent(fileName)

            // Só importa se o WAV ainda não está referenciado nem existe em benchmarks/audio/
            guard !existingAudioNames.contains(fileName), !fm.fileExists(atPath: destURL.path) else {
                continue
            }

            do {
                try fm.copyItem(at: sourceURL, to: destURL)
            } catch {
                continue
            }

            let id = UUID()
            let fixture = BenchmarkFixture(
                id: id,
                name: record.text.prefix(60).description,
                expectedText: record.text,
                audioFileName: fileName,
                duration: record.duration,
                lastResult: nil
            )
            fixtures.append(fixture)
            existingAudioNames.insert(fileName)
            if markAsReviewed && !record.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                reviewedFixtureIDs.insert(id)
            }
            importedCount += 1
        }

        if importedCount > 0 {
            saveJSON()
        }
        return importedCount
    }

    // MARK: - Persistência JSON

    private struct BenchmarkFixtureEvaluation {
        let wordErrorRate: Double
        let characterErrorRate: Double
        let latency: TimeInterval
    }

    private func evaluateFixture(
        _ fixture: BenchmarkFixture,
        transcribe: ([Float]) async throws -> String
    ) async throws -> BenchmarkFixtureEvaluation {
        let samples = try loadSamples(for: fixture)

        let clock = ContinuousClock()
        let start = clock.now
        let transcribedText = try await transcribe(samples)
        let elapsed = clock.now - start
        let latency = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18

        return BenchmarkFixtureEvaluation(
            wordErrorRate: BenchmarkMetrics.wordErrorRate(
                expected: fixture.expectedText,
                actual: transcribedText
            ),
            characterErrorRate: BenchmarkMetrics.characterErrorRate(
                expected: fixture.expectedText,
                actual: transcribedText
            ),
            latency: latency
        )
    }

    private static func average(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        return values.reduce(0, +) / Double(values.count)
    }

    /// Envelope versionado: `{ schemaVersion: 1, fixtures: [...], reviewedFixtureIDs?: [...] }`.
    fileprivate struct Envelope: Codable {
        let schemaVersion: Int
        let fixtures: [BenchmarkFixture]
        let reviewedFixtureIDs: [UUID]?
    }

    func waitForPendingSaves() {
        persistQueue.sync { }
    }

    /// Aguarda gravações pendentes de `fixtures.json` sem bloquear o `@MainActor`.
    func waitForPendingSavesAsync() async {
        let queue = persistQueue
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume()
            }
        }
    }

    /// Captura snapshot no main e enfileira encode+write no background.
    /// Protegido por `hasLoadedFromDisk` para nunca sobrescrever `fixtures.json` antes do load.
    private func saveJSON() {
        guard hasLoadedFromDisk else { return }
        let snapshot = fixtures
        let validIDs = Set(snapshot.map(\.id))
        let reviewedSnapshot = Array(reviewedFixtureIDs.intersection(validIDs))
            .sorted { $0.uuidString < $1.uuidString }
        let file = fixturesFile
        persistQueue.async { [weak self] in
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

            let envelope = Envelope(
                schemaVersion: BenchmarkStoreSchema.currentVersion,
                fixtures: snapshot,
                reviewedFixtureIDs: reviewedSnapshot.isEmpty ? nil : reviewedSnapshot
            )

            let data: Data
            do {
                data = try encoder.encode(envelope)
            } catch {
                StoreLog.shared.log("BenchmarkStore: falha ao codificar \(file.lastPathComponent): \(error)")
                Task { @MainActor [weak self] in
                    self?.lastSaveError = "Não foi possível salvar os benchmarks."
                }
                return
            }

            do {
                try data.write(to: file, options: .atomic)
                Task { @MainActor [weak self] in
                    self?.lastSaveError = nil
                }
            } catch {
                StoreLog.shared.log("BenchmarkStore: falha ao gravar \(file.lastPathComponent): \(error)")
                Task { @MainActor [weak self] in
                    self?.lastSaveError = "Não foi possível salvar os benchmarks."
                }
            }
        }
    }

    /// Load síncrono do disco — drena pendentes antes de ler.
    private func loadFixturesFromDisk() -> DecodedFixturesPayload {
        persistQueue.sync { }
        return decodeFixturesFile(at: fixturesFile)
    }
}

// MARK: - Constants / schema

/// Versão corrente do schema persistido de `BenchmarkStore`.
enum BenchmarkStoreSchema {
    static let currentVersion = 1
}

fileprivate struct DecodedFixturesPayload: Sendable {
    let fixtures: [BenchmarkFixture]
    let reviewedIDs: Set<UUID>
}

/// Decodifica o arquivo de fixtures com fallback de versão / legado.
/// Pure (sem estado) — safe para `Task.detached`.
fileprivate func decodeFixturesFile(at file: URL) -> DecodedFixturesPayload {
    guard FileManager.default.fileExists(atPath: file.path) else {
        return DecodedFixturesPayload(fixtures: [], reviewedIDs: [])
    }

    let data: Data
    do {
        data = try Data(contentsOf: file)
    } catch {
        StoreLog.shared.log("BenchmarkStore: falha ao ler \(file.lastPathComponent): \(error)")
        return DecodedFixturesPayload(fixtures: [], reviewedIDs: [])
    }

    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601

    if let envelope = try? decoder.decode(BenchmarkStore.Envelope.self, from: data) {
        if envelope.schemaVersion == BenchmarkStoreSchema.currentVersion {
            let validIDs = Set(envelope.fixtures.compactMap { fixture in
                fixture.expectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : fixture.id
            })
            let reviewed = Set(envelope.reviewedFixtureIDs ?? []).intersection(validIDs)
            return DecodedFixturesPayload(fixtures: envelope.fixtures, reviewedIDs: reviewed)
        }
        StoreLog.shared.log("BenchmarkStore: schemaVersion desconhecida \(envelope.schemaVersion); fazendo backup e começando vazio")
        StoreLog.shared.backup(fileURL: file)
        return DecodedFixturesPayload(fixtures: [], reviewedIDs: [])
    }

    if let legacy = try? decoder.decode([BenchmarkFixture].self, from: data) {
        // Fixtures legadas sem flag entram como não revisadas para evitar gabarito ASR cru
        return DecodedFixturesPayload(fixtures: legacy, reviewedIDs: [])
    }

    StoreLog.shared.log("BenchmarkStore: JSON malformado em \(file.lastPathComponent); fazendo backup")
    StoreLog.shared.backup(fileURL: file)
    return DecodedFixturesPayload(fixtures: [], reviewedIDs: [])
}

// MARK: - Erros

enum BenchmarkError: Error, LocalizedError, Equatable {
    case invalidWAV
    case unsupportedFormat(detail: String)

    var errorDescription: String? {
        switch self {
        case .invalidWAV:
            return "Arquivo WAV inválido ou muito pequeno"
        case .unsupportedFormat(let detail):
            return "Formato de WAV não suportado: \(detail)"
        }
    }
}
