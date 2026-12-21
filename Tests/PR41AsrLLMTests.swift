import FluidAudio
import Foundation
import MLXLMCommon
import Testing
@testable import zspeak

@Suite("PR #41 - ASR, VAD, CTC, LLM, PT-BR e Vocabulary")
struct PR41AsrLLMTests {

    // MARK: - 1. CTC spans contíguos (sem achatar não-adjacentes / sem stopword no span)

    @Test("eligibleCTCSpans quebra em stopwords/acentos sem achatar palavras não adjacentes")
    func eligibleCTCSpansBreaksAtStopwordsAndAccents() {
        let timings: [TokenTiming] = [
            TokenTiming(token: "▁deploy", tokenId: 1, startTime: 0.0, endTime: 0.2, confidence: 0.9),
            TokenTiming(token: "▁pipeline", tokenId: 2, startTime: 0.2, endTime: 0.4, confidence: 0.9),
            TokenTiming(token: "▁um", tokenId: 3, startTime: 0.4, endTime: 0.5, confidence: 0.9),
            TokenTiming(token: "▁pool", tokenId: 4, startTime: 0.5, endTime: 0.8, confidence: 0.9),
            TokenTiming(token: "▁request", tokenId: 5, startTime: 0.8, endTime: 1.2, confidence: 0.9),
            TokenTiming(token: "▁com", tokenId: 6, startTime: 1.2, endTime: 1.4, confidence: 0.9),
            TokenTiming(token: "▁altera", tokenId: 7, startTime: 1.4, endTime: 1.6, confidence: 0.9),
            TokenTiming(token: "ções.", tokenId: 8, startTime: 1.6, endTime: 1.9, confidence: 0.9),
            TokenTiming(token: "▁Redis", tokenId: 9, startTime: 2.0, endTime: 2.4, confidence: 0.9),
        ]

        let spans = Transcriber.eligibleCTCSpans(from: timings)
        #expect(spans.count == 3)
        #expect(spans[0].text == "deploy pipeline")
        #expect(spans[0].wordRange == 0..<2)
        #expect(spans[1].text == "pool request")
        #expect(spans[1].wordRange == 3..<5)
        #expect(spans[2].text == "Redis")
        #expect(spans[2].wordRange == 7..<8)
        // Compatibilidade do filtro plano existente
        #expect(Transcriber.filterTokenTimingsForEnglishCTC(timings).map(\.token) == [
            "▁deploy", "▁pipeline", "▁pool", "▁request", "▁Redis",
        ])
    }

    @Test("Janela CTC ±2s faz clamp seguro e desloca timestamps para o relógio local")
    func ctcWindowBoundsAndTimingShift() {
        let nearStart = Transcriber.ctcWindowBounds(spanStart: 0.5, spanEnd: 1.2, totalDuration: 10.0)
        #expect(nearStart.start == 0.0)
        #expect(abs(nearStart.end - 3.2) < 1e-6)

        let middle = Transcriber.ctcWindowBounds(spanStart: 40.0, spanEnd: 41.0, totalDuration: 100.0)
        #expect(abs(middle.start - 38.0) < 1e-6)
        #expect(abs(middle.end - 43.0) < 1e-6)

        let nearEnd = Transcriber.ctcWindowBounds(spanStart: 99.0, spanEnd: 99.8, totalDuration: 100.0)
        #expect(abs(nearEnd.start - 97.0) < 1e-6)
        #expect(nearEnd.end == 100.0)

        let shifted = Transcriber.shiftedTokenTimings([
            TokenTiming(token: "▁pool", tokenId: 1, startTime: 40.0, endTime: 40.4, confidence: 0.8),
            TokenTiming(token: "▁request", tokenId: 2, startTime: 40.4, endTime: 40.9, confidence: 0.8),
        ], subtracting: middle.start)
        #expect(abs(shifted[0].startTime - 2.0) < 1e-6)
        #expect(abs(shifted[1].endTime - 2.9) < 1e-6)
    }

    @Test("readPCM16WAVWindow lê janela exata de WAV Int16 inclusive com chunk extra antes de data")
    func readPCM16WAVWindowReadsExactSamples() throws {
        let sampleRate = 16_000
        let totalSamples = 48_000
        let samples = (0..<totalSamples).map { Float(sin(2.0 * .pi * 440.0 * Double($0) / Double(sampleRate))) * 0.5 }
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pr41-wav-window-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        // Constrói WAV com chunk "JUNK" extra antes de "data" para testar parser flexível.
        var wav = Data()
        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { wav.append(contentsOf: $0) }
        }
        let junkPayload = Data("abcde".utf8) // tamanho ímpar (5) para validar padding
        let dataBytes = totalSamples * 2
        let riffSize = UInt32(4 + 8 + 16 + 8 + junkPayload.count + 1 + 8 + dataBytes)
        wav.append(contentsOf: "RIFF".utf8)
        appendLE(riffSize)
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(UInt16(1))
        appendLE(UInt32(sampleRate))
        appendLE(UInt32(sampleRate * 2))
        appendLE(UInt16(2))
        appendLE(UInt16(16))
        wav.append(contentsOf: "JUNK".utf8)
        appendLE(UInt32(junkPayload.count))
        wav.append(junkPayload)
        wav.append(0)
        wav.append(contentsOf: "data".utf8)
        appendLE(UInt32(dataBytes))
        for sample in samples {
            appendLE(Int16((sample * Float(Int16.max)).rounded()))
        }
        try wav.write(to: tempURL)

        let duration = try #require(Transcriber.pcm16WAVDurationSeconds(url: tempURL))
        #expect(abs(duration - 3.0) < 1e-6)

        let window = try #require(Transcriber.readPCM16WAVWindow(url: tempURL, startSeconds: 1.0, endSeconds: 1.5))
        #expect(window.count == 8_000)
        let expectedFirst = Float(Int16((samples[16_000] * Float(Int16.max)).rounded())) / 32768.0
        #expect(abs(window[0] - expectedFirst) < 1e-5)
    }

    // MARK: - 2. VAD fala curta < 300ms + padding em edgeTrimResult

    @Test("segmentationConfig fixa minSpeechDuration=0.15 e speechPadding=0 e edgeTrimResult aplica padding")
    func vadConfigPreservesShortSpeechAndAppliesEdgePadding() throws {
        let config = VADSpeechTrimmer.segmentationConfig(threshold: 0.5, hangover: 0.4, padding: 0.30)
        #expect(abs(config.minSpeechDuration - 0.15) < 1e-6)
        #expect(config.speechPadding == 0)

        let samples = [Float](repeating: 0.1, count: 32_000)
        let segments = [VadSegment(startTime: 1.0, endTime: 1.2)] // 200ms de fala
        let trimmed = try #require(VADSpeechTrimmer.edgeTrimResult(
            samples: samples,
            segments: segments,
            sampleRate: 16_000,
            paddingSeconds: 0.30
        ))
        // [1.0 - 0.3, 1.2 + 0.3] = [0.7s, 1.5s] => [11_200, 24_000]
        #expect(trimmed.startSampleIndex == 11_200)
        #expect(trimmed.endSampleIndex == 24_000)

        // Segmento totalmente após o fim não é "resgatado" pelo padding.
        #expect(VADSpeechTrimmer.edgeTrimResult(
            samples: samples,
            segments: [VadSegment(startTime: 2.5, endTime: 3.0)],
            sampleRate: 16_000,
            paddingSeconds: 0.60
        ) == nil)
    }

    // MARK: - 3. AudioFileTranscriber: >30 min sem retenção + hook chunksProcessed/totalChunks

    @Test("AudioFileTranscriber expõe progresso real de diarização (chunksProcessed/totalChunks)")
    @MainActor
    func audioFileTranscriberExposesDiarizationChunkProgress() async throws {
        var detailed: [AudioFileTranscriber.DiarizationProgress] = []
        let dummyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pr41-diar-\(UUID().uuidString).wav")
        try Data("x".utf8).write(to: dummyURL)
        defer { try? FileManager.default.removeItem(at: dummyURL) }

        let samples = [Float](repeating: 0.05, count: 16_000)
        let backend = DiarizationManager.Backend(
            loadModels: { _ in 0 },
            makeRunner: { _, _ in
                DiarizationManager.Runner { _, onProgress in
                    onProgress?(1, 4)
                    try await Task.sleep(for: .milliseconds(15))
                    onProgress?(3, 4)
                    try await Task.sleep(for: .milliseconds(15))
                    onProgress?(4, 4)
                    try await Task.sleep(for: .milliseconds(15))
                    return [SpeakerSegment(speakerId: "SPEAKER_00", startTimeSeconds: 0.0, endTimeSeconds: 1.0)]
                }
            }
        )
        let diarizer = DiarizationManager(idleTimeout: 60, backend: backend)
        let transcriber = AudioFileTranscriber(
            transcribe: { _ in "olá" },
            diarizer: diarizer,
            loadSamples: { _ in samples }
        )

        _ = try await transcriber.transcribe(
            url: dummyURL,
            mode: .meeting,
            onDiarizationProgress: { detailed.append($0) },
            onProgress: { _ in }
        )

        #expect(detailed.contains { $0.chunksProcessed == 1 && $0.totalChunks == 4 })
        #expect(detailed.contains { $0.chunksProcessed == 4 && $0.totalChunks == 4 })
    }

    @Test("AudioFileTranscriber não retém samples no modo .plain acima de 30 min")
    @MainActor
    func audioFileTranscriberDropsPlainSamplesAbove30Min() async throws {
        let dummyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pr41-long-\(UUID().uuidString).wav")
        try Data("x".utf8).write(to: dummyURL)
        defer { try? FileManager.default.removeItem(at: dummyURL) }

        let count = Int(AudioFileTranscriber.maxRetainedPlainDurationSeconds * 16_000) + 16_000
        let transcriber = AudioFileTranscriber(
            transcribe: { _ in "texto longo" },
            diarizer: nil,
            loadSamples: { _ in [Float](repeating: 0.02, count: count) },
            transcribeLongFile: { _, _ in "texto longo disk-backed" },
            writeTempWAV: { _, _ in
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("pr41-tmp-\(UUID().uuidString).wav")
                try Data("wav".utf8).write(to: tmp)
                return tmp
            }
        )

        let result = try await transcriber.transcribe(url: dummyURL, mode: .plain, onProgress: { _ in })
        #expect(result.text == "texto longo disk-backed")
        #expect(result.samples.isEmpty)
    }

    // MARK: - 4. LLM segurança e latência

    @Test("finalizedLLMOutput descarta saída truncada (.length), additionalContext só vai em thinking e maxTokens escala")
    func llmSafetyStopReasonContextAndScaling() {
        #expect(
            LLMCorrectionManager.finalizedLLMOutput(
                "texto cortado pela metade",
                stopReason: .length,
                fallback: "transcrição original completa"
            ) == "transcrição original completa"
        )
        #expect(
            LLMCorrectionManager.finalizedLLMOutput(
                "texto completo.",
                stopReason: .stop,
                fallback: "original"
            ) == "texto completo."
        )

        let qwenCtx = LLMGenerationProfile.additionalContext(modelID: "mlx-community/Qwen3-8B-4bit")
        #expect(qwenCtx?["enable_thinking"] as? Bool == false)
        #expect(LLMGenerationProfile.additionalContext(modelID: "mlx-community/Qwen2.5-7B-Instruct-4bit") == nil)
        #expect(LLMGenerationProfile.additionalContext(modelID: "mlx-community/Qwen3-4B-Instruct-2507-4bit") == nil)

        #expect(LLMGenerationProfile.scaledCorrectionMaxTokens(forInputCharacterCount: 20) == 128)
        #expect(LLMGenerationProfile.scaledCorrectionMaxTokens(forInputCharacterCount: 300) == 214)
        #expect(LLMGenerationProfile.scaledCorrectionMaxTokens(forInputCharacterCount: 6_000) == 3_064)
    }

    @Test("PartialUpdateThrottler limita emissões para ~50ms e autoPolish rejeita fora de 0.35x..2.0x")
    @MainActor
    func llmThrottlerAndAutoPolishLengthGuard() async {
        var throttler = LLMCorrectionManager.PartialUpdateThrottler(interval: .milliseconds(50))
        let t0 = ContinuousClock.now
        #expect(throttler.shouldEmit(at: t0) == true)
        #expect(throttler.shouldEmit(at: t0 + .milliseconds(10)) == false)
        #expect(throttler.shouldEmit(at: t0 + .milliseconds(49)) == false)
        #expect(throttler.shouldEmit(at: t0 + .milliseconds(51)) == true)

        let input = String(repeating: "a", count: 100)
        #expect(LLMCoordinator.isAcceptableAutoPolishLength(input: input, output: String(repeating: "b", count: 34)) == false)
        #expect(LLMCoordinator.isAcceptableAutoPolishLength(input: input, output: String(repeating: "b", count: 35)) == true)
        #expect(LLMCoordinator.isAcceptableAutoPolishLength(input: input, output: String(repeating: "b", count: 200)) == true)
        #expect(LLMCoordinator.isAcceptableAutoPolishLength(input: input, output: String(repeating: "b", count: 201)) == false)

        // End-to-end no coordinator: autoPolish rejeita resumo agressivo (< 0.35x) e escala maxTokens
        let isolated = TestUserDefaults(prefix: "pr41-llm-guard")
        defer { isolated.cleanup() }
        let stub = PR41StubLLM(output: "curto")
        let coordinator = LLMCoordinator(
            llmManager: stub,
            textInserter: PR41DummyInserter(),
            userDefaults: isolated.defaults
        )
        coordinator.llmCorrectionEnabled = true
        coordinator.activePromptProvider = { CorrectionPrompt(name: "P", systemPrompt: "S", isActive: true) }
        let longText = "Esta é uma transcrição de teste relativamente longa para validar a guarda mínima de comprimento."
        let polished = await coordinator.autoPolishIfEligible(text: longText, duration: 20.0)
        #expect(polished == nil)
        let usedMaxTokens = await stub.lastMaxTokens
        #expect(usedMaxTokens < 1024)
    }

    // MARK: - 5. PTBRTextNormalizer: bugs reais PT-BR + code-switching

    @Test("PTBRTextNormalizer corrige decimais <1000, moedas com zero/USD/EUR, portas em dígitos, pontuação e termos dev")
    func ptbrNormalizerFixesAllPR41Cases() {
        let itn: (String) -> String = {
            PTBRTextNormalizer.normalize($0, options: .init(convertNumbers: true, capitalizeSentences: false))
        }
        let cap: (String) -> String = {
            PTBRTextNormalizer.normalize($0, options: .init(convertNumbers: false, capitalizeSentences: true))
        }

        // Fração decimal >= 100 e < 1000
        #expect(itn("um vírgula duzentos e cinquenta") == "1,250")
        #expect(itn("zero vírgula cento e cinco") == "0,105")
        #expect(itn("um vírgula mil") == "um vírgula mil")

        // Pad zero em moeda decimal + USD/EUR
        #expect(itn("dez vírgula cinco reais") == "R$ 10,50")
        #expect(itn("10 vírgula 5 reais") == "R$ 10,50")
        #expect(itn("vinte dólares") == "US$ 20")
        #expect(itn("um dólar") == "US$ 1")
        #expect(itn("dois vírgula cinco dólares") == "US$ 2,50")
        #expect(itn("vinte dólares e cinquenta cents") == "US$ 20,50")
        #expect(itn("dez euros") == "€ 10")
        #expect(itn("um euro") == "€ 1")
        #expect(itn("dez vírgula cinco euros") == "€ 10,50")

        // Dígitos já escritos ancorados por porta/erro/status
        #expect(itn("porta 80 80") == "porta 8080")
        #expect(itn("erro 4 0 4") == "erro 404")
        #expect(itn("status 2 00") == "status 200")
        #expect(itn("porta 80 e 443") == "porta 80 e 443")

        // Espaço antes de pontuação e vírgulas duplicadas
        #expect(itn("olá , mundo . tudo bem ? sim !") == "olá, mundo. tudo bem? sim!")
        #expect(itn("isso,, aquilo , , pronto") == "isso, aquilo, pronto")
        #expect(itn("espera : ok") == "espera: ok")
        #expect(itn("olá :)") == "olá :)")

        // versionAnchorWords ampliado
        #expect(itn("docker dois ponto sete") == "docker 2.7")
        #expect(itn("kotlin dois ponto zero") == "kotlin 2.0")
        #expect(itn("rust um ponto oitenta") == "rust 1.80")
        #expect(itn("android quinze ponto zero") == "android 15.0")

        // protectedLowercaseTerms ampliado
        #expect(cap("docker roda container. npm instala. pytest valida. cargo compila.") ==
                "docker roda container. npm instala. pytest valida. cargo compila.")
    }

    // MARK: - 6. VocabularyReplacements (LatinIndex emoji/bullet) + LiveTranscription

    @Test("LatinIndex com emojis e bullets preserva NSRanges UTF-16 exatos e bate 1:1 com plano ICU")
    func latinIndexHandlesEmojisAndBulletsBitExact() {
        let entries = [
            VocabularyEntry(term: "zspeak", aliases: ["z-speak", "z speak"]),
            VocabularyEntry(term: "pull request", aliases: ["pool request"]),
            VocabularyEntry(term: "macOS", aliases: ["mac os"]),
            VocabularyEntry(term: "Codex", aliases: ["códex"]),
        ]
        let indexed = VocabularyReplacements(entries: entries, useLatinIndex: true)
        let icu = VocabularyReplacements(entries: entries, useLatinIndex: false)

        let inputs = [
            "• pool request 🚀 z-speak ▪ mac os → códex",
            "🧑🏽‍💻 pool request! 😀 z speak · mac os",
            "· códex, pool request; `z-speak` https://z-speak.dev",
            "cafe\u{301} • pool request",
            "texto simples sem literal tecnico com pool request",
        ]
        for input in inputs {
            let actual = indexed.applyWithMetadata(to: input)
            let expected = icu.applyWithMetadata(to: input)
            #expect(actual == expected, "Divergência em: \(input)")
        }
    }

    @Test("LiveTranscription reutiliza buffer padded e vDSP_svesq mantém corte silencioso exato")
    func liveTranscriptionReusesBufferAndFindsQuietestCut() async throws {
        var signal = [Float](repeating: 0.4, count: 12 * 16_000)
        let quietStart = 148_000
        let quietEnd = 154_000
        for index in quietStart..<quietEnd {
            signal[index] = 0.0005
        }
        let cut = CumulativeLiveTranscriptionSession.commitCutIndex(
            samples: signal,
            searchStart: 8 * 16_000,
            windowSize: Int(0.240 * 16_000),
            searchEnd: 12 * 16_000
        )
        #expect(cut > quietStart && cut < quietEnd)

        let collector = PR41UpdateCollector()
        let session = CumulativeLiveTranscriptionSession(
            transcribePreview: { samples in
                samples.count >= 28_000 ? "um dois" : "um"
            },
            onUpdate: { collector.append($0) },
            conditionAudio: true
        )
        await session.append([Float](repeating: 0.05, count: 16_000))
        try await waitUntil(timeout: .seconds(1)) { collector.texts == ["um"] }
        await session.append([Float](repeating: 0.05, count: 12_000))
        try await waitUntil(timeout: .seconds(1)) { collector.texts == ["um", "um dois"] }
        _ = try await session.finish()
    }

    // MARK: - Testes reais gated (ZSPEAK_TEST_ASR_QUALITY=1)

    @Test("Silero VAD real detecta fala curta de 200ms e 250ms com minSpeechDuration=0.15", .timeLimit(.minutes(5)), .disabled(
        if: ProcessInfo.processInfo.environment["ZSPEAK_TEST_ASR_QUALITY"] != "1",
        "Ative ZSPEAK_TEST_ASR_QUALITY=1 para rodar com Silero VAD real."
    ))
    func realSileroDetectsShortSpeech200And250ms() async throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
        let full = try AudioConverter().resampleAudioFile(fixtures.appendingPathComponent("pt-short.wav"))
        let vad = VADSpeechTrimmer()
        let isolated = TestUserDefaults(prefix: "pr41-vad-real")
        defer { isolated.cleanup() }
        nonisolated(unsafe) let defaults = isolated.defaults

        // Usa o trecho mais energético de 200ms e 250ms para simular fala curta real.
        for durationMs in [200, 250] {
            let sliceCount = durationMs * 16
            var bestStart = 0
            var bestEnergy: Float = -1
            for start in stride(from: 0, to: max(1, full.count - sliceCount), by: 800) {
                let energy = full[start..<(start + sliceCount)].reduce(Float(0)) { $0 + $1 * $1 }
                if energy > bestEnergy {
                    bestEnergy = energy
                    bestStart = start
                }
            }
            let silence = [Float](repeating: 0, count: 16_000)
            let clip = silence + Array(full[bestStart..<(bestStart + sliceCount)]) + silence
            let trimmed = try #require(
                await vad.trimForASR(clip, userDefaults: defaults),
                "VAD deveria preservar fala real de \(durationMs)ms"
            )
            print("[PR41 VAD] \(durationMs)ms -> start=\(trimmed.startSampleIndex) end=\(trimmed.endSampleIndex) len=\(trimmed.samples.count)")
            #expect(trimmed.samples.count >= sliceCount)
        }
    }

    // Com `VocabularyBiasingProfile.thresholds.cbw == 0.0` (em `VocabularyStore.swift`, fora deste escopo),
    // o span contíguo isola 'pool request' em janela ±2s (sem 'um'), mas o CTC acústico da voz TTS
    // manteve 'pool request' (-5.26) contra 'pull request' (-5.39).
    @Test("CTC por span contíguo isola 'pool request' em janela ±2s sem stopword em pt-long.wav real", .timeLimit(.minutes(10)), .disabled(
        if: ProcessInfo.processInfo.environment["ZSPEAK_TEST_ASR_QUALITY"] != "1",
        "Ative ZSPEAK_TEST_ASR_QUALITY=1 para rodar com Parakeet + CTC reais."
    ))
    func realCTCTestPtLongAndShortWER() async throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
        let converter = AudioConverter()
        let short = try converter.resampleAudioFile(fixtures.appendingPathComponent("pt-short.wav"))
        let long = try converter.resampleAudioFile(fixtures.appendingPathComponent("pt-long.wav"))
        let shortExpected = "Olá mundo, teste de transcrição local."
        let longExpected = "Hoje preciso ajustar o pipeline de deploy no Kubernetes. Também vou revisar o banco de dados PostgreSQL e conferir o cache do Redis. Depois abro um pull request com as alterações."

        let transcriber = Transcriber()
        try await transcriber.initialize()
        let vocabulary = CustomVocabularyContext(terms: [
            CustomVocabularyTerm(text: "Kubernetes"),
            CustomVocabularyTerm(text: "PostgreSQL"),
            CustomVocabularyTerm(text: "Redis"),
            CustomVocabularyTerm(text: "pull request", aliases: ["pool request"]),
        ])
        try await transcriber.configureVocabulary(global: nil, development: vocabulary)

        let shortNoVocab = try await transcriber.transcribe(short, vocabularyScope: .global)
        let shortWithVocab = try await transcriber.transcribe(short, vocabularyScope: .dev)
        let longNoVocab = try await transcriber.transcribe(long, vocabularyScope: .global)
        let longWithVocab = try await transcriber.transcribe(long, vocabularyScope: .dev)

        let shortWER = BenchmarkMetrics.wordErrorRate(expected: shortExpected, actual: shortWithVocab)
        let longRawWER = BenchmarkMetrics.wordErrorRate(expected: longExpected, actual: longNoVocab)
        let longCTCWER = BenchmarkMetrics.wordErrorRate(expected: longExpected, actual: longWithVocab)

        print(String(format: "[PR41 ASR] pt-short noVocab=\"%@\" withVocab=\"%@\" WER=%.4f", shortNoVocab, shortWithVocab, shortWER))
        print(String(format: "[PR41 ASR] pt-long noVocab=\"%@\" WER=%.4f", longNoVocab, longRawWER))
        print(String(format: "[PR41 ASR] pt-long withCTC=\"%@\" WER=%.4f", longWithVocab, longCTCWER))

        #expect(shortWithVocab == shortNoVocab)
        #expect(longCTCWER <= longRawWER)
    }
}

// MARK: - Fakes locais

@MainActor
private final class PR41DummyInserter: TextInserting {
    var clipboardChangedDuringPaste = false
    func insert(_ text: String) async -> Bool { true }
    func copyToClipboard(_ text: String) {}
    func replaceLastPaste(_ newText: String) async -> Bool { true }
}

private actor PR41StubLLM: LLMCorrecting {
    var modelState: LLMCorrectionManager.ModelState = .ready
    var selectedModel: LLMModelOption = .defaultModel
    private let output: String
    private(set) var lastMaxTokens: Int = 0

    init(output: String) {
        self.output = output
    }

    func setKeepAlive(_ alive: Bool) {}
    func selectModel(id: String) -> LLMCorrectionManager.ModelState { modelState }
    func downloadModel() async throws {}
    func downloadProgressSnapshot() -> LLMDownloadProgressSnapshot? { nil }
    func cancelDownloadAndCleanup() throws {}
    func loadModel() async throws {}
    func deleteModel() throws {}
    func deleteModel(id: String) throws {}
    func modelSizeOnDisk() -> Int64? { nil }
    func cachedModelsOnDisk() -> [LLMCorrectionManager.CachedModelInfo] { [] }

    func correct(
        text: String,
        systemPrompt: String,
        maxTokens: Int,
        onPartial: (@Sendable (String) -> Void)?
    ) async throws -> String {
        lastMaxTokens = maxTokens
        onPartial?(output)
        return output
    }

    func translate(
        text: String,
        targetLanguage: String,
        maxTokens: Int,
        onPartial: (@Sendable (String) -> Void)?
    ) async throws -> String { output }

    func translateTerm(
        term: String,
        context: String?,
        targetLanguage: String,
        maxTokens: Int,
        onPartial: (@Sendable (String) -> Void)?
    ) async throws -> String { output }
}

private final class PR41UpdateCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    var texts: [String] { lock.withLock { storage } }
    func append(_ update: LiveTranscriptionUpdate) {
        lock.withLock { storage.append(update.text) }
    }
}
