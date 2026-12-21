import Foundation
import Observation

/// Entrada persistida de vocabulário customizado no iOS.
public struct IOSVocabularyEntry: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var term: String
    public var aliases: [String]
    public var weight: Float
    public var context: String
    public var isEnabled: Bool
    public let createdAt: Date
    public var updatedAt: Date
    public var deletedAt: Date?

    public init(
        id: UUID = UUID(),
        term: String,
        aliases: [String] = [],
        weight: Float = 10.0,
        context: String = "global",
        isEnabled: Bool = true,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        deletedAt: Date? = nil
    ) {
        self.id = id
        self.term = term
        self.aliases = aliases
        self.weight = weight
        self.context = context
        self.isEnabled = isEnabled
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        term = try container.decode(String.self, forKey: .term)
        aliases = try container.decodeIfPresent([String].self, forKey: .aliases) ?? []
        weight = try container.decodeIfPresent(Float.self, forKey: .weight) ?? 10.0
        context = try container.decodeIfPresent(String.self, forKey: .context) ?? "global"
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        let created = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        createdAt = created
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? created
        deletedAt = try container.decodeIfPresent(Date.self, forKey: .deletedAt)
    }
}

/// Plano imutável para substituições literais de aliases em uma passagem única, preservando literais técnicos.
public struct IOSVocabularyReplacements: Sendable {
    private struct Replacement: Sendable {
        let term: String
        let priority: Int
        let supportsOptionalPlural: Bool
    }

    private let regex: NSRegularExpression?
    private let termsByAlias: [String: Replacement]
    private let unicodeRules: [(regex: NSRegularExpression, replacement: Replacement)]
    private let fallbackPatterns: [(pattern: String, replacement: Replacement)]

    public init(entries: [IOSVocabularyEntry]) {
        var pairs: [(alias: String, term: String, length: Int, isExplicitAlias: Bool, order: Int)] = []
        for entry in entries where entry.isEnabled && entry.deletedAt == nil {
            let term = entry.term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty else { continue }
            for alias in entry.aliases {
                let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                pairs.append((trimmed, term, trimmed.count, true, pairs.count))
            }
            pairs.append((term, term, term.count, false, pairs.count))
        }
        pairs.sort {
            if $0.length != $1.length { return $0.length > $1.length }
            if $0.isExplicitAlias != $1.isExplicitAlias { return $0.isExplicitAlias }
            return $0.order < $1.order
        }

        var replacements: [String: Replacement] = [:]
        var alternatives: [String] = []
        var seenPatterns: Set<Data> = []
        var unicodeRules: [(regex: NSRegularExpression, replacement: Replacement)] = []
        var fallbackPatterns: [(pattern: String, replacement: Replacement)] = []

        for (priority, pair) in pairs.enumerated() {
            let key = Self.lookupKey(pair.alias)
            let supportsPlural = Self.canAcceptOptionalPlural(key)
            let replacement = replacements[key] ?? Replacement(
                term: pair.term,
                priority: priority,
                supportsOptionalPlural: supportsPlural
            )
            replacements[key] = replacement

            let basePattern = Self.literalPattern(for: pair.alias)
            let pattern = supportsPlural ? "\(basePattern)(?:s)?" : basePattern
            if seenPatterns.insert(Data(pattern.utf8)).inserted {
                alternatives.append(pattern)
                let anchored = "\\A(?:\(pattern))\\z"
                fallbackPatterns.append((anchored, replacement))
                if !pair.alias.utf8.allSatisfy({ $0 < 128 }),
                   let individual = try? NSRegularExpression(pattern: anchored, options: [.caseInsensitive]) {
                    unicodeRules.append((individual, replacement))
                }
            }
        }

        self.termsByAlias = replacements
        self.unicodeRules = unicodeRules
        self.fallbackPatterns = fallbackPatterns

        guard !alternatives.isEmpty else {
            self.regex = nil
            return
        }

        let pattern = "(?<![\\p{L}\\p{N}\\p{M}\\p{Pc}])(?:\(alternatives.joined(separator: "|")))(?![\\p{L}\\p{N}\\p{M}\\p{Pc}])"
        self.regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    public func apply(to text: String) -> String {
        guard !text.isEmpty, let regex else { return text }
        let original = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: original.length))
        guard !matches.isEmpty else { return text }

        var result = ""
        result.reserveCapacity(text.utf8.count)
        var cursor = 0
        let literals = IOSTextLiteralProtection.ranges(in: text)
        var literalIndex = 0

        for match in matches {
            while literalIndex < literals.count, NSMaxRange(literals[literalIndex]) <= match.range.location {
                literalIndex += 1
            }
            if literalIndex < literals.count, literals[literalIndex].location < NSMaxRange(match.range) {
                continue
            }
            let alias = original.substring(with: match.range)
            guard let matchResult = replacement(for: alias) else { continue }
            result += original.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            result += matchResult.replacement.term
            if matchResult.isPlural && !matchResult.replacement.term.lowercased().hasSuffix("s") {
                result += "s"
            }
            cursor = NSMaxRange(match.range)
        }
        result += original.substring(from: cursor)
        return result
    }

    private func replacement(for alias: String) -> (replacement: Replacement, isPlural: Bool)? {
        let key = Self.lookupKey(alias)
        let exact = termsByAlias[key]
        if let exact {
            return (exact, false)
        }
        if key.count >= 4, key.hasSuffix("s") {
            let singularKey = String(key.dropLast())
            if let singular = termsByAlias[singularKey], singular.supportsOptionalPlural {
                return (singular, true)
            }
        }
        let range = NSRange(location: 0, length: (alias as NSString).length)
        for rule in unicodeRules {
            if rule.regex.firstMatch(in: alias, range: range) != nil {
                let isPlural = rule.replacement.supportsOptionalPlural && key.hasSuffix("s") &&
                    termsByAlias[key] == nil
                return (rule.replacement, isPlural)
            }
        }
        for rule in fallbackPatterns {
            guard let regex = try? NSRegularExpression(pattern: rule.pattern, options: [.caseInsensitive]),
                  regex.firstMatch(in: alias, range: range) != nil else { continue }
            let isPlural = rule.replacement.supportsOptionalPlural && key.hasSuffix("s") &&
                termsByAlias[key] == nil
            return (rule.replacement, isPlural)
        }
        return nil
    }

    private static func canAcceptOptionalPlural(_ folded: String) -> Bool {
        guard folded.count >= 3, let last = folded.last else { return false }
        return last.isLetter && last != "s"
    }

    private static func lookupKey(_ alias: String) -> String {
        alias.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            .precomposedStringWithCanonicalMapping
    }

    private static func literalPattern(for alias: String) -> String {
        if alias.utf8.allSatisfy({ $0 < 128 }) {
            return NSRegularExpression.escapedPattern(for: alias)
        }
        return alias.map { character in
            let original = String(character)
            let composed = original.precomposedStringWithCanonicalMapping
            let decomposed = original.decomposedStringWithCanonicalMapping
            var seen: Set<Data> = []
            let variants = [original, composed, decomposed].filter {
                seen.insert(Data($0.utf8)).inserted
            }.map { NSRegularExpression.escapedPattern(for: $0) }
            return variants.count == 1 ? variants[0] : "(?:\(variants.joined(separator: "|")))"
        }.joined()
    }
}

private enum IOSVocabularyPersistQueue {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var queues: [String: DispatchQueue] = [:]
    nonisolated(unsafe) private static var pendingWrites: [String: Int] = [:]

    static func shared(for fileURL: URL) -> DispatchQueue {
        let key = fileURL.standardizedFileURL.path
        lock.lock()
        defer { lock.unlock() }
        if let existing = queues[key] {
            return existing
        }
        let queue = DispatchQueue(label: "com.michelzandonai.zspeak.vocabulary-io.\(queues.count)", qos: .utility)
        queues[key] = queue
        return queue
    }

    static func enqueue(for fileURL: URL, on queue: DispatchQueue, work: @escaping () -> Void) {
        let key = fileURL.standardizedFileURL.path
        lock.lock()
        pendingWrites[key, default: 0] += 1
        lock.unlock()
        queue.async {
            defer {
                lock.lock()
                let next = (pendingWrites[key] ?? 1) - 1
                if next <= 0 {
                    pendingWrites.removeValue(forKey: key)
                } else {
                    pendingWrites[key] = next
                }
                lock.unlock()
            }
            work()
        }
    }

    /// Evita `ioQueue.sync {}` no cold start quando não há escrita pendente para este arquivo.
    static func flushIfPending(for fileURL: URL, on queue: DispatchQueue) {
        let key = fileURL.standardizedFileURL.path
        lock.lock()
        let hasPending = (pendingWrites[key] ?? 0) > 0
        lock.unlock()
        guard hasPending else { return }
        queue.sync {}
    }
}

/// Persistência e curadoria local de vocabulário customizado no iPhone (sobrevive a atualizações OTA).
@MainActor
@Observable
public final class IOSVocabularyStore {
    private struct Envelope: Codable {
        let schemaVersion: Int
        let entries: [IOSVocabularyEntry]
    }

    public private(set) var entries: [IOSVocabularyEntry] = [] {
        didSet {
            compiledReplacements = nil
        }
    }

    public var activeCount: Int {
        entries.filter(\.isEnabled).count
    }

    public var onLocalMutation: (@MainActor () -> Void)?
    public var onLocalRecordMutated: (@MainActor (UUID) -> Void)?

    private var storedRecords: [IOSVocabularyEntry] = []
    let baseDirectory: URL
    private let vocabularyFile: URL
    private let seedMarkerFile: URL
    @ObservationIgnored
    private var compiledReplacements: IOSVocabularyReplacements?
    @ObservationIgnored
    private let ioQueue: DispatchQueue

    public init(baseDirectory: URL? = nil) {
        let resolvedDir: URL
        if let baseDirectory {
            resolvedDir = baseDirectory
        } else if let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: PairingConfigStore.appGroupID
        ) {
            resolvedDir = container
        } else if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            resolvedDir = appSupport.appendingPathComponent("zspeak", isDirectory: true)
        } else {
            resolvedDir = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak", isDirectory: true)
        }

        self.baseDirectory = resolvedDir
        self.vocabularyFile = resolvedDir.appendingPathComponent("vocabulary.json")
        self.seedMarkerFile = resolvedDir.appendingPathComponent(".vocab_ios_defaults_seeded_v1")
        self.ioQueue = IOSVocabularyPersistQueue.shared(for: self.vocabularyFile)
        try? FileManager.default.createDirectory(at: resolvedDir, withIntermediateDirectories: true)

        self.storedRecords = loadEntries()
        self.entries = self.storedRecords.filter { $0.deletedAt == nil }
        seedDefaultsIfNeeded()
    }

    private func refreshVisibleEntries() {
        entries = storedRecords.filter { $0.deletedAt == nil }
    }

    public static func parseAliasesInput(_ text: String) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for piece in text.split(whereSeparator: { $0 == "," || $0 == "\n" || $0 == ";" }) {
            let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    private static func normalizedMergeKey(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "pt_BR"))
    }

    private static func mergeAliases(_ base: [String], _ extra: [String]) -> [String] {
        var seen: Set<String> = []
        var merged: [String] = []
        for alias in base + extra {
            let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if seen.insert(normalizedMergeKey(trimmed)).inserted {
                merged.append(trimmed)
            }
        }
        return merged
    }

    public func addEntry(term: String, aliasesText: String, prepend: Bool = true) {
        let trimmedTerm = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTerm.isEmpty else { return }
        let aliases = Self.parseAliasesInput(aliasesText)
        let now = Date()

        // Faz merge de aliases quando já existe entrada ativa com o mesmo termo.
        let targetKey = Self.normalizedMergeKey(trimmedTerm)
        if let existingIdx = storedRecords.firstIndex(where: {
            $0.deletedAt == nil && Self.normalizedMergeKey($0.term) == targetKey
        }) {
            storedRecords[existingIdx].aliases = Self.mergeAliases(storedRecords[existingIdx].aliases, aliases)
            storedRecords[existingIdx].isEnabled = true
            storedRecords[existingIdx].updatedAt = now
            let mutatedID = storedRecords[existingIdx].id
            refreshVisibleEntries()
            saveJSON()
            onLocalRecordMutated?(mutatedID)
            onLocalMutation?()
            return
        }

        let entry = IOSVocabularyEntry(
            term: trimmedTerm,
            aliases: aliases,
            weight: 10.0,
            context: "global",
            isEnabled: true,
            createdAt: now,
            updatedAt: now,
            deletedAt: nil
        )
        if prepend {
            storedRecords.insert(entry, at: 0)
        } else {
            storedRecords.append(entry)
        }
        refreshVisibleEntries()
        saveJSON()
        onLocalRecordMutated?(entry.id)
        onLocalMutation?()
    }

    public func updateEntry(id: UUID, term: String, aliasesText: String, isEnabled: Bool) {
        let trimmedTerm = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTerm.isEmpty,
              let index = storedRecords.firstIndex(where: { $0.id == id && $0.deletedAt == nil }) else {
            return
        }
        storedRecords[index].term = trimmedTerm
        storedRecords[index].aliases = Self.parseAliasesInput(aliasesText)
        storedRecords[index].isEnabled = isEnabled
        storedRecords[index].updatedAt = Date()
        refreshVisibleEntries()
        saveJSON()
        onLocalRecordMutated?(id)
        onLocalMutation?()
    }

    public func toggleEntry(id: UUID) {
        guard let index = storedRecords.firstIndex(where: { $0.id == id && $0.deletedAt == nil }) else { return }
        storedRecords[index].isEnabled.toggle()
        storedRecords[index].updatedAt = Date()
        refreshVisibleEntries()
        saveJSON()
        onLocalRecordMutated?(id)
        onLocalMutation?()
    }

    public func deleteEntry(id: UUID) {
        guard let index = storedRecords.firstIndex(where: { $0.id == id && $0.deletedAt == nil }) else {
            return
        }
        let now = Date()
        storedRecords[index].deletedAt = now
        storedRecords[index].updatedAt = now
        refreshVisibleEntries()
        saveJSON()
        onLocalRecordMutated?(id)
        onLocalMutation?()
    }

    @discardableResult
    public func restoreMissingDefaults() -> Int {
        var added = 0
        let now = Date()
        for def in Self.defaultSeeds {
            let exists = storedRecords.contains {
                $0.deletedAt == nil && $0.term.caseInsensitiveCompare(def.term) == .orderedSame
            }
            if !exists {
                storedRecords.append(IOSVocabularyEntry(
                    term: def.term,
                    aliases: def.aliases,
                    weight: 10.0,
                    context: "global",
                    isEnabled: true,
                    createdAt: now,
                    updatedAt: now,
                    deletedAt: nil
                ))
                added += 1
            }
        }
        if added > 0 {
            refreshVisibleEntries()
            saveJSON()
            onLocalMutation?()
        }
        try? Data().write(to: seedMarkerFile, options: .atomic)
        return added
    }

    public func syncableRecords(since: Date? = nil) -> [CloudVocabularyDTO] {
        syncableRecords(ids: nil, since: since)
    }

    public func syncableRecords(ids: Set<String>?, since: Date? = nil) -> [CloudVocabularyDTO] {
        let formatter = Self.isoFormatter()
        let normalizedIDs = ids.map { Set($0.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }) }
        return storedRecords
            .filter { record in
                let lowerID = record.id.uuidString.lowercased()
                if let normalizedIDs {
                    return normalizedIDs.contains(lowerID)
                }
                guard let since else { return true }
                return record.updatedAt >= since
            }
            .map { record in
                CloudVocabularyDTO(
                    id: record.id.uuidString.lowercased(),
                    term: record.term,
                    aliases: record.aliases,
                    weight: Double(record.weight),
                    context: record.context,
                    isEnabled: record.isEnabled,
                    createdAt: formatter.string(from: record.createdAt),
                    updatedAt: formatter.string(from: record.updatedAt),
                    deletedAt: record.deletedAt.map { formatter.string(from: $0) }
                )
            }
    }

    @discardableResult
    public func applyRemoteDelta(
        _ remoteItems: [CloudVocabularyDTO],
        rekeyedIds: [String: String] = [:],
        isInitialAccountPull: Bool = false
    ) -> Bool {
        var changed = false

        if !rekeyedIds.isEmpty {
            for idx in storedRecords.indices {
                let currentKey = storedRecords[idx].id.uuidString.lowercased()
                if let canonicalStr = rekeyedIds[currentKey],
                   let canonicalId = UUID(uuidString: canonicalStr),
                   storedRecords[idx].id != canonicalId {
                    storedRecords[idx].id = canonicalId
                    changed = true
                }
            }
        }

        var preservedLocalAliasesByTerm: [String: [String]] = [:]
        if isInitialAccountPull && !remoteItems.isEmpty {
            // Coleta aliases customizados adicionados localmente a termos de defaultSeeds ANTES
            // de descartar seeds não editados, evitando perder personalizações do usuário no pull inicial.
            let defaultAliasesByTerm: [String: Set<String>] = Dictionary(
                uniqueKeysWithValues: Self.defaultSeeds.map { seed in
                    (
                        Self.normalizedMergeKey(seed.term),
                        Set(seed.aliases.map { Self.normalizedMergeKey($0) })
                    )
                }
            )
            let remoteActiveTerms = Set(
                remoteItems
                    .filter { $0.deletedAt == nil }
                    .map { Self.normalizedMergeKey($0.term) }
            )

            storedRecords.removeAll { record in
                guard record.deletedAt == nil else { return false }
                let key = Self.normalizedMergeKey(record.term)
                guard let defaultKeys = defaultAliasesByTerm[key] else {
                    return false
                }
                let customAliases = record.aliases.filter { !defaultKeys.contains(Self.normalizedMergeKey($0)) }
                if !customAliases.isEmpty {
                    // Preserva aliases customizados para mesclar no registro remoto (ou mantém entrada se não existir na nuvem).
                    preservedLocalAliasesByTerm[key] = Self.mergeAliases(
                        preservedLocalAliasesByTerm[key] ?? [],
                        customAliases
                    )
                    return remoteActiveTerms.contains(key)
                }
                return true
            }
            changed = true
        }

        for remote in remoteItems {
            guard let remoteID = UUID(uuidString: remote.id) else { continue }
            let remoteUpdatedAt = Self.parseISO(remote.updatedAt) ?? Date()
            let remoteCreatedAt = remote.createdAt.flatMap(Self.parseISO) ?? remoteUpdatedAt
            let remoteDeletedAt = remote.deletedAt.flatMap(Self.parseISO)
            let termKey = Self.normalizedMergeKey(remote.term)
            let preservedCustomAliases = (remoteDeletedAt == nil) ? (preservedLocalAliasesByTerm[termKey] ?? []) : []
            let remoteAliasesWithPreserved = Self.mergeAliases(remote.aliases, preservedCustomAliases)
            let addedPreservedAliases = remoteAliasesWithPreserved.count > Self.mergeAliases(remote.aliases, []).count

            let remoteEntry = IOSVocabularyEntry(
                id: remoteID,
                term: remote.term,
                aliases: remoteAliasesWithPreserved,
                weight: Float(remote.weight ?? 10.0),
                context: remote.context ?? "global",
                isEnabled: remote.isEnabled,
                createdAt: remoteCreatedAt,
                updatedAt: addedPreservedAliases ? Date() : remoteUpdatedAt,
                deletedAt: remoteDeletedAt
            )

            if let idx = storedRecords.firstIndex(where: { $0.id == remoteID }) {
                if storedRecords[idx].deletedAt != nil, remoteDeletedAt == nil,
                   remoteUpdatedAt <= storedRecords[idx].updatedAt { continue }
                if remoteUpdatedAt >= storedRecords[idx].updatedAt || addedPreservedAliases {
                    let combinedAliases = Self.mergeAliases(remoteEntry.aliases, storedRecords[idx].aliases)
                    let finalEntry = IOSVocabularyEntry(
                        id: remoteEntry.id,
                        term: remoteEntry.term,
                        aliases: combinedAliases,
                        weight: remoteEntry.weight,
                        context: remoteEntry.context,
                        isEnabled: remoteEntry.isEnabled,
                        createdAt: remoteEntry.createdAt,
                        updatedAt: (addedPreservedAliases || combinedAliases.count > remoteEntry.aliases.count) ? Date() : remoteEntry.updatedAt,
                        deletedAt: remoteEntry.deletedAt
                    )
                    if storedRecords[idx] != finalEntry {
                        storedRecords[idx] = finalEntry
                        changed = true
                    }
                    if addedPreservedAliases {
                        onLocalRecordMutated?(remoteID)
                    }
                }
            } else if remoteDeletedAt == nil,
                      let termMatchIdx = storedRecords.firstIndex(where: {
                          $0.deletedAt == nil && Self.normalizedMergeKey($0.term) == termKey
                      }) {
                // Faz merge de aliases locais com os remotos em vez de descartar customizações locais.
                let mergedAliases = Self.mergeAliases(remoteEntry.aliases, storedRecords[termMatchIdx].aliases)
                let hadExtraLocalAliases = mergedAliases.count > Self.mergeAliases(remote.aliases, []).count
                storedRecords[termMatchIdx] = IOSVocabularyEntry(
                    id: remoteEntry.id,
                    term: remoteEntry.term,
                    aliases: mergedAliases,
                    weight: remoteEntry.weight,
                    context: remoteEntry.context,
                    isEnabled: remoteEntry.isEnabled,
                    createdAt: remoteEntry.createdAt,
                    updatedAt: hadExtraLocalAliases ? Date() : remoteEntry.updatedAt,
                    deletedAt: nil
                )
                if hadExtraLocalAliases {
                    onLocalRecordMutated?(remoteEntry.id)
                }
                changed = true
            } else {
                storedRecords.insert(remoteEntry, at: 0)
                if addedPreservedAliases {
                    onLocalRecordMutated?(remoteID)
                }
                changed = true
            }
        }

        if changed {
            try? Data().write(to: seedMarkerFile, options: .atomic)
            refreshVisibleEntries()
            saveJSON()
        }
        return changed
    }

    public func resetForAccountSwitch(seedDefaults: Bool = false) {
        storedRecords.removeAll()
        if !seedDefaults {
            try? Data().write(to: seedMarkerFile, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: seedMarkerFile)
            _ = restoreMissingDefaults()
        }
        refreshVisibleEntries()
        saveJSON()
    }

    private static func isoFormatter() -> ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }

    private static func parseISO(_ raw: String) -> Date? {
        let withFrac = isoFormatter()
        if let d = withFrac.date(from: raw) { return d }
        return ISO8601DateFormatter().date(from: raw)
    }

    public func currentReplacementsSnapshot() -> IOSVocabularyReplacements {
        if let compiledReplacements {
            return compiledReplacements
        }
        let compiled = IOSVocabularyReplacements(entries: entries)
        compiledReplacements = compiled
        return compiled
    }

    public func applyReplacements(to text: String) -> String {
        guard !text.isEmpty else { return text }
        return currentReplacementsSnapshot().apply(to: text)
    }

    public func protectedLowercaseTerms() -> Set<String> {
        Set(
            entries
                .filter { $0.isEnabled && $0.deletedAt == nil }
                .map { $0.term.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { $0.first?.isLowercase == true }
        )
    }

    private func seedDefaultsIfNeeded() {
        guard !FileManager.default.fileExists(atPath: seedMarkerFile.path) else { return }
        _ = restoreMissingDefaults()
    }

    private func loadEntries() -> [IOSVocabularyEntry] {
        IOSVocabularyPersistQueue.flushIfPending(for: vocabularyFile, on: ioQueue)
        guard FileManager.default.fileExists(atPath: vocabularyFile.path),
              let data = try? Data(contentsOf: vocabularyFile),
              !data.isEmpty else {
            return []
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let envelope = try? decoder.decode(Envelope.self, from: data) {
            return envelope.entries
        }
        if let legacy = try? decoder.decode([IOSVocabularyEntry].self, from: data) {
            return legacy
        }
        return []
    }

    private func saveJSON() {
        let snapshot = storedRecords
        let file = vocabularyFile
        IOSVocabularyPersistQueue.enqueue(for: file, on: ioQueue) {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let envelope = Envelope(schemaVersion: 2, entries: snapshot)
            guard let data = try? encoder.encode(envelope) else { return }
            do {
                try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            } catch {
                // Ignora falha pontual de I/O para não interromper a UI.
            }
        }
    }

    /// Termos técnicos seguros alinhados à higiene PT-BR (sem termos tóxicos/legados que colidem com português comum).
    public static let defaultSeeds: [(term: String, aliases: [String])] = [
        ("zspeak", ["Zpeak", "Z Peak", "Ze Speak", "WeSpeaker", "z-speak", "z peak", "z speak", "zespik"]),
        ("Claude Code", ["Clot Code", "cloud code"]),
        ("Swarm", ["suarme", "warmes"]),
        ("MCP", ["m c p"]),
        ("Design System", ["design City"]),
        ("Nano Banana", ["nono banana", "nano banano"]),
        ("Codex", ["códex"]),
        ("ChatGPT", ["chat gpt", "chat g p t"]),
        ("OpenAI", ["open ai", "open a i"]),
        ("GitHub", ["git hub"]),
        ("git pull", ["git pool", "gitpool", "get pull", "get pool"]),
        ("git fetch", ["get fetch"]),
        ("git status", ["get status"]),
        ("git diff", ["get diff"]),
        ("git stash", ["get stash"]),
        ("git push", ["get push"]),
        ("git merge", ["get merge"]),
        ("git rebase", ["get rebase"]),
        ("git checkout", ["get checkout"]),
        ("git add", ["get add"]),
        ("git log", ["get log"]),
        ("git show", ["get show"]),
        ("git reset", ["get reset"]),
        ("git clone", ["get clone"]),
        ("git clean", ["get clean"]),
        ("origin/main", ["origin main"]),
        ("pull request", ["pool request", "purequest"]),
        ("fast-forward", ["fast forward"]),
        ("ff-only", ["ff only", "f f only"]),
        ("unstaged", ["un staged"]),
        ("untracked", ["un tracked"]),
        ("stash@{0}", ["stash zero"]),
        ("merge conflict", ["conflito de merge"]),
        ("API", ["a p i"]),
        ("endpoint", ["end point"]),
        ("TypeScript", ["type script"]),
        ("Docker", []),
        ("Kubernetes", ["cubernetes"]),
        ("CI/CD", ["ci cd", "c i c d"]),
        ("Xcode", ["x code", "ex code"]),
        ("xcodebuild", ["x code build", "ex code build"]),
        ("Swift", []),
        ("SwiftUI", ["swift ui", "swift u i"]),
        ("SPM", ["s p m"]),
        ("CoreML", ["core ml", "core m l"]),
        ("MLX", ["m l x"]),
        ("LLM", ["l l m"]),
        ("FluidAudio", ["fluid audio"]),
        ("AVAudioEngine", ["a v audio engine", "av audio engine"]),
        ("Parakeet Ultra", ["parakeet ultra"]),
        ("Silero VAD", ["silero vad"]),
        ("HuggingFace", ["hugging face"]),
        ("macOS", ["mac os"]),
        ("UserDefaults", ["user defaults"]),
        ("ASR", ["a s r"]),
        ("VAD", ["v a d"]),
        ("KV cache", ["k v cache"]),
        ("topP", ["top p"]),
        ("XCTest", ["x c test"]),
        ("Package.swift", ["package swift"]),
        ("Package.resolved", ["package resolved"]),
        ("DerivedData", ["derived data"]),
        ("Info.plist", ["info plist"]),
        ("ffmpeg", ["f f mpeg", "efe efe mpeg"]),
        ("M4A", ["m quatro a", "m 4 a"]),
        ("benchmark", ["branchmark"]),
        ("benchmarks", ["branchmarks"]),
        ("hotkey", ["hot key"]),
        ("push-to-talk", ["push to talk"]),
        ("clipboard", ["clip board"]),
        ("Keychain", ["key chain"]),
    ]
}
