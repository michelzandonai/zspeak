import Foundation
import FluidAudio

/// Parâmetros do context biasing nativo (CTC rescoring via FluidAudio 0.18.3).
///
/// Campos legados ignorados pelo rescorer (`alpha`, `minCtcScore`,
/// `minCombinedConfidence`) foram removidos: apenas `minSimilarity` (global e
/// per-term), `minTermLength`, `marginSeconds` e `cbw` governam o rescoring.
enum VocabularyBiasingProfile {
    /// Piso padrão de similaridade textual para termos longos / multi-palavra.
    static let minSimilarity: Float = 0.70
    /// Piso mais estrito para siglas/termos curtos (≤ 4 caracteres, ex.: MCP, API, LLM).
    static let shortTermMinSimilarity: Float = 0.85
    /// Piso intermediário para palavras únicas de 5–6 caracteres.
    static let mediumTermMinSimilarity: Float = 0.78
    /// Piso ultra-estrito para termos com colisão conhecida em PT-BR (mesmo em `.dev`).
    static let collisionRiskMinSimilarity: Float = 0.88
    static let minTermLength = 3
    /// Margem temporal reduzida ao redor da palavra TDT (antes era o default 0.5s do FluidAudio).
    static let marginSeconds: Double = 0.12
    /// Peso conservador de context biasing calibrado em A/B real PT-BR (`parakeet-ultra` + `parakeet-ctc-110m`).
    /// Corrige `'pool request'` → `'pull request'` (gap acústico +0.13) e compostos técnicos
    /// (`'Clobe Code'` → `'Claude Code'`, `'Pulo Request'` → `'pull request'`) mantendo folga
    /// abaixo do limiar de falsos positivos PT-BR (`cbw >= 0.75`).
    static let cbw: Float = 0.50
    /// Atenuação cúbica do `cbw` para termos curtos (`< 5` tokens CTC, FluidAudio #702):
    /// reduz drasticamente o bônus em palavras curtas (ex.: `main`, `cache`, `Codex`)
    /// para evitar falsos positivos em PT-BR sem perder o ganho em termos longos/compostos.
    static let shortTermCbwTaperPivot: Int = 5
    static let shortTermCbwTaperExponent: Float = 3.0
    static let thresholds = VocabularyBoostingSession.Thresholds(
        cbw: cbw,
        minSimilarity: minSimilarity,
        marginSeconds: marginSeconds
    )
    // Em listas curtas, o resgate puramente acústico pode inserir um termo
    // sem candidato semelhante no texto, mesmo com os limiares conservadores.
    static let rescorerConfig = VocabularyRescorer.Config(
        shortTermCbwTaperPivot: shortTermCbwTaperPivot,
        shortTermCbwTaperExponent: shortTermCbwTaperExponent,
        spotterRescueEnabled: false
    )

    /// Calcula o `minSimilarity` individual do termo no `CustomVocabularyTerm`.
    /// Termos curtos ou próximos de palavras comuns em PT-BR exigem similaridade
    /// maior para evitar falsos positivos; `weight >= 12` relaxa levemente dentro
    /// de uma faixa segura para termos distintivos.
    static func perTermMinSimilarity(for entry: VocabularyEntry) -> Float {
        let trimmed = entry.term.trimmingCharacters(in: .whitespacesAndNewlines)
        if PTBRVocabularyGuard.globalCollisionWarning(
            forTerm: trimmed, aliases: entry.aliases, context: .global
        ) != nil {
            return collisionRiskMinSimilarity
        }

        let isMultiWord = trimmed.contains(where: { $0.isWhitespace })
        if isMultiWord || trimmed.count >= 7 {
            return minSimilarity
        }
        if trimmed.count <= 4 {
            return shortTermMinSimilarity
        }
        // Palavra única de 5–6 caracteres (ex.: zspeak, Swarm, Codex, cache)
        return entry.weight >= 12.0 ? 0.74 : mediumTermMinSimilarity
    }
}

/// Camada de persistência para vocabulário customizado
@Observable
@MainActor
final class VocabularyStore {
    var entries: [VocabularyEntry] = [] {
        didSet { invalidateReplacementCache() }
    }

    var onLocalMutation: (@MainActor () -> Void)?

    /// Último erro de persistência (observável para UI e testes).
    private(set) var lastSaveError: String?

    private static let seedFlagNames: [String] = [
        ".vocab_defaults_seeded",
        ".vocab_defaults_seeded_v2",
        ".vocab_defaults_seeded_v3",
        ".vocab_aliases_seeded_v3",
        ".vocab_defaults_seeded_v4",
        ".vocab_defaults_seeded_v5",
        ".vocab_alias_cleanup_v6",
        ".vocab_dev_scope_v7",
        ".vocab_ptbr_hygiene_v8",
    ]

    private var deletedTombstones: [VocabularyEntry] = []
    private var lastKnownEntriesByID: [UUID: VocabularyEntry] = [:]
    private let baseDirectory: URL
    private let vocabularyFile: URL

    /// Fila serial dedicada a encode + I/O. Fora da main thread.
    @ObservationIgnored
    private let persistQueue: DispatchQueue

    init() {
        let base = SafePath.firstURL(for: .applicationSupportDirectory)
        let appDir = base.appendingPathComponent("zspeak", isDirectory: true)
        baseDirectory = appDir
        vocabularyFile = appDir.appendingPathComponent("vocabulary.json")
        persistQueue = StorePersistQueue.shared(forFileAt: vocabularyFile)
        do {
            try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        } catch {
            StoreLog.shared.log("VocabularyStore: falha ao criar diretório \(appDir.lastPathComponent): \(error)")
        }
        entries = loadEntries()
        seedDefaultsIfNeeded(in: appDir)
        captureSyncSnapshot()
    }

    /// Inicializador com DI para testes
    init(baseDirectory: URL) {
        self.baseDirectory = baseDirectory
        vocabularyFile = baseDirectory.appendingPathComponent("vocabulary.json")
        persistQueue = StorePersistQueue.shared(forFileAt: vocabularyFile)
        do {
            try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        } catch {
            StoreLog.shared.log("VocabularyStore: falha ao criar diretório \(baseDirectory.lastPathComponent): \(error)")
        }
        entries = loadEntries()
        seedDefaultsIfNeeded(in: baseDirectory)
        captureSyncSnapshot()
    }

    private func captureSyncSnapshot() {
        lastKnownEntriesByID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
    }

    // MARK: - API pública

    /// Adiciona uma entrada de vocabulário ou faz MERGE de aliases
    /// (case/diacritic-insensitive) quando o termo já existe, evitando duplicatas.
    /// `prepend: true` coloca a entrada nova ou atualizada no TOPO da lista.
    func addEntry(
        term: String,
        aliases: [String] = [],
        weight: Float = 10.0,
        context: VocabularyEntryContext = .global,
        prepend: Bool = false
    ) {
        let now = Date()
        let trimmedTerm = term.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedAliases = Self.mergeAliases(existing: [], incoming: aliases, excludingTerm: trimmedTerm)

        if !trimmedTerm.isEmpty {
            let normalizedTerm = PTBRVocabularyGuard.normalized(trimmedTerm)
            if let existingIndex = entries.firstIndex(where: {
                PTBRVocabularyGuard.normalized($0.term) == normalizedTerm
            }) {
                let merged = Self.mergeAliases(
                    existing: entries[existingIndex].aliases,
                    incoming: cleanedAliases,
                    excludingTerm: entries[existingIndex].term
                )
                entries[existingIndex].aliases = merged
                entries[existingIndex].isEnabled = true
                entries[existingIndex].updatedAt = now
                if prepend, existingIndex != 0 {
                    let updated = entries.remove(at: existingIndex)
                    entries.insert(updated, at: 0)
                }
                captureSyncSnapshot()
                saveJSON()
                onLocalMutation?()
                return
            }
        }

        let entry = VocabularyEntry(
            term: term,
            aliases: trimmedTerm.isEmpty ? aliases : cleanedAliases,
            weight: weight,
            context: context,
            createdAt: now,
            updatedAt: now,
            deletedAt: nil
        )
        if prepend {
            entries.insert(entry, at: 0)
        } else {
            entries.append(entry)
        }
        captureSyncSnapshot()
        saveJSON()
        onLocalMutation?()
    }

    /// Combina listas de aliases sem duplicatas (case/diacritic-insensitive) e
    /// removendo aliases vazios ou estritamente idênticos ao próprio termo
    /// (preservando aliases que corrigem capitalização/acentuação, ex.: `.net` → `.NET`).
    nonisolated static func mergeAliases(
        existing: [String],
        incoming: [String],
        excludingTerm term: String? = nil
    ) -> [String] {
        let exactTerm = term?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
        var seen = Set<String>()
        var result: [String] = []
        for candidate in existing + incoming {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if let exactTerm, !exactTerm.isEmpty,
               trimmed.precomposedStringWithCanonicalMapping == exactTerm {
                continue
            }
            let key = PTBRVocabularyGuard.normalized(trimmed)
            if seen.insert(key).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    /// Avalia se um termo em `.global` colide com palavras comuns do PT-BR.
    func collisionWarning(
        for term: String,
        aliases: [String] = [],
        context: VocabularyEntryContext
    ) -> VocabularyCollisionWarning? {
        PTBRVocabularyGuard.globalCollisionWarning(forTerm: term, aliases: aliases, context: context)
    }

    /// Lista todos os alertas de colisão PT-BR nas entradas `.global` habilitadas.
    func globalCollisionWarnings() -> [VocabularyCollisionWarning] {
        entries.compactMap { entry in
            guard entry.isEnabled else { return nil }
            return PTBRVocabularyGuard.globalCollisionWarning(
                forTerm: entry.term,
                aliases: entry.aliases,
                context: entry.context
            )
        }
    }

    /// Remove entradas totalmente vazias (sem termo e sem alias) — artefatos
    /// do fluxo antigo de "Adicionar termo", que criava entradas em branco no
    /// fim da lista sem o usuário perceber. Retorna quantas foram removidas.
    @discardableResult
    func removeEmptyEntries() -> Int {
        let before = entries.count
        entries.removeAll { entry in
            entry.term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && entry.aliases.allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
        let removed = before - entries.count
        if removed > 0 {
            captureSyncSnapshot()
            saveJSON()
        }
        return removed
    }

    /// Converte o texto livre de aliases do modal ("cloud code, claud code")
    /// em lista limpa: separa por vírgula/quebra de linha, apara e descarta vazios.
    static func parseAliasesInput(_ text: String) -> [String] {
        text
            .split(whereSeparator: { $0 == "," || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// Remove uma entrada de vocabulário e registra tombstone para propagação na nuvem.
    func deleteEntry(_ entry: VocabularyEntry) {
        let now = Date()
        var tombstone = entry
        tombstone.updatedAt = now
        tombstone.deletedAt = now
        deletedTombstones.removeAll { $0.id == entry.id }
        deletedTombstones.append(tombstone)
        entries.removeAll { $0.id == entry.id }
        captureSyncSnapshot()
        saveJSON()
        onLocalMutation?()
    }

    /// Constrói contexto de vocabulário para o decoder CTC em inglês a partir
    /// das entries habilitadas cujo contexto está entre as `categories` ativas.
    /// Termos com acentos PT-BR ou stopwords PT-BR são filtrados antes do CTC
    /// inglês (continuam ativos em `applyReplacements`) e cada termo recebe seu
    /// `minSimilarity` calibrado por tamanho e risco de colisão.
    func buildVocabularyContext(
        categories: Set<VocabularyEntryContext> = Set(VocabularyEntryContext.allCases)
    ) -> CustomVocabularyContext {
        let terms: [CustomVocabularyTerm] = entries
            .filter { entry in
                entry.isEnabled
                    && categories.contains(entry.context)
                    && PTBRVocabularyGuard.isEligibleForEnglishCTC(term: entry.term)
            }
            .map { entry in
                let ctcAliases = entry.aliases.filter { alias in
                    let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
                    return !trimmed.isEmpty
                        && !PTBRVocabularyGuard.containsDiacriticsOrNonASCII(trimmed)
                        && !PTBRVocabularyGuard.isPTBRStopword(trimmed)
                }
                return CustomVocabularyTerm(
                    text: entry.term,
                    weight: entry.weight,
                    aliases: ctcAliases.isEmpty ? nil : ctcAliases,
                    minSimilarity: VocabularyBiasingProfile.perTermMinSimilarity(for: entry)
                )
            }
        return CustomVocabularyContext(
            terms: terms,
            minSimilarity: VocabularyBiasingProfile.minSimilarity,
            minTermLength: VocabularyBiasingProfile.minTermLength
        )
    }

    /// Plano imutável por conjunto de categorias; recompila só após editar o
    /// vocabulário, sem centenas de regex durante cada atualização ao vivo.
    @ObservationIgnored
    private var compiledReplacements: [Set<VocabularyEntryContext>: VocabularyReplacements] = [:]

    func invalidateReplacementCache() {
        compiledReplacements.removeAll()
    }

    /// Fallback literal do context biasing. Cada trecho do texto original é
    /// substituído no máximo uma vez, sem cascatas entre termos cadastrados.
    func applyReplacements(
        to text: String,
        categories: Set<VocabularyEntryContext> = Set(VocabularyEntryContext.allCases)
    ) -> String {
        applyReplacementsWithMetadata(to: text, categories: categories).text
    }

    /// Versão com metadados: retorna o texto corrigido junto com os ranges e termos
    /// substituídos para proteger o casing em `PTBRTextNormalizer.capitalizeSentenceStarts`.
    func applyReplacementsWithMetadata(
        to text: String,
        categories: Set<VocabularyEntryContext> = Set(VocabularyEntryContext.allCases)
    ) -> VocabularyReplacements.ReplacementOutcome {
        guard !text.isEmpty else {
            return VocabularyReplacements.ReplacementOutcome(text: text, replacedRanges: [], replacedTerms: [])
        }
        let plan: VocabularyReplacements
        if let cached = compiledReplacements[categories] {
            plan = cached
        } else {
            plan = VocabularyReplacements(
                entries: entries,
                categories: categories,
                diacriticInsensitive: true,
                matchPluralSuffix: true
            )
            compiledReplacements[categories] = plan
        }
        return plan.applyWithMetadata(to: text)
    }

    /// Termos habilitados com inicial minúscula intencional (ex.: `zspeak`,
    /// `xcodebuild`, `macOS`, `topP`) para não serem capitalizados no início de frase.
    func caseSensitiveProtectedTerms(
        categories: Set<VocabularyEntryContext> = Set(VocabularyEntryContext.allCases)
    ) -> Set<String> {
        var protected: Set<String> = []
        for entry in entries where entry.isEnabled && categories.contains(entry.context) {
            let trimmed = entry.term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let first = trimmed.first, first.isLowercase else { continue }
            protected.insert(trimmed)
        }
        return protected
    }

    // MARK: - Persistência JSON

    /// Persiste entries no disco (chamado após edições inline na view)
    func save() {
        let now = Date()
        var anyModified = false
        for idx in entries.indices {
            let current = entries[idx]
            if let prev = lastKnownEntriesByID[current.id] {
                let changed = prev.term != current.term
                    || prev.aliases != current.aliases
                    || prev.weight != current.weight
                    || prev.isEnabled != current.isEnabled
                    || prev.context != current.context
                if changed {
                    entries[idx].updatedAt = now
                    anyModified = true
                }
            } else {
                entries[idx].updatedAt = now
                anyModified = true
            }
        }
        captureSyncSnapshot()
        saveJSON()
        if anyModified {
            onLocalMutation?()
        }
    }

    func syncableRecords(since: Date? = nil) -> [MacCloudVocabularyDTO] {
        let combined = entries + deletedTombstones
        return combined
            .filter { entry in
                guard let since else { return true }
                return entry.updatedAt >= since
            }
            .map { entry in
                MacCloudVocabularyDTO(
                    id: entry.id.uuidString.lowercased(),
                    term: entry.term,
                    aliases: entry.aliases,
                    weight: Double(entry.weight),
                    context: entry.context.rawValue,
                    isEnabled: entry.isEnabled,
                    createdAt: CloudISO8601.string(from: entry.createdAt),
                    updatedAt: CloudISO8601.string(from: entry.updatedAt),
                    deletedAt: entry.deletedAt.map { CloudISO8601.string(from: $0) }
                )
            }
    }

    @discardableResult
    func applyRemoteDelta(
        _ remoteItems: [MacCloudVocabularyDTO],
        rekeyedIds: [String: String] = [:],
        isInitialAccountPull: Bool = false
    ) -> Bool {
        var changed = false

        if !rekeyedIds.isEmpty {
            for idx in entries.indices {
                let key = entries[idx].id.uuidString.lowercased()
                if let canonicalStr = rekeyedIds[key],
                   let canonicalID = UUID(uuidString: canonicalStr),
                   entries[idx].id != canonicalID {
                    entries[idx].id = canonicalID
                    changed = true
                }
            }
        }

        // No pull inicial, preserva aliases locais de entradas com o mesmo termo
        // para mesclá-los com os itens remotos em vez de descartá-los.
        var localAliasesByNormalizedTerm: [String: [String]] = [:]
        if isInitialAccountPull && !remoteItems.isEmpty {
            let remoteTerms = Set(
                remoteItems
                    .filter { $0.deletedAt == nil }
                    .map { PTBRVocabularyGuard.normalized($0.term) }
            )
            for entry in entries {
                let key = PTBRVocabularyGuard.normalized(entry.term)
                if remoteTerms.contains(key), !entry.aliases.isEmpty {
                    localAliasesByNormalizedTerm[key, default: []].append(contentsOf: entry.aliases)
                }
            }
            let before = entries.count
            entries.removeAll { entry in
                remoteTerms.contains(PTBRVocabularyGuard.normalized(entry.term))
            }
            if entries.count != before {
                changed = true
            }
        }

        for remote in remoteItems {
            guard let remoteID = UUID(uuidString: remote.id) else { continue }
            let remoteUpdated = CloudISO8601.parse(remote.updatedAt) ?? Date()
            let remoteCreated = remote.createdAt.flatMap(CloudISO8601.parse) ?? remoteUpdated
            let remoteDeleted = remote.deletedAt.flatMap(CloudISO8601.parse)
            let remoteContext = VocabularyEntryContext(rawValue: remote.context ?? "global") ?? .global
            let normalizedRemoteTerm = PTBRVocabularyGuard.normalized(remote.term)
            var mergedAliases = remote.aliases
            var mergedUpdatedAt = remoteUpdated
            if remoteDeleted == nil,
               let preservedLocalAliases = localAliasesByNormalizedTerm[normalizedRemoteTerm] {
                let combined = Self.mergeAliases(
                    existing: remote.aliases,
                    incoming: preservedLocalAliases,
                    excludingTerm: remote.term
                )
                if combined.count > Self.mergeAliases(existing: remote.aliases, incoming: [], excludingTerm: remote.term).count {
                    mergedAliases = combined
                    mergedUpdatedAt = max(remoteUpdated, Date())
                }
            }
            var mapped = VocabularyEntry(
                id: remoteID,
                term: remote.term,
                aliases: mergedAliases,
                weight: Float(remote.weight ?? 10.0),
                isEnabled: remote.isEnabled,
                context: remoteContext,
                createdAt: remoteCreated,
                updatedAt: mergedUpdatedAt,
                deletedAt: remoteDeleted
            )

            if let remoteDeleted {
                if let activeIdx = entries.firstIndex(where: { $0.id == remoteID }) {
                    if remoteUpdated >= entries[activeIdx].updatedAt {
                        entries.remove(at: activeIdx)
                        changed = true
                    } else {
                        continue
                    }
                }
                if let tombIdx = deletedTombstones.firstIndex(where: { $0.id == remoteID }) {
                    if remoteUpdated >= deletedTombstones[tombIdx].updatedAt {
                        deletedTombstones[tombIdx] = mapped
                        deletedTombstones[tombIdx].deletedAt = remoteDeleted
                        changed = true
                    }
                } else {
                    deletedTombstones.append(mapped)
                    changed = true
                }
                continue
            }

            if let idx = entries.firstIndex(where: { $0.id == remoteID }) {
                if remoteUpdated >= entries[idx].updatedAt {
                    let prev = entries[idx]
                    if prev.term != mapped.term || prev.aliases != mapped.aliases || prev.weight != mapped.weight
                        || prev.isEnabled != mapped.isEnabled || prev.context != mapped.context {
                        changed = true
                    }
                    entries[idx] = mapped
                }
            } else if let sameTermIdx = entries.firstIndex(where: {
                PTBRVocabularyGuard.normalized($0.term) == normalizedRemoteTerm
            }) {
                // Colisão de mesmo termo com UUID diferente: mescla aliases locais
                // com os remotos em vez de perder o que o usuário cadastrou localmente.
                let combined = Self.mergeAliases(
                    existing: mapped.aliases,
                    incoming: entries[sameTermIdx].aliases,
                    excludingTerm: mapped.term
                )
                if combined.count > Self.mergeAliases(existing: mapped.aliases, incoming: [], excludingTerm: mapped.term).count {
                    mapped.aliases = combined
                    mapped.updatedAt = max(mapped.updatedAt, Date())
                }
                entries[sameTermIdx] = mapped
                changed = true
            } else {
                entries.insert(mapped, at: 0)
                changed = true
            }
            deletedTombstones.removeAll { $0.id == remoteID }
        }

        if changed {
            captureSyncSnapshot()
            saveJSON(completionMarkers: seedFlagURLs())
        }
        return changed
    }

    func resetForAccountSwitch() {
        entries.removeAll()
        deletedTombstones.removeAll()
        captureSyncSnapshot()
        saveJSON(completionMarkers: seedFlagURLs())
    }

    func waitForPendingSaves() {
        persistQueue.sync { }
    }

    private func seedFlagURLs() -> [URL] {
        Self.seedFlagNames.map { baseDirectory.appendingPathComponent($0) }
    }

    /// Envelope versionado: `{ schemaVersion: 1, entries: [...], tombstones?: [...] }`.
    fileprivate struct Envelope: Codable {
        let schemaVersion: Int
        let entries: [VocabularyEntry]
        let tombstones: [VocabularyEntry]?
    }

    /// Grava o envelope de forma atômica e, somente após sucesso, grava os marcadores de seed/migração.
    nonisolated private static func persistEnvelope(
        _ envelope: Envelope,
        to file: URL,
        completionMarkers: [URL]
    ) -> String? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        let data: Data
        do {
            data = try encoder.encode(envelope)
        } catch {
            StoreLog.shared.log("VocabularyStore: falha ao codificar \(file.lastPathComponent): \(error)")
            return "Não foi possível salvar o vocabulário."
        }

        do {
            try data.write(to: file, options: .atomic)
        } catch {
            StoreLog.shared.log("VocabularyStore: falha ao gravar \(file.lastPathComponent): \(error)")
            return "Não foi possível salvar o vocabulário."
        }

        writeCompletionMarkers(completionMarkers)
        return nil
    }

    nonisolated private static func writeCompletionMarkers(_ markers: [URL]) {
        let fm = FileManager.default
        for marker in markers where !fm.fileExists(atPath: marker.path) {
            do {
                try Data().write(to: marker, options: .atomic)
            } catch {
                StoreLog.shared.log("VocabularyStore: falha ao gravar flag \(marker.lastPathComponent): \(error)")
            }
        }
    }

    /// Captura snapshot no main e enfileira encode+write no background (ou síncrono em seeds/migrações).
    private func saveJSON(completionMarkers: [URL] = [], synchronous: Bool = false) {
        let envelope = Envelope(
            schemaVersion: VocabularyStoreSchema.currentVersion,
            entries: entries,
            tombstones: deletedTombstones.isEmpty ? nil : deletedTombstones
        )
        let file = vocabularyFile
        if synchronous {
            let errorMessage = persistQueue.sync {
                Self.persistEnvelope(envelope, to: file, completionMarkers: completionMarkers)
            }
            lastSaveError = errorMessage
            return
        }
        persistQueue.async { [weak self] in
            let errorMessage = Self.persistEnvelope(envelope, to: file, completionMarkers: completionMarkers)
            Task { @MainActor [weak self] in
                self?.lastSaveError = errorMessage
            }
        }
    }

    private func loadEntries() -> [VocabularyEntry] {
        // Drena writes pendentes antes de reler (testes em mesmo diretório).
        persistQueue.sync { }

        guard FileManager.default.fileExists(atPath: vocabularyFile.path) else {
            return []
        }

        let data: Data
        do {
            data = try Data(contentsOf: vocabularyFile)
        } catch {
            StoreLog.shared.log("VocabularyStore: falha ao ler \(vocabularyFile.lastPathComponent): \(error)")
            return []
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        // Formato novo (envelope).
        if let envelope = try? decoder.decode(Envelope.self, from: data) {
            if envelope.schemaVersion == VocabularyStoreSchema.currentVersion {
                deletedTombstones = envelope.tombstones ?? []
                return envelope.entries.filter { $0.deletedAt == nil }
            }
            StoreLog.shared.log("VocabularyStore: schemaVersion desconhecida \(envelope.schemaVersion); fazendo backup e começando vazio")
            StoreLog.shared.backup(fileURL: vocabularyFile)
            return []
        }

        // Formato legado (array direto) — migra para v1.
        if let legacy = try? decoder.decode([VocabularyEntry].self, from: data) {
            return legacy
        }

        StoreLog.shared.log("VocabularyStore: JSON malformado em \(vocabularyFile.lastPathComponent); fazendo backup")
        StoreLog.shared.backup(fileURL: vocabularyFile)
        return []
    }

    // MARK: - Defaults

    /// Entradas padrão da v1 — já existentes em instalações antigas.
    /// Controladas por uma flag própria para não ressuscitar termos deletados.
    private static let defaultEntriesV1: [(term: String, aliases: [String], weight: Float)] = [
        ("Claude Code", ["cloud code"], 10.0),
        ("git pull", ["git pool"], 10.0)
    ]

    /// Entradas padrão adicionadas em upgrades posteriores.
    /// Mantidas em batch separado para que instalações antigas recebam só os
    /// novos termos, sem reintroduzir defaults v1 removidos manualmente.
    private static let defaultEntriesV2: [(term: String, aliases: [String], weight: Float)] = [
        ("branch", [], 15.0),
        ("branches", [], 15.0)
    ]

    /// Primeiro pacote derivado da conversa real do usuário + PRD:
    /// comandos Git, stack Swift/macOS e termos do pipeline local de ASR/LLM.
    private static let defaultEntriesV3: [(term: String, aliases: [String], weight: Float)] = [
        ("main", [], 8.0),
        ("GitHub", ["git hub"], 12.0),
        ("git fetch", ["get fetch"], 12.0),
        ("git status", ["get status"], 12.0),
        ("git diff", ["get diff"], 12.0),
        ("git stash", ["get stash"], 12.0),
        ("git push", ["get push"], 12.0),
        ("git merge", ["get merge"], 12.0),
        ("git rebase", ["get rebase"], 12.0),
        ("git checkout", ["get checkout"], 12.0),
        ("origin/main", ["origin main"], 10.0),
        ("pull request", ["pool request"], 12.0),
        ("commit", [], 10.0),
        ("merge", [], 10.0),
        ("deploy", [], 10.0),
        ("API", ["a p i"], 12.0),
        ("endpoint", ["end point"], 10.0),
        ("TypeScript", ["type script"], 12.0),
        ("Docker", [], 10.0),
        ("Kubernetes", ["cubernetes"], 12.0),
        ("CI/CD", ["ci cd", "c i c d"], 12.0),
        ("Xcode", ["x code", "ex code"], 12.0),
        ("xcodebuild", ["x code build", "ex code build"], 12.0),
        ("Swift", [], 10.0),
        ("SwiftUI", ["swift ui", "swift u i"], 12.0),
        ("Swift Package Manager", [], 10.0),
        ("SPM", ["s p m"], 10.0),
        ("CoreML", ["core ml", "core m l"], 12.0),
        ("MLX", ["m l x"], 12.0),
        ("LLM", ["l l m"], 12.0),
        ("FluidAudio", ["fluid audio"], 12.0),
        ("AVAudioEngine", ["a v audio engine", "av audio engine"], 12.0),
        ("CGEvent", ["c g event"], 12.0),
        ("NSPasteboard", ["n s pasteboard"], 12.0),
        ("KeyboardShortcuts", ["keyboard shortcuts", "keyboard shortcut"], 10.0),
        ("LaunchAtLogin", ["launch at login"], 10.0),
        ("Parakeet TDT", ["parakeet tdt"], 12.0),
        ("Silero VAD", ["silero vad"], 12.0),
        ("HuggingFace", ["hugging face"], 10.0),
        ("Apple Silicon", [], 10.0),
        ("Apple Neural Engine", [], 10.0),
        ("ANE", ["a n e"], 10.0),
        ("macOS", ["mac os"], 10.0),
        ("MenuBarExtra", ["menu bar extra"], 10.0),
        ("UserDefaults", ["user defaults"], 10.0),
        ("snapshot", [], 8.0),
        ("snapshots", [], 8.0)
    ]

    /// Aliases novos para termos de batches antigos. Separado para não reintroduzir
    /// termos que o usuário deletou manualmente em instalações existentes.
    private static let defaultAliasUpdatesV3: [(term: String, aliases: [String])] = [
        ("git pull", ["gitpool", "get pull", "get pool"])
    ]

    /// Segundo pacote derivado de revisão/build/release do projeto.
    /// Mantido em batch separado para instalações que já semearam a v3.
    private static let defaultEntriesV4: [(term: String, aliases: [String], weight: Float)] = [
        ("Codex", ["códex"], 12.0),
        ("ChatGPT", ["chat gpt", "chat g p t"], 12.0),
        ("OpenAI", ["open ai", "open a i"], 10.0),
        ("git add", ["get add"], 12.0),
        ("git log", ["get log"], 12.0),
        ("git show", ["get show"], 12.0),
        ("git reset", ["get reset"], 10.0),
        ("git clone", ["get clone"], 10.0),
        ("git clean", ["get clean"], 10.0),
        ("fast-forward", ["fast forward"], 10.0),
        ("ff-only", ["ff only", "f f only"], 10.0),
        // Sem alias "head": o replace textual transformaria qualquer "head"
        // legítimo em fala com code-switching ("head of the team") na sigla.
        // O biasing nativo do decoder (com contexto) continua cobrindo o termo.
        ("HEAD", [], 8.0),
        ("remote", [], 8.0),
        ("upstream", [], 8.0),
        ("staged", [], 10.0),
        ("unstaged", ["un staged"], 10.0),
        ("untracked", ["un tracked"], 10.0),
        ("stash@{0}", ["stash zero"], 8.0),
        ("merge conflict", ["conflito de merge"], 10.0),
        ("workspace", ["work space"], 8.0),
        ("worktree", ["work tree"], 8.0),
        ("scheme", [], 8.0),
        ("Debug", [], 8.0),
        ("destination", [], 8.0),
        ("XCTest", ["x c test"], 10.0),
        ("Swift Testing", [], 10.0),
        ("Package.swift", ["package swift"], 10.0),
        ("Package.resolved", ["package resolved"], 10.0),
        ("DerivedData", ["derived data"], 10.0),
        ("Info.plist", ["info plist"], 10.0),
        ("entitlements", [], 8.0),
        ("DMG", ["d m g"], 10.0),
        ("ffmpeg", ["f f mpeg", "efe efe mpeg"], 10.0),
        // "opus" e "wave" são palavras comuns em inglês — como alias de
        // substituição textual, corrompiam fala legítima. Mantidos só os
        // aliases foneticamente inequívocos.
        ("OPUS", [], 8.0),
        ("M4A", ["m quatro a", "m 4 a"], 8.0),
        ("WAV", ["uav"], 8.0),
        ("pyannote", ["pai anote", "py anote"], 10.0),
        ("WeSpeaker", ["we speaker"], 10.0),
        ("diarização", ["diarization"], 8.0),
        ("speaker", [], 8.0),
        ("speakers", [], 8.0),
        ("ASR", ["a s r"], 12.0),
        ("VAD", ["v a d"], 12.0),
        ("VADManager", ["vad manager", "v a d manager"], 10.0),
        ("Prompt Mode", ["pront mode", "mode prompt"], 10.0),
        ("Modo Prompt", ["modo pront"], 10.0),
        ("prompt", ["pront"], 8.0),
        ("prompts", ["pronts"], 8.0),
        ("benchmark", ["branchmark"], 10.0),
        ("benchmarks", ["branchmarks"], 10.0),
        ("overlay", [], 10.0),
        ("hotkey", ["hot key"], 10.0),
        ("push-to-talk", ["push to talk"], 10.0),
        ("clipboard", ["clip board"], 10.0),
        ("paste", [], 8.0),
        ("Cmd+V", ["command v", "comando v"], 10.0),
        ("Accessibility", ["acessibility"], 10.0),
        ("Microphone", [], 8.0),
        ("System Settings", [], 8.0),
        ("Privacy & Security", ["privacy security"], 8.0),
        ("sandbox", [], 8.0),
        ("Keychain", ["key chain"], 8.0),
        ("Developer ID", [], 8.0),
        ("notarização", ["notarization"], 8.0)
    ]

    /// Terceiro pacote técnico focado em tuning/benchmark de assertividade.
    private static let defaultEntriesV5: [(term: String, aliases: [String], weight: Float)] = [
        ("context biasing", ["context bias"], 10.0),
        ("rescoring", ["rescore"], 10.0),
        ("decoder", [], 8.0),
        ("encoder", [], 8.0),
        ("token", [], 8.0),
        ("tokens", [], 8.0),
        ("temperature", [], 8.0),
        ("topP", ["top p"], 8.0),
        ("KV cache", ["k v cache"], 8.0),
        ("RTFx", ["r t f x"], 8.0),
        ("WER", ["w e r"], 8.0),
        ("CER", ["c e r"], 8.0),
        ("latência", ["latency"], 8.0),
        ("assertividade", [], 8.0)
    ]

    /// Semeia entradas padrão na primeira inicialização (nova instalação ou upgrade).
    /// Cada batch usa sua própria flag para permitir upgrades incrementais sem
    /// ressuscitar defaults antigos removidos pelo usuário.
    private func seedDefaultsIfNeeded(in directory: URL) {
        var pendingMarkers: [URL] = []
        var anyMutated = false

        let steps: [() -> (mutated: Bool, flagURL: URL?)] = [
            { self.seedDefaults(Self.defaultEntriesV1, flagName: ".vocab_defaults_seeded", in: directory) },
            { self.seedDefaults(Self.defaultEntriesV2, flagName: ".vocab_defaults_seeded_v2", in: directory) },
            { self.seedDefaults(Self.defaultEntriesV3, flagName: ".vocab_defaults_seeded_v3", in: directory) },
            { self.seedAliasUpdates(Self.defaultAliasUpdatesV3, flagName: ".vocab_aliases_seeded_v3", in: directory) },
            { self.seedDefaults(Self.defaultEntriesV4, flagName: ".vocab_defaults_seeded_v4", in: directory) },
            { self.seedDefaults(Self.defaultEntriesV5, flagName: ".vocab_defaults_seeded_v5", in: directory) },
            { self.seedAliasRemovals(Self.dangerousAliasRemovalsV6, flagName: ".vocab_alias_cleanup_v6", in: directory) },
            { self.migrateDefaultCommands(toDevelopmentIn: directory) },
            { self.migratePTBRHygieneV8(in: directory) },
        ]

        for step in steps {
            let result = step()
            if result.mutated {
                anyMutated = true
            }
            if let flagURL = result.flagURL {
                pendingMarkers.append(flagURL)
            }
        }

        guard !pendingMarkers.isEmpty else { return }
        if anyMutated || !FileManager.default.fileExists(atPath: vocabularyFile.path) {
            saveJSON(completionMarkers: pendingMarkers, synchronous: true)
        } else {
            Self.writeCompletionMarkers(pendingMarkers)
        }
    }

    private static let devScopedDefaultTerms: Set<String> = [
        "origin/main", "stash@{0}", "pull request",
        "main", "remote", "prompt", "prompts",
        "ANE", "pyannote", "VADManager", "MenuBarExtra", "NSPasteboard",
        "RTFx", "WER", "CER", "HEAD", "OPUS", "WAV",
    ]

    private static func defaultContext(for term: String) -> VocabularyEntryContext {
        if term.hasPrefix("git ") || devScopedDefaultTerms.contains(term) {
            return .dev
        }
        return .global
    }

    private static func defaultAliases(for term: String, previous: [String]) -> [String] {
        term == "pull request" ? previous + ["purequest"] : previous
    }

    /// Termos tóxicos de seeds antigos que sequestram português comum no CTC global
    /// (mapeados aos aliases dos seeds originais para não apagar entradas personalizadas).
    private static let toxicGlobalSeedTermsV8: [String: Set<String>] = [
        "paste": [],
        "microphone": [],
        "wespeaker": ["we speaker"],
        "notarizacao": ["notarization"],
        "diarizacao": ["diarization"],
        "latencia": ["latency"],
        "speaker": [],
        "speakers": [],
    ]

    /// Jargão técnico legítimo que precisa ficar restrito ao escopo `.dev`
    /// para não interferir em prosa PT-BR fora de IDEs/terminais/apps de IA.
    private static let moveToDevTermsV8: Set<String> = [
        "main", "remote", "prompt", "prompts",
        "ane", "pyannote", "vadmanager", "menubarextra", "nspasteboard",
        "rtfx", "wer", "cer", "head", "opus", "wav",
    ]

    /// Termos reais de IA/dev e produto semeados ou mesclados na migração v8.
    private static let seedEntriesV8: [(term: String, aliases: [String], weight: Float, context: VocabularyEntryContext)] = [
        ("zspeak", ["Zpeak", "Z Peak", "Ze Speak", "WeSpeaker", "z-speak"], 12.0, .global),
        ("Parakeet Ultra", ["paraquit ultra"], 12.0, .global),
        ("Antigravity", ["anti-gravity", "antibrary"], 12.0, .global),
        ("Swarm", ["suarme", "warmes"], 12.0, .global),
        ("Claude Code", ["Clot Code", "cloud code"], 10.0, .global),
        ("MCP", ["m c p"], 12.0, .global),
        ("cache", ["cash"], 10.0, .global),
        ("Design System", ["design City"], 10.0, .global),
        ("Nano Banana", ["nono banana", "nano banano"], 10.0, .global),
    ]

    /// Migração v8 de higiene PT-BR:
    /// 1. Remove termos tóxicos semeados em `.global` sem apagar entradas customizadas;
    /// 2. Move jargão legítimo de dev/áudio de `.global` para `.dev`;
    /// 3. Limpa aliases redundantes idênticos ao próprio termo;
    /// 4. Atualiza `Parakeet TDT` → `Parakeet Ultra`;
    /// 5. Semeia/mescla `zspeak` e termos reais de IA/dev sem duplicar entradas.
    private func migratePTBRHygieneV8(in directory: URL) -> (mutated: Bool, flagURL: URL?) {
        let flag = directory.appendingPathComponent(".vocab_ptbr_hygiene_v8")
        guard !FileManager.default.fileExists(atPath: flag.path) else { return (false, nil) }

        let now = Date()
        var mutated = false
        var migrated: [VocabularyEntry] = []
        migrated.reserveCapacity(entries.count + Self.seedEntriesV8.count)

        for var entry in entries {
            let normTerm = PTBRVocabularyGuard.normalized(entry.term)

            // 1. Remove somente termos tóxicos em `.global` que não tenham aliases customizados.
            if entry.context == .global, let allowedSeedAliases = Self.toxicGlobalSeedTermsV8[normTerm] {
                let entryAliasKeys = Set(
                    entry.aliases
                        .map { PTBRVocabularyGuard.normalized($0) }
                        .filter { !$0.isEmpty && $0 != normTerm }
                )
                if entryAliasKeys.isSubset(of: allowedSeedAliases) {
                    mutated = true
                    continue
                }
            }

            // 2. Move jargão legítimo de `.global` para `.dev`.
            if entry.context == .global, Self.moveToDevTermsV8.contains(normTerm) {
                entry.context = .dev
                entry.updatedAt = now
                mutated = true
            }

            // 3. Remove aliases redundantes idênticos ao próprio termo.
            let cleanedAliases = Self.mergeAliases(
                existing: entry.aliases,
                incoming: [],
                excludingTerm: entry.term
            )
            if cleanedAliases != entry.aliases {
                entry.aliases = cleanedAliases
                entry.updatedAt = now
                mutated = true
            }

            // 4. Atualiza Parakeet TDT → Parakeet Ultra preservando o ID/customizações.
            if normTerm == "parakeet tdt" {
                entry.term = "Parakeet Ultra"
                entry.aliases = Self.mergeAliases(
                    existing: entry.aliases.filter { PTBRVocabularyGuard.normalized($0) != "parakeet tdt" },
                    incoming: ["paraquit ultra"],
                    excludingTerm: "Parakeet Ultra"
                )
                entry.updatedAt = now
                mutated = true
            }

            migrated.append(entry)
        }

        // Consolida eventual duplicata caso o usuário já tivesse Parakeet Ultra + Parakeet TDT.
        var deduplicated: [VocabularyEntry] = []
        var indexByNormTerm: [String: Int] = [:]
        for entry in migrated {
            let key = PTBRVocabularyGuard.normalized(entry.term)
            if !key.isEmpty, let existingIdx = indexByNormTerm[key] {
                deduplicated[existingIdx].aliases = Self.mergeAliases(
                    existing: deduplicated[existingIdx].aliases,
                    incoming: entry.aliases,
                    excludingTerm: deduplicated[existingIdx].term
                )
                deduplicated[existingIdx].updatedAt = now
                mutated = true
            } else {
                if !key.isEmpty {
                    indexByNormTerm[key] = deduplicated.count
                }
                deduplicated.append(entry)
            }
        }

        // 5. Semeia ou mescla novos termos reais de IA/dev e zspeak.
        for seed in Self.seedEntriesV8 {
            let key = PTBRVocabularyGuard.normalized(seed.term)
            if let existingIdx = indexByNormTerm[key] {
                let merged = Self.mergeAliases(
                    existing: deduplicated[existingIdx].aliases,
                    incoming: seed.aliases,
                    excludingTerm: deduplicated[existingIdx].term
                )
                if merged != deduplicated[existingIdx].aliases {
                    deduplicated[existingIdx].aliases = merged
                    deduplicated[existingIdx].updatedAt = now
                    mutated = true
                }
            } else {
                let cleaned = Self.mergeAliases(existing: [], incoming: seed.aliases, excludingTerm: seed.term)
                indexByNormTerm[key] = deduplicated.count
                deduplicated.append(VocabularyEntry(
                    term: seed.term,
                    aliases: cleaned,
                    weight: seed.weight,
                    context: seed.context,
                    createdAt: now,
                    updatedAt: now
                ))
                mutated = true
            }
        }

        entries = deduplicated
        return (mutated, flag)
    }

    /// Move somente entradas cujo conteúdo coincide com os defaults anteriores.
    /// Entradas editadas, desabilitadas ou removidas continuam como o usuário deixou.
    private func migrateDefaultCommands(toDevelopmentIn directory: URL) -> (mutated: Bool, flagURL: URL?) {
        let flag = directory.appendingPathComponent(".vocab_dev_scope_v7")
        guard !FileManager.default.fileExists(atPath: flag.path) else { return (false, nil) }

        let seeds = Self.defaultEntriesV1 + Self.defaultEntriesV3 + Self.defaultEntriesV4
        let commands = Dictionary(uniqueKeysWithValues: seeds.filter { Self.defaultContext(for: $0.term) == .dev }
            .map { ($0.term, (aliases: $0.aliases, weight: $0.weight)) })
        let aliasUpdates = Dictionary(uniqueKeysWithValues: Self.defaultAliasUpdatesV3.map { ($0.term, $0.aliases) })
        var mutated = false
        var migrated = entries
        for index in migrated.indices {
            let entry = migrated[index]
            guard entry.context == .global, entry.isEnabled, let command = commands[entry.term],
                  entry.weight == command.weight,
                  Set(entry.aliases) == Set(command.aliases + (aliasUpdates[entry.term] ?? [])) else { continue }
            migrated[index].context = .dev
            migrated[index].aliases = Self.defaultAliases(for: entry.term, previous: entry.aliases)
            mutated = true
        }
        entries = migrated
        return (mutated, flag)
    }

    /// Aliases de seeds antigos que sequestravam palavras reais: "wave",
    /// "head" e "opus" são vocabulário legítimo (inglês/nomes) e viravam
    /// WAV/HEAD/OPUS em qualquer fala. Instalações novas já não os recebem;
    /// esta migração limpa o vocabulary.json de instalações existentes.
    private static let dangerousAliasRemovalsV6: [(term: String, aliases: [String])] = [
        ("WAV", ["wave"]),
        ("HEAD", ["head"]),
        ("OPUS", ["opus"])
    ]

    private func seedDefaults(
        _ defaults: [(term: String, aliases: [String], weight: Float)],
        flagName: String,
        in directory: URL
    ) -> (mutated: Bool, flagURL: URL?) {
        let flagURL = directory.appendingPathComponent(flagName)
        guard !FileManager.default.fileExists(atPath: flagURL.path) else { return (false, nil) }

        var mutated = false
        for def in defaults {
            let alreadyExists = entries.contains {
                $0.term.caseInsensitiveCompare(def.term) == .orderedSame
            }
            if !alreadyExists {
                entries.append(VocabularyEntry(
                    term: def.term,
                    aliases: Self.defaultAliases(for: def.term, previous: def.aliases),
                    weight: def.weight,
                    context: Self.defaultContext(for: def.term)
                ))
                mutated = true
            }
        }

        return (mutated, flagURL)
    }

    private func seedAliasUpdates(
        _ updates: [(term: String, aliases: [String])],
        flagName: String,
        in directory: URL
    ) -> (mutated: Bool, flagURL: URL?) {
        let flagURL = directory.appendingPathComponent(flagName)
        guard !FileManager.default.fileExists(atPath: flagURL.path) else { return (false, nil) }

        var mutated = false
        for update in updates {
            guard let entryIndex = entries.firstIndex(where: {
                $0.term.caseInsensitiveCompare(update.term) == .orderedSame
            }) else {
                continue
            }

            for alias in update.aliases {
                let alreadyExists = entries[entryIndex].aliases.contains {
                    $0.caseInsensitiveCompare(alias) == .orderedSame
                }
                if !alreadyExists {
                    entries[entryIndex].aliases.append(alias)
                    mutated = true
                }
            }
        }

        return (mutated, flagURL)
    }

    /// Remove aliases específicos de entradas existentes (migração one-shot).
    private func seedAliasRemovals(
        _ removals: [(term: String, aliases: [String])],
        flagName: String,
        in directory: URL
    ) -> (mutated: Bool, flagURL: URL?) {
        let flagURL = directory.appendingPathComponent(flagName)
        guard !FileManager.default.fileExists(atPath: flagURL.path) else { return (false, nil) }

        var mutated = false
        for removal in removals {
            guard let entryIndex = entries.firstIndex(where: {
                $0.term.caseInsensitiveCompare(removal.term) == .orderedSame
            }) else {
                continue
            }

            let before = entries[entryIndex].aliases.count
            entries[entryIndex].aliases.removeAll { alias in
                removal.aliases.contains { $0.caseInsensitiveCompare(alias) == .orderedSame }
            }
            if entries[entryIndex].aliases.count != before {
                mutated = true
            }
        }

        return (mutated, flagURL)
    }
}

// MARK: - Constants / schema

/// Versão corrente do schema persistido de `VocabularyStore`.
enum VocabularyStoreSchema {
    static let currentVersion = 1
}
