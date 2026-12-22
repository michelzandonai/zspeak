import FluidAudio
import Foundation
import Testing
@testable import zspeak

@Suite("PR #43 - Calibração CBW e Guardas PT-BR")
struct PR43CbwCalibrationTests {

    // MARK: - 1. Contrato determinístico dos thresholds e short-term taper

    @Test("VocabularyBiasingProfile fixa cbw=0.50 com atenuação cúbica para termos curtos (<5 tokens)")
    func calibratedThresholdsAndShortTermTaperContract() {
        #expect(VocabularyBiasingProfile.cbw == 0.50)
        #expect(VocabularyBiasingProfile.thresholds.cbw == 0.50)
        #expect(VocabularyBiasingProfile.thresholds.minSimilarity == VocabularyBiasingProfile.minSimilarity)
        #expect(VocabularyBiasingProfile.thresholds.minSimilarity == 0.70)
        #expect(VocabularyBiasingProfile.thresholds.marginSeconds == 0.12)

        let config = VocabularyBiasingProfile.rescorerConfig
        #expect(config.spotterRescueEnabled == false)
        #expect(config.confidentWordBiasGate == true)
        #expect(config.useAdaptiveThresholds == true)
        #expect(config.shortTermCbwTaperPivot == 5)
        #expect(config.shortTermCbwTaperExponent == 3.0)
    }

    @Test("adaptiveCbw atenua fortemente termos curtos (<5 tokens) e preserva compostos técnicos (>=5 tokens)")
    func adaptiveCbwTapersShortTermsAndPreservesCompoundTerms() {
        let config = VocabularyBiasingProfile.rescorerConfig
        let base = VocabularyBiasingProfile.cbw

        // Termos curtos (1..4 tokens CTC: ex. main=2, cache/paste/remote/prompt=3, Codex/git pull=4)
        let boost1 = config.adaptiveCbw(baseCbw: base, tokenCount: 1) // 0.50 * (1/5)^3 = 0.004
        let boost2 = config.adaptiveCbw(baseCbw: base, tokenCount: 2) // 0.50 * (2/5)^3 = 0.032
        let boost3 = config.adaptiveCbw(baseCbw: base, tokenCount: 3) // 0.50 * (3/5)^3 = 0.108
        let boost4 = config.adaptiveCbw(baseCbw: base, tokenCount: 4) // 0.50 * (4/5)^3 = 0.256

        #expect(abs(boost1 - 0.004) < 1e-4)
        #expect(abs(boost2 - 0.032) < 1e-4)
        #expect(abs(boost3 - 0.108) < 1e-4)
        #expect(abs(boost4 - 0.256) < 1e-4)

        // Termos de 5+ tokens (ex. "pull request"=5, "Claude Code"=7):
        // superam com folga o gap acústico de "pool request" (+0.13) e "Clobe Code" (+0.61),
        // mantendo margem abaixo do primeiro falso positivo PT-BR observado ("temperaturas" -> "temperature", gap +0.84).
        let boost5 = config.adaptiveCbw(baseCbw: base, tokenCount: 5) // ~0.6105
        let boost7 = config.adaptiveCbw(baseCbw: base, tokenCount: 7) // ~0.6834

        #expect(boost5 > 0.50 && boost5 < 0.70)
        #expect(boost7 > 0.61 && boost7 < 0.75)

        // Monotonicidade estrita: quanto menor o termo, menor o bônus
        #expect(boost1 < boost2 && boost2 < boost3 && boost3 < boost4 && boost4 < boost5 && boost5 < boost7)
    }

    // MARK: - 2. Guardas anti-colisão PT-BR e regressão com VocabularyStore real

    @Test("Guardas PT-BR e perTermMinSimilarity bloqueiam frases comuns colidentes com vocabulário real")
    @MainActor
    func ptbrCollisionGuardsProtectExplicitCommonPhrasesWithRealVocabulary() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pr43-vocab-guard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = VocabularyStore(baseDirectory: tmpDir)
        // Cenário adversarial: usuário recadastra termos historicamente colidentes em .global
        store.addEntry(term: "paste", aliases: [], weight: 10.0, context: .global)
        store.addEntry(term: "Microphone", aliases: [], weight: 10.0, context: .global)

        let devContext = store.buildVocabularyContext(categories: [.global, .dev])

        // Todos os termos de risco mantêm piso ultra-estrito (0.88) mesmo em .dev
        for risky in ["main", "remote", "prompt", "prompts", "paste", "Microphone"] {
            let term = try #require(
                devContext.terms.first { $0.text == risky },
                "Termo '\(risky)' deveria estar presente no contexto adversarial"
            )
            #expect(
                term.minSimilarity == VocabularyBiasingProfile.collisionRiskMinSimilarity,
                "'\(risky)' deveria exigir collisionRiskMinSimilarity (0.88)"
            )
        }

        // Frases/palavras PT-BR explícitas devem ser excluídas antes do CTC
        let protectedPTBRPhrases = [
            "a parte", "na pasta", "esta pronto", "está pronto",
            "remover", "remoto", "microfone", "mais",
            "a parte de baixo", "na pasta de documentos",
            "servidor remoto", "pelo microfone", "para remover",
        ]
        for phrase in protectedPTBRPhrases {
            #expect(
                PTBRVocabularyGuard.shouldExcludeSpanFromEnglishCTC(phrase),
                "Guarda PT-BR deveria excluir '\(phrase)' do CTC inglês"
            )
        }

        // TokenTimings reais de frases PT-BR colidentes não geram spans contendo essas palavras
        let collisionTimings: [TokenTiming] = [
            TokenTiming(token: "▁a", tokenId: 1, startTime: 0.0, endTime: 0.1, confidence: 0.99),
            TokenTiming(token: "▁parte", tokenId: 2, startTime: 0.1, endTime: 0.3, confidence: 0.99),
            TokenTiming(token: "▁na", tokenId: 3, startTime: 0.3, endTime: 0.4, confidence: 0.99),
            TokenTiming(token: "▁pasta", tokenId: 4, startTime: 0.4, endTime: 0.6, confidence: 0.99),
            TokenTiming(token: "▁esta", tokenId: 5, startTime: 0.6, endTime: 0.8, confidence: 0.99),
            TokenTiming(token: "▁pronto", tokenId: 6, startTime: 0.8, endTime: 1.0, confidence: 0.99),
            TokenTiming(token: "▁remover", tokenId: 7, startTime: 1.0, endTime: 1.3, confidence: 0.99),
            TokenTiming(token: "▁remoto", tokenId: 8, startTime: 1.3, endTime: 1.6, confidence: 0.99),
            TokenTiming(token: "▁microfone", tokenId: 9, startTime: 1.6, endTime: 2.0, confidence: 0.99),
        ]
        #expect(Transcriber.eligibleCTCSpans(from: collisionTimings).isEmpty)

        // Mesmo que o CTC propusesse substituições em palavras protegidas, resolveCTCRescoring bloqueia todas
        let forcedReplacementsJSON = """
        [
          { "originalWord": "a parte", "originalScore": -4.0, "replacementWord": "paste", "replacementScore": -3.5, "shouldReplace": true, "reason": "ctc" },
          { "originalWord": "na pasta", "originalScore": -4.0, "replacementWord": "paste", "replacementScore": -3.5, "shouldReplace": true, "reason": "ctc" },
          { "originalWord": "esta pronto", "originalScore": -4.0, "replacementWord": "prompt", "replacementScore": -3.5, "shouldReplace": true, "reason": "ctc" },
          { "originalWord": "remover", "originalScore": -4.0, "replacementWord": "remote", "replacementScore": -3.5, "shouldReplace": true, "reason": "ctc" },
          { "originalWord": "remoto", "originalScore": -4.0, "replacementWord": "remote", "replacementScore": -3.5, "shouldReplace": true, "reason": "ctc" },
          { "originalWord": "microfone", "originalScore": -4.0, "replacementWord": "Microphone", "replacementScore": -3.5, "shouldReplace": true, "reason": "ctc" }
        ]
        """
        let replacements = try JSONDecoder().decode(
            [VocabularyRescorer.RescoringResult].self,
            from: Data(forcedReplacementsJSON.utf8)
        )
        let originalSentence = "a parte na pasta esta pronto remover remoto microfone"
        let resolution = Transcriber.resolveCTCRescoring(
            originalText: originalSentence,
            rescoredText: "paste paste prompt remote remote Microphone",
            replacements: replacements,
            tokenTimings: collisionTimings
        )
        #expect(resolution.accepted.isEmpty)
        #expect(resolution.blocked.count == 6)
        #expect(resolution.text == originalSentence)
    }

    @Test("Spans técnicos compostos permanecem elegíveis sem engolir stopwords PT-BR adjacentes")
    func ptbrCollisionGuardsPreserveEligibleTechnicalSpans() {
        let timings: [TokenTiming] = [
            TokenTiming(token: "▁Depois", tokenId: 1, startTime: 0.0, endTime: 0.3, confidence: 0.99),
            TokenTiming(token: "▁abro", tokenId: 2, startTime: 0.3, endTime: 0.5, confidence: 0.99),
            TokenTiming(token: "▁um", tokenId: 3, startTime: 0.5, endTime: 0.6, confidence: 0.99),
            TokenTiming(token: "▁pool", tokenId: 4, startTime: 0.6, endTime: 0.9, confidence: 0.85),
            TokenTiming(token: "▁request", tokenId: 5, startTime: 0.9, endTime: 1.3, confidence: 0.95),
            TokenTiming(token: "▁com", tokenId: 6, startTime: 1.3, endTime: 1.5, confidence: 0.99),
            TokenTiming(token: "▁as", tokenId: 7, startTime: 1.5, endTime: 1.6, confidence: 0.99),
            TokenTiming(token: "▁altera", tokenId: 8, startTime: 1.6, endTime: 1.8, confidence: 0.99),
            TokenTiming(token: "ções.", tokenId: 9, startTime: 1.8, endTime: 2.0, confidence: 0.99),
        ]

        let spans = Transcriber.eligibleCTCSpans(from: timings)
        #expect(spans.map(\.text) == ["abro", "pool request"])
        #expect(!PTBRVocabularyGuard.shouldExcludeSpanFromEnglishCTC("pool request"))
        #expect(!PTBRVocabularyGuard.shouldExcludeSpanFromEnglishCTC("Clobe Code"))
        #expect(!PTBRVocabularyGuard.shouldExcludeSpanFromEnglishCTC("Git pool"))
    }

    // MARK: - 3. Validação real A/B nos modelos em cache (ZSPEAK_TEST_ASR_QUALITY=1)

    @Test("Modelo real corrige 'pool request' -> 'pull request' em pt-long.wav (WER 3.23% -> 0.00%) sem degradar pt-short nem silêncio", .timeLimit(.minutes(10)), .disabled(
        if: ProcessInfo.processInfo.environment["ZSPEAK_TEST_ASR_QUALITY"] != "1",
        "Ative ZSPEAK_TEST_ASR_QUALITY=1 para validar com Parakeet Ultra + Parakeet CTC 110M reais."
    ))
    func realModelPtLongFixesPoolRequestWithoutDegradingShortOrSilence() async throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
        let converter = AudioConverter()
        let ptShort = try converter.resampleAudioFile(fixtures.appendingPathComponent("pt-short.wav"))
        let ptLong = try converter.resampleAudioFile(fixtures.appendingPathComponent("pt-long.wav"))
        let silence = try converter.resampleAudioFile(fixtures.appendingPathComponent("silence.wav"))

        let shortExpected = "Olá mundo, teste de transcrição local."
        let longExpected = "Hoje preciso ajustar o pipeline de deploy no Kubernetes. Também vou revisar o banco de dados PostgreSQL e conferir o cache do Redis. Depois abro um pull request com as alterações."

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pr43-real-ab-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let (globalVocab, devVocab) = await MainActor.run {
            let store = VocabularyStore(baseDirectory: tmpDir)
            return (
                store.buildVocabularyContext(categories: [.global]),
                store.buildVocabularyContext(categories: [.global, .dev])
            )
        }

        let transcriber = Transcriber()
        try await transcriber.initialize()

        // 1) Baseline sem vocabulário configurado
        let shortRaw = try await transcriber.transcribe(ptShort, vocabularyScope: .dev)
        let longRaw = try await transcriber.transcribe(ptLong, vocabularyScope: .dev)
        let silenceRaw = try await transcriber.transcribe(silence, vocabularyScope: .dev)

        let shortRawWER = BenchmarkMetrics.wordErrorRate(expected: shortExpected, actual: shortRaw)
        let longRawWER = BenchmarkMetrics.wordErrorRate(expected: longExpected, actual: longRaw)

        // 2) Com VocabularyStore real completo (.global e [.global, .dev]) + cbw calibrado (0.50, taper p=5 e=3.0)
        try await transcriber.configureVocabulary(global: globalVocab, development: devVocab)

        let shortGlobal = try await transcriber.transcribe(ptShort, vocabularyScope: .global)
        let shortDev = try await transcriber.transcribe(ptShort, vocabularyScope: .dev)
        let longDev = try await transcriber.transcribe(ptLong, vocabularyScope: .dev)
        let silenceDev = try await transcriber.transcribe(silence, vocabularyScope: .dev)

        let shortDevWER = BenchmarkMetrics.wordErrorRate(expected: shortExpected, actual: shortDev)
        let longDevWER = BenchmarkMetrics.wordErrorRate(expected: longExpected, actual: longDev)

        print(String(format: "[PR43 REAL] pt-short raw=\"%@\" dev=\"%@\" WER=%.4f->%.4f", shortRaw, shortDev, shortRawWER, shortDevWER))
        print(String(format: "[PR43 REAL] pt-long  raw=\"%@\" WER=%.4f", longRaw, longRawWER))
        print(String(format: "[PR43 REAL] pt-long  dev=\"%@\" WER=%.4f", longDev, longDevWER))
        print(String(format: "[PR43 REAL] silence  raw=\"%@\" dev=\"%@\"", silenceRaw, silenceDev))

        // Positivo principal: 'pool request' -> 'pull request', WER cai de 3.23% para 0.00%
        #expect(longRaw.localizedCaseInsensitiveContains("pool request"))
        #expect(longDev.localizedCaseInsensitiveContains("pull request"))
        #expect(!longDev.localizedCaseInsensitiveContains("pool request"))
        #expect(longDevWER == 0.0)
        #expect(longDevWER < longRawWER)

        // Sem regressão em pt-short nem silêncio
        #expect(shortGlobal == shortRaw)
        #expect(shortDev == shortRaw)
        #expect(shortDevWER == 0.0)
        #expect(silenceDev.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        // 3) Também valida vocabulário enxuto sem alias "pool request" (similaridade textual 0.83)
        let noAliasDev = CustomVocabularyContext(
            terms: [
                CustomVocabularyTerm(text: "Kubernetes"),
                CustomVocabularyTerm(text: "PostgreSQL"),
                CustomVocabularyTerm(text: "Redis"),
                CustomVocabularyTerm(text: "pull request"),
            ],
            minSimilarity: VocabularyBiasingProfile.minSimilarity,
            minTermLength: VocabularyBiasingProfile.minTermLength
        )
        try await transcriber.configureVocabulary(global: nil, development: noAliasDev)
        let longNoAlias = try await transcriber.transcribe(ptLong, vocabularyScope: .dev)
        let longNoAliasWER = BenchmarkMetrics.wordErrorRate(expected: longExpected, actual: longNoAlias)
        print(String(format: "[PR43 REAL] pt-long (sem alias) WER=%.4f text=\"%@\"", longNoAliasWER, longNoAlias))
        #expect(longNoAlias.localizedCaseInsensitiveContains("pull request"))
        #expect(longNoAliasWER == 0.0)
    }

    @Test("Modelo real mantém ZERO falsos positivos em frases PT-BR colidentes e cotidianas (multi-voz + vocabulário real)", .timeLimit(.minutes(10)), .disabled(
        if: ProcessInfo.processInfo.environment["ZSPEAK_TEST_ASR_QUALITY"] != "1",
        "Ative ZSPEAK_TEST_ASR_QUALITY=1 para validar negativos PT-BR nos modelos reais."
    ))
    func realModelPTBRNegativesHaveZeroFalsePositivesAcrossVoices() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/say") else { return }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pr43-real-neg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let (globalVocab, devAdvVocab) = await MainActor.run {
            let store = VocabularyStore(baseDirectory: tmpDir.appendingPathComponent("vocab", isDirectory: true))
            let globalCtx = store.buildVocabularyContext(categories: [.global])
            // Cenário mais hostil: vocabulário real .global + .dev + termos historicamente colidentes
            store.addEntry(term: "paste", aliases: [], weight: 10.0, context: .global)
            store.addEntry(term: "Microphone", aliases: [], weight: 10.0, context: .global)
            let devCtx = store.buildVocabularyContext(categories: [.global, .dev])
            return (globalCtx, devCtx)
        }

        let transcriber = Transcriber()
        try await transcriber.initialize()

        let negativeSentences: [(id: String, text: String, forbidden: [String])] = [
            (
                "parte-pasta-pronta",
                "Deixa a parte de baixo pronta e guarda tudo na pasta de documentos para remover depois.",
                ["paste", "prompt", "remote"]
            ),
            (
                "pronto-remoto-microfone",
                "O relatório está pronto para remover do servidor remoto pelo microfone da sala.",
                ["prompt", "remote", "Microphone"]
            ),
            (
                "mais-parte-pasta",
                "Quero falar mais sobre essa parte da pasta que está pronto para remover.",
                ["main", "paste", "prompt", "remote"]
            ),
            (
                "temperatura-cognato",
                "A temperatura hoje está muito alta e as temperaturas vão subir bastante amanhã.",
                ["temperature"]
            ),
            (
                "brancos-brancas-cacho",
                "Os quadros brancos, as camisas brancas e o cacho de uvas estão na mesa.",
                ["branches", "branch", "cache"]
            ),
            (
                "cotidiano-maio-piscina",
                "Vamos falar mais sobre o caso da caixa no mês de maio, na piscina perto das docas.",
                ["main", "cache", "Docker", "pull"]
            ),
        ]

        let voices = [
            "Luciana",
            "Eddy (Português (Brasil))",
            "Reed (Português (Brasil))",
            "Sandy (Português (Brasil))",
            "Flo (Português (Brasil))",
        ]

        // Pré-sintetiza todos os áudios e captura baseline sem vocabulário
        var synthesized: [(id: String, samples: [Float], forbidden: [String], rawText: String)] = []
        for voice in voices {
            let tag = voice.split(separator: " ").first.map(String.init) ?? voice
            for item in negativeSentences {
                let samples = try Self.synthesizePTBR(
                    text: item.text,
                    voice: voice,
                    into: tmpDir,
                    name: "\(item.id)-\(tag)"
                )
                let raw = try await transcriber.transcribe(samples, vocabularyScope: .dev)
                synthesized.append(("\(item.id)-\(tag)", samples, item.forbidden, raw))
            }
        }

        // Ativa vocabulário real completo + adversarial e valida 0 falsos positivos em .global e .dev
        try await transcriber.configureVocabulary(global: globalVocab, development: devAdvVocab)

        var checked = 0
        for entry in synthesized {
            let withGlobal = try await transcriber.transcribe(entry.samples, vocabularyScope: .global)
            let withDev = try await transcriber.transcribe(entry.samples, vocabularyScope: .dev)
            checked += 1

            #expect(
                withGlobal == entry.rawText,
                "Falso positivo em .global [\(entry.id)]: raw=\"\(entry.rawText)\" -> \"\(withGlobal)\""
            )
            #expect(
                withDev == entry.rawText,
                "Falso positivo em .dev [\(entry.id)]: raw=\"\(entry.rawText)\" -> \"\(withDev)\""
            )
            for bad in entry.forbidden {
                #expect(
                    !withDev.localizedCaseInsensitiveContains(bad),
                    "Termo proibido '\(bad)' vazou em [\(entry.id)]: \"\(withDev)\""
                )
            }
        }
        print("[PR43 NEG] \(checked)/\(synthesized.count) clipes negativos PT-BR (5 vozes x \(negativeSentences.count) frases) com 0 falsos positivos em .global e .dev.")

        // Positivo composto: confirma que o mesmo perfil melhora compostos técnicos sem degradar
        let positivePhrase = "Vou usar o Claude Code para revisar o pull request e rodar git pull no branch main."
        let posSamples = try Self.synthesizePTBR(text: positivePhrase, voice: "Luciana", into: tmpDir, name: "pos-pr-git")
        try await transcriber.configureVocabulary(global: nil, development: nil)
        let posRaw = try await transcriber.transcribe(posSamples, vocabularyScope: .dev)
        try await transcriber.configureVocabulary(global: globalVocab, development: devAdvVocab)
        let posWithCTC = try await transcriber.transcribe(posSamples, vocabularyScope: .dev)

        let posRawWER = BenchmarkMetrics.wordErrorRate(expected: positivePhrase, actual: posRaw)
        let posCTCWER = BenchmarkMetrics.wordErrorRate(expected: positivePhrase, actual: posWithCTC)
        print(String(format: "[PR43 POS] composto raw=\"%@\" (WER=%.4f) -> ctc=\"%@\" (WER=%.4f)", posRaw, posRawWER, posWithCTC, posCTCWER))
        #expect(posCTCWER < posRawWER)
        #expect(posCTCWER == 0.0)
        #expect(posWithCTC.localizedCaseInsensitiveContains("Claude Code"))
        #expect(posWithCTC.localizedCaseInsensitiveContains("pull request"))
        #expect(posWithCTC.localizedCaseInsensitiveContains("git pull"))
        #expect(!posWithCTC.localizedCaseInsensitiveContains("Codex"))
    }

    // MARK: - Helpers

    private static func synthesizePTBR(text: String, voice: String, into dir: URL, name: String) throws -> [Float] {
        let wavURL = dir.appendingPathComponent("\(name).wav")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        process.arguments = ["-v", voice, "-o", wavURL.path, "--data-format=LEI16@16000", text]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "PR43CbwCalibrationTests.say", code: Int(process.terminationStatus))
        }
        return try AudioConverter().resampleAudioFile(wavURL)
    }
}
