import Foundation
import Testing
@testable import zspeak

/// Helper para coletar fases do callback @Sendable
@MainActor
private final class PhasesBox {
    var values: [String] = []
    func append(_ phase: String) { values.append(phase) }
}

@Suite("AudioFileTranscriber")
@MainActor
struct AudioFileTranscriberTests {

    @Test("Reunião preserva falas boas e indica erros e trechos vazios na exportação")
    func meetingReportsMissingIntervals() async throws {
        let segments = (0..<4).map { i in
            SpeakerSegment(speakerId: "A", startTimeSeconds: Double(i), endTimeSeconds: Double(i + 1))
        }
        var index = 0
        let transcriber = AudioFileTranscriber(transcribe: { _ in
            defer { index += 1 }
            switch index {
            case 0: return "começo"
            case 1: throw AudioFileTranscriber.TranscriberError.emptyAudio
            case 2: return " "
            default: return "fim"
            }
        }, diarizer: nil)
        let raw = try await transcriber.transcribeMeetingSegments(
            segments, samples: Array(repeating: 0.1, count: 64_000), sourceFileName: "reuniao.wav"
        ) { _ in }
        let result = FileTranscriptionCoordinator.postProcessResult(raw, applyReplacements: nil, normalizeText: false)
        #expect(result.segments?.map(\.text) == ["começo", "fim"])
        #expect(result.failedSegments == [1.0...2.0, 2.0...3.0])
        #expect(result.text.contains("Transcrição parcial"))
        #expect(result.text.contains("[00:01] a [00:02]"))
        #expect(result.text.contains("[00:02] a [00:03]"))
        let named = result.exportedText(speakerNames: ["A": "Ana"])
        #expect(named.contains("Transcrição parcial"))
        #expect(named.contains("Ana: começo") && named.contains("Ana: fim"))
    }

    @Test("Recuperação pula diarização, preserva o texto pronto e repete apenas falhas remanescentes")
    func retriesOnlyMissingSegments() async throws {
        let audio = [Float](repeating: 0.1, count: 48_000)
        let source = URL(fileURLWithPath: "/reuniao.wav")
        let turns = (0..<3).map { index in
            SpeakerSegment(speakerId: "V\(index)", startTimeSeconds: Double(index), endTimeSeconds: Double(index + 1))
        }
        var answers = ["", "meio", "", "início", "", "fim"]
        let worker = AudioFileTranscriber(transcribe: { _ in
            guard !answers.isEmpty else {
                Issue.record("Tentou refazer um trecho preservado")
                return ""
            }
            return answers.removeFirst()
        }, diarizer: nil, loadSamples: { _ in audio })
        let raw = try await worker.transcribeMeetingSegments(turns, samples: audio, sourceFileName: "reuniao.wav") { _ in }
        let first = FileTranscriptionCoordinator.postProcessResult(
            raw, applyReplacements: { "pronto: " + $0 }, normalizeText: false
        )
        let recovery = try #require(first.meetingRecovery)
        #expect(recovery.missing.map(\.speakerId) == ["V0", "V2"])
        let secondRaw = try await worker.transcribe(url: source, mode: .meeting, retryMeeting: recovery) { _ in }
        let second = FileTranscriptionCoordinator.postProcessResult(
            secondRaw, applyReplacements: { "pronto: " + $0 }, normalizeText: false,
            preservedSegmentIDs: Set(recovery.recognized.map(\.id))
        )
        #expect(second.failedSegments == [2.0...3.0])
        #expect(second.segments?.map(\.text) == ["pronto: início", "pronto: meio"])
        #expect(second.text.contains("Transcrição parcial"))
        let last = try #require(second.meetingRecovery)
        #expect(last.missing.map(\.speakerId) == ["V2"])
        let final = try await worker.transcribe(url: source, mode: .meeting, retryMeeting: last) { _ in }
        #expect(final.meetingRecovery == nil && final.failedSegments.isEmpty)
        #expect(final.segments?.map(\.speakerId) == ["V0", "V1", "V2"])
        #expect(!final.text.contains("Transcrição parcial"))
        #expect(answers.isEmpty)

        let replaced = AudioFileTranscriber(transcribe: { _ in
            Issue.record("A transcrição de um áudio substituído deve ser bloqueada")
            return "indevido"
        }, diarizer: nil, loadSamples: { _ in Array(repeating: 0.2, count: 48_000) })
        await #expect(throws: AudioFileTranscriber.TranscriberError.self) {
            _ = try await replaced.transcribe(url: source, mode: .meeting, retryMeeting: recovery) { _ in }
        }
        let cancelled = AudioFileTranscriber(transcribe: { _ in throw CancellationError() },
                                             diarizer: nil, loadSamples: { _ in audio })
        await #expect(throws: CancellationError.self) {
            _ = try await cancelled.transcribe(url: source, mode: .meeting, retryMeeting: recovery) { _ in }
        }
    }

    @Test("Reunião sem falas recuperáveis não conclui com sucesso")
    func meetingFailsWhenNoSpeechWasRecovered() async {
        let transcriber = AudioFileTranscriber(transcribe: { _ in " " }, diarizer: nil)
        await #expect(throws: AudioFileTranscriber.TranscriberError.self) {
            _ = try await transcriber.transcribeMeetingSegments(
                [SpeakerSegment(speakerId: "A", startTimeSeconds: 0, endTimeSeconds: 1)],
                samples: Array(repeating: 0.1, count: 16_000), sourceFileName: "reuniao.wav"
            ) { _ in }
        }
    }

    @Test("Uma marcação fora do arquivo não repete a fala vizinha por causa do padding")
    func meetingRejectsOutOfRangeSegments() async throws {
        let transcriber = AudioFileTranscriber(transcribe: { _ in "fala válida" }, diarizer: nil)
        let result = try await transcriber.transcribeMeetingSegments(
            [
                SpeakerSegment(speakerId: "A", startTimeSeconds: 0, endTimeSeconds: 1),
                SpeakerSegment(speakerId: "B", startTimeSeconds: 1.05, endTimeSeconds: 1.1),
                SpeakerSegment(speakerId: "C", startTimeSeconds: .nan, endTimeSeconds: .infinity)
            ], samples: Array(repeating: 0.1, count: 16_000), sourceFileName: "reuniao.wav"
        ) { _ in }
        #expect(result.segments?.map(\.speakerId) == ["A"])
        #expect(result.failedSegments.count == 2)
    }

    @Test("Arquivo sem texto reconhecido não é declarado concluído")
    func emptyPlainTranscriptFails() async {
        let transcriber = AudioFileTranscriber(
            transcribe: { _ in "  \n" }, diarizer: nil,
            loadSamples: { _ in Array(repeating: 0.1, count: 16_000) }
        )
        await #expect(throws: AudioFileTranscriber.TranscriberError.self) {
            _ = try await transcriber.transcribe(url: URL(fileURLWithPath: "/sem-fala.wav"), mode: .plain) { _ in }
        }
    }

    @Test("Arquivo privado só usa o histórico local, mesmo sem callback cadastrado")
    func localFileNeverFallsBackToSyncedHistory() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/pt-short.wav")
        let coordinator = FileTranscriptionCoordinator(transcribe: { _ in "texto" }, textInserter: TextInserter())
        var synced = 0
        var local = 0
        coordinator.persistTranscription = { _, _, _, _, _ in synced += 1; return UUID() }
        let skipped = try await coordinator.transcribeFile(
            url: fixture, mode: .plain, copyToClipboard: false, localOnly: true
        ) { _ in }
        #expect(skipped.recordID == nil && synced == 0)
        coordinator.persistLocalTranscription = { _, _, _, _, _ in local += 1; return UUID() }
        let saved = try await coordinator.transcribeFile(
            url: fixture, mode: .plain, copyToClipboard: false, localOnly: true
        ) { _ in }
        #expect(saved.recordID != nil && synced == 0 && local == 1)
        _ = try await coordinator.transcribeFile(url: fixture, mode: .plain, copyToClipboard: false) { _ in }
        #expect(synced == 1 && local == 1)
    }

    // MARK: - Helpers

    private func makeTmpDir() throws -> URL {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        return tmp
    }

    /// Cria um WAV PCM 16-bit mono 16kHz válido com N samples de seno simples
    private func createTestWAV(at url: URL, durationSeconds: Double = 1.0) throws {
        let sampleRate: UInt32 = 16000
        let numSamples = Int(Double(sampleRate) * durationSeconds)

        // Samples: seno de 440 Hz
        var samples: [Int16] = []
        samples.reserveCapacity(numSamples)
        for i in 0..<numSamples {
            let t = Double(i) / Double(sampleRate)
            let value = sin(2.0 * .pi * 440.0 * t) * 0.3
            samples.append(Int16(value * 32767.0))
        }

        var data = Data()
        let dataSize = UInt32(samples.count * 2)
        let fileSize = UInt32(36 + dataSize)

        // RIFF header
        data.append(contentsOf: "RIFF".utf8)
        data.append(contentsOf: withUnsafeBytes(of: fileSize.littleEndian) { Array($0) })
        data.append(contentsOf: "WAVE".utf8)

        // fmt chunk
        data.append(contentsOf: "fmt ".utf8)
        data.append(contentsOf: withUnsafeBytes(of: UInt32(16).littleEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: sampleRate.littleEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: (sampleRate * 2).littleEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: UInt16(2).littleEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: UInt16(16).littleEndian) { Array($0) })

        // data chunk
        data.append(contentsOf: "data".utf8)
        data.append(contentsOf: withUnsafeBytes(of: dataSize.littleEndian) { Array($0) })
        for sample in samples {
            data.append(contentsOf: withUnsafeBytes(of: sample.littleEndian) { Array($0) })
        }

        try data.write(to: url)
    }

    // MARK: - supportedExtensions / isSupported

    @Test("Formatos nativos estão em supportedNativeExtensions")
    func nativeFormatsDefined() {
        let expected: Set<String> = ["wav", "mp3", "m4a", "aac", "flac", "aif", "aiff", "caf"]
        #expect(AudioFileTranscriber.supportedNativeExtensions == expected)
    }

    @Test("Formatos via ffmpeg estão em ffmpegExtensions")
    func ffmpegFormatsDefined() {
        #expect(AudioFileTranscriber.ffmpegExtensions.contains("opus"))
        #expect(AudioFileTranscriber.ffmpegExtensions.contains("ogg"))
        #expect(AudioFileTranscriber.ffmpegExtensions.contains("wma"))
        #expect(AudioFileTranscriber.ffmpegExtensions.contains("amr"))
    }

    /// Regressão da TASK-014 — containers de vídeo: ffmpeg extrai a trilha de áudio.
    /// Se algum dia esses formatos saírem do set, a UI volta a rejeitar arquivos .mp4 etc.
    @Test("Containers de vídeo estão em ffmpegExtensions (TASK-014)")
    func videoContainersSupported() {
        let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "mkv", "avi", "wmv"]
        for ext in videoExtensions {
            #expect(
                AudioFileTranscriber.ffmpegExtensions.contains(ext),
                "Extensão de vídeo .\(ext) deveria estar em ffmpegExtensions"
            )
            #expect(
                AudioFileTranscriber.isSupported(url: URL(fileURLWithPath: "/tmp/video.\(ext)")),
                "isSupported deveria retornar true para .\(ext)"
            )
            #expect(
                AudioFileTranscriber.isSupported(url: URL(fileURLWithPath: "/tmp/VIDEO.\(ext.uppercased())")),
                "isSupported deveria retornar true para .\(ext.uppercased()) (case-insensitive)"
            )
        }
    }

    @Test("supportedExtensions é união dos dois sets")
    func supportedExtensionsIsUnion() {
        let native = AudioFileTranscriber.supportedNativeExtensions
        let ffmpeg = AudioFileTranscriber.ffmpegExtensions
        let combined = AudioFileTranscriber.supportedExtensions
        #expect(combined == native.union(ffmpeg))
        #expect(combined.contains("wav"))
        #expect(combined.contains("opus"))
        #expect(!combined.contains("xyz"))
    }

    @Test("isSupported detecta formatos case-insensitive")
    func isSupportedCaseInsensitive() {
        #expect(AudioFileTranscriber.isSupported(url: URL(fileURLWithPath: "/tmp/a.WAV")))
        #expect(AudioFileTranscriber.isSupported(url: URL(fileURLWithPath: "/tmp/b.Mp3")))
        #expect(AudioFileTranscriber.isSupported(url: URL(fileURLWithPath: "/tmp/c.OPUS")))
        #expect(!AudioFileTranscriber.isSupported(url: URL(fileURLWithPath: "/tmp/d.xyz")))
    }

    // MARK: - makeChunks

    @Test("makeChunks retorna chunk único para áudio curto (<60s)")
    func chunksShortAudio() {
        // 30s a 16kHz = 480000 samples
        let samples = Array(repeating: Float(0.0), count: 480000)
        let chunks = AudioFileTranscriber.makeChunks(samples: samples)
        #expect(chunks.count == 1)
        #expect(chunks[0].count == 480000)
    }

    @Test("makeChunks divide áudio longo com overlap de fallback")
    func chunksLongAudio() {
        // 90s a 16kHz = 1440000 samples -> 45s com 1s de overlap
        let samples = Array(repeating: Float(0.5), count: 1440000)
        let chunks = AudioFileTranscriber.makeChunks(samples: samples)
        #expect(chunks.count == 3)
        #expect(chunks[0].count == 720000) // 45s
        #expect(chunks[1].count == 720000) // 45s
        #expect(chunks[2].count == 32000)  // overlap final + restante
    }

    @Test("makeChunks último chunk pode ser parcial")
    func chunksLastPartial() {
        // 70s a 16kHz = 1120000 samples -> 45s + overlap + restante
        let samples = Array(repeating: Float(0.0), count: 1120000)
        let chunks = AudioFileTranscriber.makeChunks(samples: samples)
        #expect(chunks.count == 2)
        #expect(chunks[0].count == 720000) // 45s
        #expect(chunks[1].count == 416000) // 26s incluindo 1s de overlap
    }

    @Test("makeChunkRanges cobre todo áudio e inclui overlap")
    func chunkRangesCoverAudioWithOverlap() {
        let samples = (0..<1500000).map { Float($0) }
        let ranges = AudioFileTranscriber.makeChunkRanges(sampleCount: samples.count)

        #expect(ranges.first?.lowerBound == 0)
        #expect(ranges.last?.upperBound == samples.count)
        #expect(ranges[1].lowerBound < ranges[0].upperBound)
    }

    @Test("sanitizeSamples remove NaN/infinito e clampa amplitude")
    func sanitizeSamplesClampsInvalidValues() {
        let result = AudioFileTranscriber.sanitizeSamples([
            -2,
            -0.5,
            .nan,
            .infinity,
            0.5,
            2,
        ])

        #expect(result == [-1, -0.5, 0, 0, 0.5, 1])
    }

    @Test("Sanitização preserva os bits da referência, incluindo zero negativo e subnormais")
    func sanitizationMatchesFrozenReferenceBits() {
        let edgeValues: [Float] = [
            -0.0, 0, -.leastNonzeroMagnitude, .leastNonzeroMagnitude,
            -.leastNormalMagnitude, .leastNormalMagnitude,
            -1, 1, (-Float(1)).nextDown, Float(1).nextUp,
            -.infinity, .infinity, Float(bitPattern: 0x7fc00001), Float(bitPattern: 0xffc00001),
        ]
        var state: UInt64 = 0x13f0b7c45678
        let arbitraryBits = (0..<20_000).map { _ -> Float in
            state = state &* 6_364_136_223_846_793_005 &+ 1
            return Float(bitPattern: UInt32(truncatingIfNeeded: state >> 32))
        }
        let validValues = edgeValues.filter { $0.isFinite && $0 >= -1 && $0 <= 1 }
        for samples in [[], validValues, edgeValues, arbitraryBits, validValues + edgeValues] {
            let actual = AudioFileTranscriber.sanitizeSamples(samples)
            let reference = AudioSanitizationReference.sanitize(samples)
            #expect(actual.map(\.bitPattern) == reference.map(\.bitPattern))
        }
    }

    @Test("Leitura de arquivo mantém MainActor livre e preserva PCM sanitizado")
    func fileLoadingDoesNotBlockMainActor() async throws {
        let (started, continuation) = AsyncStream<Void>.makeStream()
        let allowReadToFinish = DispatchSemaphore(value: 0)
        let source = (0..<16_000).map { Float($0 % 13) / 20 } + [-0.0, .nan, 2]
        let expected = AudioSanitizationReference.sanitize(source)
        let transcriber = AudioFileTranscriber(
            transcribe: { _ in "teste" },
            diarizer: nil,
            loadSamples: { _ in
                #expect(!Thread.isMainThread)
                continuation.yield(())
                // O MainActor libera a leitura. Se a leitura voltar à UI, esse
                // prazo expira e a regressão falha em vez de travar a suíte.
                #expect(allowReadToFinish.wait(timeout: .now() + 5) == .success)
                return source
            }
        )
        let work = Task {
            try await transcriber.transcribe(url: URL(fileURLWithPath: "/voice.wav"), mode: .plain) { _ in }
        }
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
        allowReadToFinish.signal()
        let result = try await work.value
        #expect(result.samples.map(\.bitPattern) == expected.map(\.bitPattern))
        #expect(result.text == "teste")
    }

    @Test("Cancelamento durante leitura aguarda o leitor e não inicia ASR")
    func cancellingFileLoadDoesNotStartTranscription() async {
        let (started, continuation) = AsyncStream<Void>.makeStream()
        let allowReadToFinish = DispatchSemaphore(value: 0)
        var transcribeCalled = false
        // Esse estado e a task observadora ficam isolados no MainActor.
        var workCompleted = false
        let transcriber = AudioFileTranscriber(
            transcribe: { _ in
                transcribeCalled = true
                return "não deveria transcrever"
            },
            diarizer: nil,
            loadSamples: { _ in
                continuation.yield(())
                #expect(allowReadToFinish.wait(timeout: .now() + 5) == .success)
                return [Float](repeating: 0.1, count: 16_000)
            }
        )
        let work = Task {
            try await transcriber.transcribe(url: URL(fileURLWithPath: "/voice.wav"), mode: .plain) { _ in }
        }
        let completionObserver = Task { @MainActor in
            _ = await work.result
            workCompleted = true
        }
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
        work.cancel()
        try? await Task.sleep(for: .milliseconds(30))
        // Retornar já permitiria ao defer apagar o WAV ainda em leitura.
        #expect(!workCompleted)
        allowReadToFinish.signal()
        await #expect(throws: CancellationError.self) { try await work.value }
        await completionObserver.value
        #expect(workCompleted)
        #expect(!transcribeCalled)
    }

    @Test("Cancelamento prevalece sobre erro de leitura posterior")
    func cancellationTakesPrecedenceOverLateReadFailure() async {
        let (started, continuation) = AsyncStream<Void>.makeStream()
        let allowReadToFinish = DispatchSemaphore(value: 0)
        var transcribeCalled = false
        let transcriber = AudioFileTranscriber(
            transcribe: { _ in
                transcribeCalled = true
                return "não deveria transcrever"
            },
            diarizer: nil,
            loadSamples: { _ in
                continuation.yield(())
                #expect(allowReadToFinish.wait(timeout: .now() + 5) == .success)
                throw CocoaError(.fileReadUnknown)
            }
        )
        let work = Task {
            try await transcriber.transcribe(url: URL(fileURLWithPath: "/voice.wav"), mode: .plain) { _ in }
        }
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
        work.cancel()
        allowReadToFinish.signal()
        await #expect(throws: CancellationError.self) { try await work.value }
        #expect(!transcribeCalled)
    }

    @Test("padSamplesForASRIfNeeded completa áudio curto até 1s")
    func padSamplesForASRIfNeededPadsShortAudio() {
        let samples = Array(repeating: Float(0.1), count: 12000)
        let padded = AudioFileTranscriber.padSamplesForASRIfNeeded(samples)

        #expect(padded.count == 16000)
        #expect(padded.prefix(12000).allSatisfy { $0 == 0.1 })
        #expect(padded.suffix(4000).allSatisfy { $0 == 0 })
    }

    @Test("prepareSamplesForASR adiciona silêncio nas bordas")
    func prepareSamplesForASRAddsBoundaryPadding() {
        let samples = Array(repeating: Float(0.2), count: 16000)
        let prepared = AudioFileTranscriber.prepareSamplesForASR(samples)
        let padding = Int(AudioFileTranscriber.asrBoundaryPaddingSeconds * 16000)

        #expect(prepared.count == 16000 + padding * 2)
        #expect(prepared.prefix(padding).allSatisfy { $0 == 0 })
        #expect(prepared[padding] == 0.2)
        #expect(prepared.suffix(padding).allSatisfy { $0 == 0 })
    }

    @Test("shouldApplyPlainBoundaryPadding limita padding plain a arquivos curtos")
    func shouldApplyPlainBoundaryPaddingLimitsToShortPlainAudio() {
        #expect(AudioFileTranscriber.shouldApplyPlainBoundaryPadding(sampleCount: 16000 * 4))
        #expect(!AudioFileTranscriber.shouldApplyPlainBoundaryPadding(sampleCount: 16000 * 12))
    }

    // MARK: - formatTimestamp

    @Test("formatTimestamp < 1 hora retorna MM:SS")
    func formatTimestampShort() {
        #expect(AudioFileTranscriber.formatTimestamp(0) == "[00:00]")
        #expect(AudioFileTranscriber.formatTimestamp(65) == "[01:05]")
        #expect(AudioFileTranscriber.formatTimestamp(599) == "[09:59]")
    }

    @Test("formatTimestamp >= 1 hora retorna HH:MM:SS")
    func formatTimestampLong() {
        #expect(AudioFileTranscriber.formatTimestamp(3600) == "[01:00:00]")
        #expect(AudioFileTranscriber.formatTimestamp(3725) == "[01:02:05]")
    }

    // MARK: - diarizingSubphase

    @Test("diarizingSubphase retorna sub-fases conforme % do tempo")
    func diarizingSubphasePhases() {
        let est: TimeInterval = 100
        #expect(AudioFileTranscriber.diarizingSubphase(elapsed: 0, estimated: est) == "Analisando segmentos de voz...")
        #expect(AudioFileTranscriber.diarizingSubphase(elapsed: 50, estimated: est) == "Extraindo características vocais...")
        #expect(AudioFileTranscriber.diarizingSubphase(elapsed: 90, estimated: est) == "Agrupando interlocutores...")
        #expect(AudioFileTranscriber.diarizingSubphase(elapsed: 110, estimated: est) == "Finalizando...")
    }

    @Test("diarizingSubphase com estimated 0 retorna fallback")
    func diarizingSubphaseZeroEstimated() {
        #expect(AudioFileTranscriber.diarizingSubphase(elapsed: 5, estimated: 0) == "Identificando interlocutores...")
    }

    // MARK: - Erros

    @Test("unsupportedFormat é lançado para extensão inválida")
    func unsupportedFormatThrows() async throws {
        let tmp = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let xyzURL = tmp.appendingPathComponent("fake.xyz")
        try "not audio".write(to: xyzURL, atomically: true, encoding: .utf8)

        let transcriber = AudioFileTranscriber(
            transcribe: { _ in "should not be called" },
            diarizer: nil
        )

        await #expect(throws: AudioFileTranscriber.TranscriberError.self) {
            _ = try await transcriber.transcribe(url: xyzURL, mode: .plain) { _ in }
        }
    }

    @Test("emptyAudio é lançado para WAV vazio/muito curto")
    func emptyAudioThrows() async throws {
        let tmp = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let wavURL = tmp.appendingPathComponent("tiny.wav")
        // WAV com apenas 10ms de áudio (160 samples < 8000)
        try createTestWAV(at: wavURL, durationSeconds: 0.01)

        let transcriber = AudioFileTranscriber(
            transcribe: { _ in "should not be called" },
            diarizer: nil
        )

        await #expect(throws: AudioFileTranscriber.TranscriberError.self) {
            _ = try await transcriber.transcribe(url: wavURL, mode: .plain) { _ in }
        }
    }

    @Test("diarizerUnavailable é lançado se modo meeting sem diarizer")
    func meetingWithoutDiarizerThrows() async throws {
        let tmp = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let wavURL = tmp.appendingPathComponent("test.wav")
        try createTestWAV(at: wavURL, durationSeconds: 1.0)

        let transcriber = AudioFileTranscriber(
            transcribe: { _ in "fake text" },
            diarizer: nil
        )

        await #expect(throws: AudioFileTranscriber.TranscriberError.self) {
            _ = try await transcriber.transcribe(url: wavURL, mode: .meeting) { _ in }
        }
    }

    // MARK: - Pipeline plain com WAV real

    @Test("Pipeline plain lê WAV e chama closure de transcribe")
    func plainPipelineWithWAV() async throws {
        let tmp = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let wavURL = tmp.appendingPathComponent("voice.wav")
        try createTestWAV(at: wavURL, durationSeconds: 1.0)

        var transcribeCalled = false
        var receivedSamples: [Float] = []

        let transcriber = AudioFileTranscriber(
            transcribe: { samples in
                transcribeCalled = true
                receivedSamples = samples
                return "mocked transcription"
            },
            diarizer: nil
        )

        let phasesBox = PhasesBox()
        let result = try await transcriber.transcribe(url: wavURL, mode: .plain) { phase in
            switch phase {
            case .transcoding: phasesBox.append("transcoding")
            case .loadingSamples: phasesBox.append("loading")
            case .diarizing: phasesBox.append("diarizing")
            case .transcribing: phasesBox.append("transcribing")
            }
        }
        let phasesObserved = phasesBox.values

        #expect(transcribeCalled)
        #expect(result.text == "mocked transcription")
        #expect(result.segments == nil)
        #expect(result.sourceFileName == "voice.wav")
        #expect(result.durationSeconds > 0.5)
        #expect(result.samples.count > 8000)  // pelo menos 0.5s a 16kHz
        #expect(receivedSamples.count > result.samples.count)

        let boundaryPaddingSamples = Int(AudioFileTranscriber.asrBoundaryPaddingSeconds * 16000)
        #expect(receivedSamples.prefix(boundaryPaddingSamples).allSatisfy { $0 == 0 })
        #expect(receivedSamples.suffix(boundaryPaddingSamples).allSatisfy { $0 == 0 })
        #expect(phasesObserved.contains("loading"))
        #expect(phasesObserved.contains("transcribing"))
        // WAV é nativo, não deve ter transcoded
        #expect(!phasesObserved.contains("transcoding"))
    }

    @Test("Pipeline plain aplica SpeechSignalConditioner antes do ASR preservando samples brutos no resultado")
    func plainPipelineAppliesSignalConditioningWithoutMutatingResultSamples() async throws {
        // Sinal fraco de 220 Hz (amplitude 0.02 → RMS ~0.014)
        let quietSamples = (0..<16_000).map { index in
            Float(0.02) * sin(2 * .pi * 220 * Float(index) / 16_000)
        }
        var asrSamples: [Float] = []
        let transcriber = AudioFileTranscriber(
            transcribe: { samples in
                asrSamples = samples
                return "áudio baixo recuperado"
            },
            diarizer: nil,
            loadSamples: { _ in quietSamples }
        )

        let result = try await transcriber.transcribe(
            url: URL(fileURLWithPath: "/quiet.wav"),
            mode: .plain
        ) { _ in }

        let padding = Int(AudioFileTranscriber.asrBoundaryPaddingSeconds * 16_000)
        let speechSlice = Array(asrSamples[padding..<(asrSamples.count - padding)])
        let asrRMS = sqrt(speechSlice.reduce(Float(0)) { $0 + $1 * $1 } / Float(speechSlice.count))
        let storedRMS = sqrt(result.samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(result.samples.count))

        // ASR recebeu fala normalizada (~0.10 RMS); resultado persistido manteve o áudio original
        #expect(abs(asrRMS - SpeechSignalConditioner.targetRMS) < 0.02)
        #expect(storedRMS < 0.02)
    }

    @Test("Arquivo longo (>30s) aciona caminho disk-backed com progresso real e limpa WAV temporário")
    func longPlainFileUsesDiskBackedPathAndStreamsProgress() async throws {
        // 35s a 16 kHz = 560_000 samples (> 30s)
        let longSamples = [Float](repeating: 0.05, count: 35 * 16_000)
        var shortPathCalled = false
        var capturedTempWAV: URL?
        var progressPercents: [Int] = []

        let transcriber = AudioFileTranscriber(
            transcribe: { _ in
                shortPathCalled = true
                return "não deveria usar caminho curto"
            },
            diarizer: nil,
            loadSamples: { _ in longSamples },
            transcribeLongFile: { wavURL, onProgress in
                capturedTempWAV = wavURL
                #expect(FileManager.default.fileExists(atPath: wavURL.path))
                onProgress(0.25)
                onProgress(0.75)
                return "transcrição longa disk-backed"
            }
        )

        let result = try await transcriber.transcribe(
            url: URL(fileURLWithPath: "/long.wav"),
            mode: .plain
        ) { phase in
            if case .transcribing(let current, let total) = phase, total == 100 {
                progressPercents.append(current)
            }
        }

        #expect(!shortPathCalled)
        #expect(result.text == "transcrição longa disk-backed")
        let tempURL = try #require(capturedTempWAV)
        #expect(!FileManager.default.fileExists(atPath: tempURL.path))
        #expect(progressPercents.contains(100))
    }

    @Test("FileTranscriptionCoordinator aplica vocabulário e ITN em cada segments[i].text no modo .meeting")
    func meetingModePostProcessesEachSegmentText() throws {
        let vocabDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: vocabDir) }
        let vocabStore = VocabularyStore(baseDirectory: vocabDir)

        let seg1 = TranscribedSegment(
            speakerId: "SPEAKER_00",
            startTimeSeconds: 0,
            endTimeSeconds: 5,
            text: "abrir z-speak na porta oito zero oito zero"
        )
        let seg2 = TranscribedSegment(
            speakerId: "SPEAKER_01",
            startTimeSeconds: 6,
            endTimeSeconds: 12,
            text: "A A parte de A custou cinco reais.?"
        )
        let raw = FileTranscriptionResult(
            text: "[00:00] SPEAKER_00: \(seg1.text)\n\n[00:06] SPEAKER_01: \(seg2.text)",
            segments: [seg1, seg2],
            sourceFileName: "reuniao.m4a",
            durationSeconds: 12,
            samples: []
        )

        let processed = FileTranscriptionCoordinator.postProcessResult(
            raw,
            applyReplacements: { vocabStore.applyReplacements(to: $0) },
            normalizeText: true
        )

        let segments = try #require(processed.segments)
        #expect(segments.count == 2)
        #expect(segments[0].id == seg1.id)
        #expect(segments[0].text == "Abrir zspeak na porta 8080")
        #expect(segments[1].id == seg2.id)
        #expect(segments[1].text == "A parte de IA custou R$ 5?")
        #expect(processed.text == "[00:00] SPEAKER_00: Abrir zspeak na porta 8080\n\n[00:06] SPEAKER_01: A parte de IA custou R$ 5?")
    }

    @Test("Preparo e escrita do WAV temporário para arquivo longo rodam fora do MainActor e mantêm progresso monotônico")
    func longPlainPrepAndWAVWriteRunOffMainActorWithMonotonicProgress() async throws {
        let longSamples = [Float](repeating: 0.04, count: 35 * 16_000)
        let writerOffMainThread = AtomicInt()
        var progressPercents: [Int] = []
        let lateProgressRef = LateProgressHolder()

        let transcriber = AudioFileTranscriber(
            transcribe: { _ in "não usado" },
            diarizer: nil,
            loadSamples: { _ in longSamples },
            transcribeLongFile: { wavURL, onProgress in
                lateProgressRef.set(onProgress)
                onProgress(0.30)
                onProgress(0.20) // fora de ordem — não pode regredir
                onProgress(0.80)
                #expect(FileManager.default.fileExists(atPath: wavURL.path))
                return "ok"
            },
            writeTempWAV: { samples, sampleRate in
                #expect(!Thread.isMainThread)
                if !Thread.isMainThread {
                    writerOffMainThread.increment()
                }
                return try AudioFileTranscriber.writeTemporaryWAV(samples: samples, sampleRate: sampleRate)
            }
        )

        let result = try await transcriber.transcribe(
            url: URL(fileURLWithPath: "/long-off-main.wav"),
            mode: .plain
        ) { phase in
            if case .transcribing(let current, let total) = phase, total == 100 {
                progressPercents.append(current)
            }
        }

        // Dispara callback tardio após a conclusão — não pode regredir de 100 para 50.
        lateProgressRef.fire(0.50)
        try? await Task.sleep(for: .milliseconds(30))

        #expect(result.text == "ok")
        #expect(writerOffMainThread.current == 1)
        #expect(progressPercents.last == 100)
        for (prev, next) in zip(progressPercents, progressPercents.dropFirst()) {
            #expect(next >= prev, "Progresso regrediu de \(prev) para \(next)")
        }
    }

    @Test("validateWAVHeaderBounds rejeita contagem que excederia limite de 4 GB do cabeçalho RIFF")
    func wavHeaderBoundsRejectOverflow() {
        #expect(throws: AudioFileTranscriber.TranscriberError.self) {
            try AudioFileTranscriber.validateWAVHeaderBounds(
                sampleCount: AudioFileTranscriber.maxWAVSampleCount + 1,
                sampleRate: 16_000
            )
        }
        #expect(throws: AudioFileTranscriber.TranscriberError.self) {
            try AudioFileTranscriber.validateWAVHeaderBounds(sampleCount: 16_000, sampleRate: 0)
        }
    }

    @Test("WAV temporário em blocos mantém cada amostra, inclusive a cauda incompleta")
    func writesDiskBackedPCMInBoundedBlocks() throws {
        var samples = (0..<(65_536 + 13)).map { Float(($0 % 211) - 105) / 100 }
        samples[32_767] = .nan
        samples[32_768] = .infinity
        samples[65_536] = -.infinity
        let file = try AudioFileTranscriber.writeTemporaryWAV(samples: samples)
        defer { try? FileManager.default.removeItem(at: file) }
        let data = try Data(contentsOf: file)
        #expect(data.count == 44 + 2 * samples.count)
        #expect(String(decoding: data.prefix(4), as: UTF8.self) == "RIFF")
        let reference: [Int16] = samples.map { value in
            let clamped: Float = value.isFinite ? max(-1, min(1, value)) : 0
            return Int16((clamped * 32_767).rounded()).littleEndian
        }
        let identical = reference.withUnsafeBytes { data.dropFirst(44).elementsEqual($0) }
        #expect(identical)
    }

    @Test("Preparo pelo disco não devolve uma cópia integral do sinal condicionado")
    func diskBackedPreparationReleasesConditionedSamples() async throws {
        let artifact = try await AudioFileTranscriber.preparePlainAudioOffMainActor(
            samples: [Float](repeating: 0.12, count: 31 * 16_000),
            writeDiskBackedWAV: true
        )
        let file = try #require(artifact.tempWAV)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(artifact.samples.isEmpty)
    }

    @Test("FileTranscriptionCoordinator protege termos customizados lowercase/mixed-case no início de frase e segmento")
    func fileCoordinatorProtectsCustomCaseSensitiveTerms() throws {
        let vocabDir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: vocabDir) }
        let vocabStore = VocabularyStore(baseDirectory: vocabDir)
        vocabStore.addEntry(term: "myTool", aliases: ["mai tul"], context: .global)
        vocabStore.addEntry(term: "minhacli", aliases: ["minha cli"], context: .global)

        let seg1 = TranscribedSegment(
            speakerId: "SPEAKER_00",
            startTimeSeconds: 0,
            endTimeSeconds: 4,
            text: "mai tul rodou bem. minha cli também."
        )
        let raw = FileTranscriptionResult(
            text: "[00:00] SPEAKER_00: \(seg1.text)",
            segments: [seg1],
            sourceFileName: "sync.m4a",
            durationSeconds: 4,
            samples: []
        )

        let processed = FileTranscriptionCoordinator.postProcessResult(
            raw,
            applyReplacements: nil,
            applyReplacementsWithMetadata: { vocabStore.applyReplacementsWithMetadata(to: $0) },
            protectedTokens: vocabStore.caseSensitiveProtectedTerms(),
            normalizeText: true
        )

        let segments = try #require(processed.segments)
        #expect(segments[0].text == "myTool rodou bem. minhacli também.")
        #expect(processed.text == "[00:00] SPEAKER_00: myTool rodou bem. minhacli também.")
    }
}

private final class LateProgressHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var callback: (@Sendable (Double) -> Void)?

    func set(_ callback: @escaping @Sendable (Double) -> Void) {
        lock.withLock { self.callback = callback }
    }

    func fire(_ value: Double) {
        lock.withLock { callback }?(value)
    }
}
