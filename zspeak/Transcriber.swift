import CoreML
import Foundation
import FluidAudio
import os

/// Reconhecimento local com Parakeet Ultra via FluidAudio e Core ML.
actor Transcriber {
    static let modelName = "Parakeet Ultra"
    /// Duração a partir da qual arquivos usam o caminho long-form (`dualDecodeArbitration` + `transcribeDiskBacked`).
    static let longAudioThresholdSeconds: Double = 30.0
    /// No macOS (Apple Silicon desktop), o encoder Conformer em `.cpuAndGPU` é
    /// ~24% mais rápido e neutro em WER segundo o benchmark do FluidAudio 0.18.3.
    #if os(macOS)
    static let preferredEncoderComputeUnits: MLComputeUnits = .cpuAndGPU
    #else
    static let preferredEncoderComputeUnits: MLComputeUnits = .cpuAndNeuralEngine
    #endif

    private static let logger = Logger(subsystem: "com.zspeak", category: "Transcriber")

    private struct PreparedVocabulary {
        let signature: Data
        let session: VocabularyBoostingSession
    }

    private var asrManager: AsrManager?
    /// Instância dedicada para prévia ao vivo — reutilizada entre gravações
    /// para evitar recriar `AsrManager` e re-aquecer `sharedMLArrayCache` a cada ditado.
    private var previewAsrManager: AsrManager?
    /// Instância dedicada para arquivos longos (`> 30s`) com `dualDecodeArbitration: true`.
    private var longFormAsrManager: AsrManager?
    /// Serializa o uso dos `MLModel`s compartilhados entre preview, batch e long-form,
    /// priorizando requisições finais sobre prévias enfileiradas.
    private let modelGate = ModelExecutionGate()
    private var asrModels: AsrModels?
    private var ctcModels: CtcModels?
    private var ctcLoadTask: Task<CtcModels, Error>?
    private var vocabularySessions: [VocabularyEntryContext: PreparedVocabulary] = [:]
    private var vocabularyRevision = 0
    var isReady: Bool { asrManager != nil }

    /// Cache exclusivo do zspeak. Cada modelo tem seu próprio subdiretório.
    private static let modelsDirectory: URL = {
        SafePath.firstURL(for: .applicationSupportDirectory)
            .appendingPathComponent("zspeak", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
    }()

    private static let ctcModelsDirectory = modelsDirectory
        .appendingPathComponent(Repo.parakeetCtc110m.folderName, isDirectory: true)

    func initialize() async throws {
        guard asrManager == nil else { return }

        let models = try await AsrModels.downloadAndLoad(
            to: Self.modelsDirectory.appendingPathComponent(Repo.parakeetUltra.folderName, isDirectory: true),
            version: .ultra,
            encoderComputeUnits: Self.preferredEncoderComputeUnits
        )
        // Carregar os pesos não executa o grafo Core ML. Faz a primeira predição
        // antes de anunciar o modelo pronto, com a mesma janela da primeira prévia.
        // A entrada é silêncio sintético e o decoder é descartado ao fim da chamada.
        let previewManager = AsrManager(config: .default, models: models)
        let warmupStarted = ContinuousClock.now
        let warmupSamples = 16_000 + CumulativeLiveTranscriptionSession.leadingPaddingSamples
            + CumulativeLiveTranscriptionSession.trailingPaddingSamples
        _ = try await Self.decode([Float](repeating: 0, count: warmupSamples), using: previewManager)
        try Task.checkCancellation()
        Self.logger.info("Prévia preparada em \(String(describing: warmupStarted.duration(to: .now)), privacy: .public)")
        asrManager = AsrManager(config: .default, models: models)
        previewAsrManager = previewManager
        longFormAsrManager = AsrManager(
            config: ASRConfig(dualDecodeArbitration: true),
            models: models
        )
        asrModels = models
        Self.logger.info("Modelo ASR pronto: \(Self.modelName, privacy: .public) (encoder=.cpuAndGPU)")
    }

    /// Prepara o vocabulário fora da gravação e preserva o contexto por destino.
    /// O perfil de desenvolvimento inclui as entradas globais.
    func configureVocabulary(
        global: CustomVocabularyContext?, development: CustomVocabularyContext?
    ) async throws {
        guard asrManager != nil else { throw TranscriberError.notInitialized }

        vocabularyRevision += 1
        let revision = vocabularyRevision
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var pending: [(scope: VocabularyEntryContext, context: CustomVocabularyContext, signature: Data)] = []
        var ready: [VocabularyEntryContext: PreparedVocabulary] = [:]

        let scopes: [(VocabularyEntryContext, CustomVocabularyContext?)] = [
            (.global, global), (.dev, development)
        ]
        for (scope, context) in scopes {
            guard let context, !context.terms.isEmpty else { continue }
            // Os parâmetros ficam no perfil central. A assinatura inclui os termos
            // na ordem original, com pesos, aliases, minSimilarity e tokens.
            let signature = try encoder.encode(context.terms)
            if let cached = vocabularySessions[scope], cached.signature == signature {
                ready[scope] = cached
            } else {
                pending.append((scope, context, signature))
            }
        }

        // Mudanças removem o contexto obsoleto antes de qualquer suspensão.
        // Se o CTC falhar, a transcrição continua com os aliases no pós-processamento.
        vocabularySessions = ready
        guard !pending.isEmpty else { return }
        let ctc = try await loadCtcModelsIfNeeded()
        for item in pending {
            guard revision == vocabularyRevision else { return }
            if let identical = ready.values.first(where: { $0.signature == item.signature }) {
                ready[item.scope] = identical
                continue
            }
            let session = try await VocabularyBoostingSession(
                vocabulary: item.context,
                ctcModels: ctc,
                config: VocabularyBiasingProfile.rescorerConfig,
                thresholds: VocabularyBiasingProfile.thresholds
            )
            ready[item.scope] = PreparedVocabulary(signature: item.signature, session: session)
        }
        guard revision == vocabularyRevision else { return }
        vocabularySessions = ready
    }

    func transcribe(_ samples: [Float]) async throws -> String {
        try await transcribe(samples, vocabularyScope: .global)
    }

    /// Chave em UserDefaults para ativar o filtro de script `.portuguese` (`TokenLanguageFilter`)
    /// no decoder TDT v3 do Parakeet Ultra:
    /// `defaults write com.zspeak.app asrScriptFilterPortugueseEnabled -bool YES`.
    ///
    /// Avaliação (FluidAudio 0.18.3, `TokenLanguageFilter.swift` + `TdtDecoderV3.swift`):
    /// - Compatível com PT-BR acentuado (Latin-1 `0x00A0...0x00FF`) e termos em inglês (ASCII `0x0020...0x007F`),
    ///   além de ignorar `blankId` e suportar `.ultra`.
    /// - Risco sem benchmark A/B de áudio real: `matches(_:script: .latin)` rejeita pontuação
    ///   tipográfica fora de Latin-1 (ex.: `’` U+2019, `–`/`—` U+2013/U+2014, `…` U+2026), podendo
    ///   substituir esses tokens por outro candidato do top-K. Default seguro: `nil` (desligado).
    static let scriptFilterDefaultsKey = "asrScriptFilterPortugueseEnabled"

    nonisolated static func preferredLanguageHint(defaults: UserDefaults = .standard) -> Language? {
        defaults.bool(forKey: scriptFilterDefaultsKey) ? .portuguese : nil
    }

    private let languageHintProvider: @Sendable () -> Language?

    init(languageHintProvider: @escaping @Sendable () -> Language? = { Transcriber.preferredLanguageHint() }) {
        self.languageHintProvider = languageHintProvider
    }

    func transcribe(_ samples: [Float], vocabularyScope: VocabularyEntryContext) async throws -> String {
        guard let manager = asrManager else { throw TranscriberError.notInitialized }
        let language = languageHintProvider()

        let result = try await modelGate.withLock(priority: .high) {
            try await Self.decode(samples, using: manager, language: language)
        }
        return await applyCTCRescoringIfEligible(
            result: result,
            samples: samples,
            vocabularyScope: vocabularyScope
        )
    }

    /// Transcrição de arquivos longos em memória usando `dualDecodeArbitration: true`
    /// e acompanhamento de progresso via `AsrManager.transcriptionProgressStream`.
    func transcribeLongForm(
        _ samples: [Float],
        vocabularyScope: VocabularyEntryContext = .dev,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> String {
        guard let manager = resolvedLongFormManager() else { throw TranscriberError.notInitialized }
        let language = languageHintProvider()

        let progressTask = await startProgressForwarding(for: manager, onProgress: onProgress)
        defer { progressTask?.cancel() }

        let result = try await modelGate.withLock(priority: .high) {
            try await Self.decode(samples, using: manager, language: language)
        }
        progressTask?.cancel()
        onProgress?(1.0)
        return await applyCTCRescoringIfEligible(
            result: result,
            samples: samples,
            vocabularyScope: vocabularyScope
        )
    }

    /// Transcrição disk-backed para arquivos longos (`> 30s`) mantendo uso constante
    /// de memória, com `dualDecodeArbitration: true` e progresso real via
    /// `AsrManager.transcriptionProgressStream`.
    ///
    /// Nota: o modo disk-backed não mantém `[Float]` em RAM para o rescorer CTC;
    /// o vocabulário em arquivos longos é aplicado pelo pós-processamento determinístico
    /// em `FileTranscriptionCoordinator`. `vocabularyScope` é preservado na assinatura
    /// para simetria de API e futura compatibilidade com CTC em streaming.
    func transcribeFileDiskBacked(
        url: URL,
        vocabularyScope: VocabularyEntryContext = .dev,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> String {
        _ = vocabularyScope
        guard let manager = resolvedLongFormManager() else { throw TranscriberError.notInitialized }
        let language = languageHintProvider()

        let progressTask = await startProgressForwarding(for: manager, onProgress: onProgress)
        defer { progressTask?.cancel() }

        let result = try await modelGate.withLock(priority: .high) {
            var decoder = try TdtDecoderState(decoderLayers: await manager.decoderLayerCount)
            return try await manager.transcribeDiskBacked(url, decoderState: &decoder, language: language)
        }
        progressTask?.cancel()
        onProgress?(1.0)
        return result.text
    }

    /// Prévia ao vivo sem rescoring CTC para manter latência mínima durante a fala.
    func transcribePreview(_ samples: [Float]) async throws -> String {
        guard let manager = resolvedPreviewManager() else { throw TranscriberError.notInitialized }
        let language = languageHintProvider()
        return try await modelGate.withLock(priority: .preview, checkCancellation: true) {
            try await Self.decode(samples, using: manager, language: language).text
        }
    }

    func startLiveTranscription(
        onUpdate: @escaping @Sendable (LiveTranscriptionUpdate) -> Void
    ) async throws -> any LiveTranscriptionSession {
        guard let manager = resolvedPreviewManager() else { throw TranscriberError.notInitialized }
        let gate = modelGate
        let language = languageHintProvider()

        // Reutiliza o mesmo `AsrManager` entre gravações (evita re-prewarm a cada ditado).
        // Cada prévia reprocessa a janela ativa; o CTC roda uma vez no resultado final.
        // O gate impede predições simultâneas sobre os mesmos `MLModel`s no ANE/GPU.
        return CumulativeLiveTranscriptionSession(
            transcribePreview: { samples in
                try await gate.withLock(priority: .preview, checkCancellation: true) {
                    try await Self.decode(samples, using: manager, language: language).text
                }
            },
            onUpdate: onUpdate
        )
    }

    enum TranscriberError: LocalizedError {
        case notInitialized

        var errorDescription: String? {
            "Modelo de transcrição não foi inicializado"
        }
    }

    // MARK: - Rescoring CTC com guarda PT-BR

    private func applyCTCRescoringIfEligible(
        result: ASRResult,
        samples: [Float],
        vocabularyScope: VocabularyEntryContext
    ) async -> String {
        let timings = result.tokenTimings ?? []
        guard let vocabulary = vocabularySessions[vocabularyScope]?.session, !timings.isEmpty else {
            return result.text
        }

        // Remove spans com acentos PT-BR ou stopwords PT-BR antes de checar candidatos:
        // evita disparar inferência CTC quando a única semelhança era português comum.
        let eligibleTimings = Self.filterTokenTimingsForEnglishCTC(timings)
        guard !eligibleTimings.isEmpty,
              vocabulary.hasCTCRescoringCandidates(text: result.text, tokenTimings: eligibleTimings)
        else { return result.text }

        guard let rescored = await vocabulary.rescore(
            text: result.text,
            tokenTimings: timings,
            audioSamples: samples
        ) else {
            return result.text
        }

        let resolution = Self.resolveCTCRescoring(
            originalText: result.text,
            rescoredText: rescored.text,
            replacements: rescored.replacements,
            tokenTimings: timings
        )
        if !resolution.accepted.isEmpty || !resolution.blocked.isEmpty {
            Self.logger.info(
                "CTC: \(resolution.accepted.count, privacy: .public) substituições aplicadas, \(resolution.blocked.count, privacy: .public) bloqueadas pela guarda PT-BR."
            )
        }
        return resolution.text
    }

    struct CTCRescoringResolution: Sendable {
        let text: String
        let accepted: [VocabularyRescorer.RescoringResult]
        let blocked: [VocabularyRescorer.RescoringResult]
    }

    /// Serializador cooperativo de acesso aos `MLModel`s compartilhados do Parakeet.
    actor ModelExecutionGate {
        enum Priority {
            case high
            case preview
        }

        private var isBusy = false
        private var highWaiters: [CheckedContinuation<Void, Never>] = []
        private var previewWaiters: [CheckedContinuation<Void, Never>] = []

        func withLock<T: Sendable>(
            priority: Priority,
            checkCancellation: Bool = false,
            operation: @Sendable () async throws -> T
        ) async throws -> T {
            await acquire(priority: priority)
            defer { release() }
            if checkCancellation {
                try Task.checkCancellation()
            }
            return try await operation()
        }

        private func acquire(priority: Priority) async {
            guard isBusy else {
                isBusy = true
                return
            }
            await withCheckedContinuation { continuation in
                switch priority {
                case .high:
                    highWaiters.append(continuation)
                case .preview:
                    previewWaiters.append(continuation)
                }
            }
        }

        private func release() {
            if !highWaiters.isEmpty {
                highWaiters.removeFirst().resume()
            } else if !previewWaiters.isEmpty {
                previewWaiters.removeFirst().resume()
            } else {
                isBusy = false
            }
        }
    }

    private struct WordSpan {
        let stripped: String
        let innerRange: Range<String.Index>
    }

    private struct DiffHunk {
        let origRange: Range<Int>
        let resRange: Range<Int>
    }

    private struct IndexedEdit {
        let range: Range<String.Index>
        let replacement: String
    }

    /// Agrupa `TokenTiming` por palavra usando marcador SentencePiece `▁` ou espaço.
    private nonisolated static func wordGroups(from tokenTimings: [TokenTiming]) -> [[TokenTiming]] {
        var groups: [[TokenTiming]] = []
        var current: [TokenTiming] = []
        for timing in tokenTimings {
            let token = timing.token
            if token.isEmpty || token == "<blank>" || token == "<pad>" { continue }
            let startsWord = token.hasPrefix("▁") || token.hasPrefix(" ") || current.isEmpty
            if startsWord, !current.isEmpty {
                groups.append(current)
                current = []
            }
            current.append(timing)
        }
        if !current.isEmpty {
            groups.append(current)
        }
        return groups
    }

    /// Filtra `TokenTiming` agrupados por palavra (marcador SentencePiece `▁` ou espaço)
    /// descartando palavras com acentos PT-BR ou stopwords/palavras comuns protegidas em PT-BR.
    nonisolated static func filterTokenTimingsForEnglishCTC(_ tokenTimings: [TokenTiming]) -> [TokenTiming] {
        guard !tokenTimings.isEmpty else { return [] }

        let groups = wordGroups(from: tokenTimings)
        var filtered: [TokenTiming] = []
        filtered.reserveCapacity(tokenTimings.count)
        for group in groups {
            let word = group
                .map { $0.token.replacingOccurrences(of: "▁", with: "") }
                .joined()
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !PTBRVocabularyGuard.shouldExcludeSpanFromEnglishCTC(word) {
                filtered.append(contentsOf: group)
            }
        }
        return filtered
    }

    /// Reconcilia o resultado do CTC bloqueando substituições sobre palavras
    /// protegidas em PT-BR (acentos ou stopwords/palavras comuns) e preservando
    /// as substituições legítimas aplicadas por range/offset em ordem reversa.
    nonisolated static func resolveCTCRescoring(
        originalText: String,
        rescoredText: String,
        replacements: [VocabularyRescorer.RescoringResult],
        tokenTimings: [TokenTiming] = []
    ) -> CTCRescoringResolution {
        let applied = replacements.filter { $0.shouldReplace && $0.replacementWord != nil }
        guard !applied.isEmpty else {
            return CTCRescoringResolution(text: originalText, accepted: [], blocked: [])
        }

        var accepted: [VocabularyRescorer.RescoringResult] = []
        var blocked: [VocabularyRescorer.RescoringResult] = []
        var tagged: [(item: VocabularyRescorer.RescoringResult, isBlocked: Bool)] = []
        tagged.reserveCapacity(applied.count)
        for item in applied {
            let isBlocked = PTBRVocabularyGuard.shouldExcludeSpanFromEnglishCTC(item.originalWord)
            if isBlocked {
                blocked.append(item)
            } else {
                accepted.append(item)
            }
            tagged.append((item: item, isBlocked: isBlocked))
        }

        if blocked.isEmpty {
            return CTCRescoringResolution(text: rescoredText, accepted: accepted, blocked: [])
        }
        if accepted.isEmpty {
            return CTCRescoringResolution(text: originalText, accepted: [], blocked: blocked)
        }

        // Caso misto: resolve offsets exatos a partir dos `tokenTimings` + diff de palavras
        // contra `rescoredText` e aplica apenas edições aceitas em ordem reversa.
        let origSpans = alignedWordSpans(in: originalText, tokenTimings: tokenTimings)
        let resSpans = tokenizeWordSpans(in: rescoredText)
        let hunks = computeDiffHunks(
            original: origSpans.map { normalizedComparisonWord($0.stripped) },
            rescored: resSpans.map { normalizedComparisonWord($0.stripped) }
        )

        var matchedHunks = Set<Int>()
        var matchedItems = Set<Int>()
        var claimedOrigIndices = IndexSet()
        var pendingEdits: [IndexedEdit] = []

        // 1ª passagem: pareia hunks exatos com itens aceitos ou bloqueados em ordem.
        for (hunkIdx, hunk) in hunks.enumerated() {
            let origTokens = origSpans[hunk.origRange].map { normalizedComparisonWord($0.stripped) }
            let resTokens = resSpans[hunk.resRange].map { normalizedComparisonWord($0.stripped) }
            guard !origTokens.isEmpty else { continue }

            if let itemIdx = tagged.indices.first(where: { idx in
                guard !matchedItems.contains(idx) else { return false }
                let entry = tagged[idx].item
                guard let replacement = entry.replacementWord else { return false }
                return normalizedComparisonTokens(entry.originalWord) == origTokens
                    && normalizedComparisonTokens(replacement) == resTokens
            }) {
                matchedHunks.insert(hunkIdx)
                matchedItems.insert(itemIdx)
                claimedOrigIndices.insert(integersIn: hunk.origRange)
                if !tagged[itemIdx].isBlocked,
                   let replacement = tagged[itemIdx].item.replacementWord,
                   let range = spanRange(for: hunk.origRange, in: origSpans) {
                    pendingEdits.append(IndexedEdit(range: range, replacement: replacement))
                }
            }
        }

        // 2ª passagem: itens aceitos restantes cuja diferença foi parcialmente absorvida
        // pelo diff (ex.: `"foo"` -> `"foo bar"`). Ancora na ocorrência livre mais próxima
        // de um hunk não pareado que contenha os tokens adicionados/trocados.
        let unmatchedHunks = hunks.indices.filter { !matchedHunks.contains($0) }
        for itemIdx in tagged.indices where !matchedItems.contains(itemIdx) && !tagged[itemIdx].isBlocked {
            let entry = tagged[itemIdx].item
            guard let replacement = entry.replacementWord else { continue }
            let origTokens = normalizedComparisonTokens(entry.originalWord)
            let resTokens = normalizedComparisonTokens(replacement)
            guard !origTokens.isEmpty else { continue }

            if let match = bestWordRangeNearUnmatchedHunk(
                origTokens: origTokens,
                resTokens: resTokens,
                origSpans: origSpans,
                resSpans: resSpans,
                hunks: hunks,
                unmatchedHunks: unmatchedHunks,
                matchedHunks: matchedHunks,
                claimedOrigIndices: claimedOrigIndices
            ) {
                matchedItems.insert(itemIdx)
                matchedHunks.insert(match.hunkIndex)
                claimedOrigIndices.insert(integersIn: match.wordRange)
                if let range = spanRange(for: match.wordRange, in: origSpans) {
                    pendingEdits.append(IndexedEdit(range: range, replacement: replacement))
                }
            }
        }

        // 3ª passagem (fallback conservador): se o `rescoredText` não permitiu alinhar
        // algum item aceito, avança o cursor sem reiniciar do início da frase e pula
        // posições já reivindicadas por itens bloqueados.
        var blockedClaimed = claimedOrigIndices
        for itemIdx in tagged.indices where !matchedItems.contains(itemIdx) && tagged[itemIdx].isBlocked {
            let origTokens = normalizedComparisonTokens(tagged[itemIdx].item.originalWord)
            if let wordRange = findWordRange(
                matching: origTokens,
                in: origSpans,
                from: 0,
                excluding: blockedClaimed
            ) {
                blockedClaimed.insert(integersIn: wordRange)
                matchedItems.insert(itemIdx)
            }
        }

        var fallbackCursor = 0
        for itemIdx in tagged.indices where !matchedItems.contains(itemIdx) && !tagged[itemIdx].isBlocked {
            let entry = tagged[itemIdx].item
            guard let replacement = entry.replacementWord else { continue }
            let origTokens = normalizedComparisonTokens(entry.originalWord)
            guard !origTokens.isEmpty else { continue }
            if let wordRange = findWordRange(
                matching: origTokens,
                in: origSpans,
                from: fallbackCursor,
                excluding: blockedClaimed
            ) {
                blockedClaimed.insert(integersIn: wordRange)
                fallbackCursor = wordRange.upperBound
                if let range = spanRange(for: wordRange, in: origSpans) {
                    pendingEdits.append(IndexedEdit(range: range, replacement: replacement))
                }
            }
        }

        // Aplica em ordem reversa de offset para não deslocar índices anteriores.
        var reconstructed = originalText
        let sortedEdits = pendingEdits.sorted { $0.range.lowerBound > $1.range.lowerBound }
        var lastLowerBound: String.Index?
        for edit in sortedEdits {
            if let lastLowerBound, edit.range.upperBound > lastLowerBound {
                continue
            }
            reconstructed.replaceSubrange(edit.range, with: edit.replacement)
            lastLowerBound = edit.range.lowerBound
        }
        return CTCRescoringResolution(text: reconstructed, accepted: accepted, blocked: blocked)
    }

    private nonisolated static func alignedWordSpans(
        in text: String,
        tokenTimings: [TokenTiming]
    ) -> [WordSpan] {
        guard !tokenTimings.isEmpty else {
            return tokenizeWordSpans(in: text)
        }
        let groups = wordGroups(from: tokenTimings)
        guard !groups.isEmpty else {
            return tokenizeWordSpans(in: text)
        }

        var spans: [WordSpan] = []
        spans.reserveCapacity(groups.count)
        var cursor = text.startIndex

        for group in groups {
            let rawWord = group
                .map { $0.token.replacingOccurrences(of: "▁", with: "") }
                .joined()
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawWord.isEmpty else { continue }
            let stripped = stripEdgePunctuation(rawWord)
            let target = stripped.isEmpty ? rawWord : stripped
            guard let found = text.range(
                of: target,
                options: [.caseInsensitive, .diacriticInsensitive],
                range: cursor..<text.endIndex
            ) else {
                // Se algum token divergir do texto final, tokeniza o próprio texto.
                return tokenizeWordSpans(in: text)
            }
            spans.append(WordSpan(
                stripped: String(text[found]),
                innerRange: found
            ))
            cursor = found.upperBound
        }

        return spans.isEmpty ? tokenizeWordSpans(in: text) : spans
    }

    private nonisolated static func tokenizeWordSpans(in text: String) -> [WordSpan] {
        var spans: [WordSpan] = []
        var index = text.startIndex
        while index < text.endIndex {
            while index < text.endIndex, text[index].isWhitespace {
                index = text.index(after: index)
            }
            let start = index
            while index < text.endIndex, !text[index].isWhitespace {
                index = text.index(after: index)
            }
            guard start < index else { break }
            let innerRange = trimEdgePunctuation(in: text, range: start..<index)
            let slice = String(text[innerRange])
            spans.append(WordSpan(
                stripped: slice,
                innerRange: innerRange
            ))
        }
        return spans
    }

    private nonisolated static func trimEdgePunctuation(
        in text: String,
        range: Range<String.Index>
    ) -> Range<String.Index> {
        let trimSet = CharacterSet.punctuationCharacters.union(.symbols)
        var lower = range.lowerBound
        var upper = range.upperBound
        while lower < upper, text[lower].unicodeScalars.allSatisfy({ trimSet.contains($0) }) {
            lower = text.index(after: lower)
        }
        while upper > lower {
            let prev = text.index(before: upper)
            if text[prev].unicodeScalars.allSatisfy({ trimSet.contains($0) }) {
                upper = prev
            } else {
                break
            }
        }
        return lower < upper ? lower..<upper : range
    }

    private nonisolated static func stripEdgePunctuation(_ word: String) -> String {
        word.trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.symbols))
    }

    private nonisolated static func normalizedComparisonWord(_ word: String) -> String {
        stripEdgePunctuation(word)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private nonisolated static func normalizedComparisonTokens(_ phrase: String) -> [String] {
        phrase
            .split(whereSeparator: { $0.isWhitespace })
            .map { normalizedComparisonWord(String($0)) }
            .filter { !$0.isEmpty }
    }

    private nonisolated static func computeDiffHunks(
        original: [String],
        rescored: [String]
    ) -> [DiffHunk] {
        let diff = rescored.difference(from: original)
        var removedIndices = Set<Int>()
        var insertedIndices = Set<Int>()
        for change in diff {
            switch change {
            case .remove(let offset, _, _):
                removedIndices.insert(offset)
            case .insert(let offset, _, _):
                insertedIndices.insert(offset)
            }
        }

        var hunks: [DiffHunk] = []
        var i = 0
        var j = 0
        while i < original.count || j < rescored.count {
            if removedIndices.contains(i) || insertedIndices.contains(j) {
                let startI = i
                let startJ = j
                while i < original.count && removedIndices.contains(i) {
                    i += 1
                }
                while j < rescored.count && insertedIndices.contains(j) {
                    j += 1
                }
                hunks.append(DiffHunk(origRange: startI..<i, resRange: startJ..<j))
            } else {
                i += 1
                j += 1
            }
        }
        return hunks
    }

    private nonisolated static func bestWordRangeNearUnmatchedHunk(
        origTokens: [String],
        resTokens: [String],
        origSpans: [WordSpan],
        resSpans: [WordSpan],
        hunks: [DiffHunk],
        unmatchedHunks: [Int],
        matchedHunks: Set<Int>,
        claimedOrigIndices: IndexSet
    ) -> (wordRange: Range<Int>, hunkIndex: Int)? {
        for hunkIdx in unmatchedHunks where !matchedHunks.contains(hunkIdx) {
            let hunk = hunks[hunkIdx]
            let resHunkTokens = resSpans[hunk.resRange].map { normalizedComparisonWord($0.stripped) }
            guard !resHunkTokens.isEmpty,
                  resHunkTokens.allSatisfy({ resTokens.contains($0) })
            else { continue }

            let candidates = allWordRanges(
                matching: origTokens,
                in: origSpans,
                excluding: claimedOrigIndices
            )
            guard !candidates.isEmpty else { continue }

            let anchor = hunk.origRange.lowerBound
            let best = candidates.min { lhs, rhs in
                distance(from: lhs, to: anchor) < distance(from: rhs, to: anchor)
            }
            if let best, distance(from: best, to: anchor) <= 1 {
                return (wordRange: best, hunkIndex: hunkIdx)
            }
        }
        return nil
    }

    private nonisolated static func distance(from range: Range<Int>, to index: Int) -> Int {
        if index < range.lowerBound {
            return range.lowerBound - index
        }
        if index > range.upperBound {
            return index - range.upperBound
        }
        return 0
    }

    private nonisolated static func allWordRanges(
        matching target: [String],
        in spans: [WordSpan],
        excluding claimed: IndexSet
    ) -> [Range<Int>] {
        guard !target.isEmpty, spans.count >= target.count else { return [] }
        var matches: [Range<Int>] = []
        for start in 0...(spans.count - target.count) {
            let candidate = start..<(start + target.count)
            if claimed.intersects(integersIn: candidate) { continue }
            var equal = true
            for offset in 0..<target.count {
                if normalizedComparisonWord(spans[start + offset].stripped) != target[offset] {
                    equal = false
                    break
                }
            }
            if equal {
                matches.append(candidate)
            }
        }
        return matches
    }

    private nonisolated static func findWordRange(
        matching target: [String],
        in spans: [WordSpan],
        from startIndex: Int,
        excluding claimed: IndexSet
    ) -> Range<Int>? {
        guard !target.isEmpty, spans.count >= target.count, startIndex <= spans.count - target.count else {
            return nil
        }
        for start in max(0, startIndex)...(spans.count - target.count) {
            let candidate = start..<(start + target.count)
            if claimed.intersects(integersIn: candidate) { continue }
            var equal = true
            for offset in 0..<target.count {
                if normalizedComparisonWord(spans[start + offset].stripped) != target[offset] {
                    equal = false
                    break
                }
            }
            if equal {
                return candidate
            }
        }
        return nil
    }

    private nonisolated static func spanRange(
        for wordRange: Range<Int>,
        in spans: [WordSpan]
    ) -> Range<String.Index>? {
        guard !wordRange.isEmpty,
              wordRange.lowerBound >= 0,
              wordRange.upperBound <= spans.count else { return nil }
        return spans[wordRange.lowerBound].innerRange.lowerBound..<spans[wordRange.upperBound - 1].innerRange.upperBound
    }

    // MARK: - Helpers internos

    private func resolvedPreviewManager() -> AsrManager? {
        if let previewAsrManager { return previewAsrManager }
        if let asrModels {
            let manager = AsrManager(config: .default, models: asrModels)
            previewAsrManager = manager
            return manager
        }
        return asrManager
    }

    private func resolvedLongFormManager() -> AsrManager? {
        if let longFormAsrManager { return longFormAsrManager }
        if let asrModels {
            let manager = AsrManager(config: ASRConfig(dualDecodeArbitration: true), models: asrModels)
            longFormAsrManager = manager
            return manager
        }
        return asrManager
    }

    private func startProgressForwarding(
        for manager: AsrManager,
        onProgress: (@Sendable (Double) -> Void)?
    ) async -> Task<Void, Never>? {
        guard let onProgress else { return nil }
        let stream = await manager.transcriptionProgressStream
        return Task.detached {
            do {
                for try await value in stream {
                    guard !Task.isCancelled else { break }
                    onProgress(min(1.0, max(0.0, value)))
                }
            } catch {
                // O erro da transcrição é propagado pelo método principal.
            }
        }
    }

    private static func decode(
        _ samples: [Float],
        using manager: AsrManager,
        language: Language? = nil
    ) async throws -> ASRResult {
        var decoder = try TdtDecoderState(decoderLayers: await manager.decoderLayerCount)
        return try await manager.transcribe(samples, decoderState: &decoder, language: language)
    }

    private func loadCtcModelsIfNeeded() async throws -> CtcModels {
        if let ctcModels { return ctcModels }
        if let ctcLoadTask { return try await ctcLoadTask.value }

        let task = Task {
            try await CtcModels.downloadAndLoad(to: Self.ctcModelsDirectory, variant: .ctc110m)
        }
        ctcLoadTask = task
        defer { ctcLoadTask = nil }

        let models = try await task.value
        ctcModels = models
        return models
    }
}
