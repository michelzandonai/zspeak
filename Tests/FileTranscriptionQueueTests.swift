import Foundation
import Testing
@testable import zspeak

@Suite("FileTranscriptionQueue")
@MainActor
struct FileTranscriptionQueueTests {

    // MARK: - Helpers

    private func makeTmpDir() throws -> URL {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zspeak-queue-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        return tmp
    }

    /// Cria um arquivo com extensão suportada. O conteúdo não importa: o
    /// handler de transcrição é falso nestes testes.
    private func makeFile(named name: String, in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data([0x00, 0x01, 0x02]).write(to: url)
        return url
    }

    private func makeResult(text: String, fileName: String, samples: [Float] = []) -> FileTranscriptionResult {
        FileTranscriptionResult(
            text: text,
            segments: nil,
            sourceFileName: fileName,
            durationSeconds: 1.5,
            samples: samples
        )
    }

    /// Instala um handler que devolve "texto de <arquivo>" e registra a ordem.
    private func installEchoHandler(
        on queue: FileTranscriptionQueue,
        recorder: OrderRecorder? = nil
    ) {
        queue.transcribeHandler = { [weak recorder] request, onProgress in
            recorder?.append(request.url.lastPathComponent)
            onProgress(.transcribing(current: 1, total: 1))
            return FileTranscriptionQueue.Outcome(
                result: FileTranscriptionResult(
                    text: "texto de \(request.url.lastPathComponent)",
                    segments: nil,
                    sourceFileName: request.url.lastPathComponent,
                    durationSeconds: 1.5,
                    samples: [0.1, 0.2]
                ),
                recordID: UUID()
            )
        }
    }

    @MainActor
    final class OrderRecorder {
        var values: [String] = []
        func append(_ value: String) { values.append(value) }
    }

    private func waitUntilIdle(_ queue: FileTranscriptionQueue, timeout: TimeInterval = 15) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while queue.isRunning || queue.items.contains(where: { !$0.status.isFinished }) {
            if Date() > deadline { Issue.record("Fila não terminou em \(timeout)s"); return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    // MARK: - Enfileiramento

    @Test("A opção de guardar só neste Mac acompanha o item, sem contaminar o lote seguinte")
    func propagatesLocalOnlyPerItem() async throws {
        let queue = FileTranscriptionQueue()
        var received: [Bool] = []
        queue.transcribeHandler = { request, _ in
            received.append(request.localOnly)
            return .init(result: self.makeResult(text: "texto", fileName: request.url.lastPathComponent), recordID: nil)
        }
        queue.enqueue(urls: [URL(fileURLWithPath: "/privado.wav")], mode: .plain, localOnly: true)
        queue.enqueue(urls: [URL(fileURLWithPath: "/normal.wav")], mode: .plain)
        try await waitUntilIdle(queue)
        #expect(queue.items.map(\.localOnly) == [true, false])
        #expect(received == [true, false])
    }

    @Test("Nova tentativa herda privacidade, pula preparo de vozes e compartilha a origem temporária")
    func retrySharesSourceAndPrivacy() async throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = try makeFile(named: "reuniao.wav", in: dir)
        let queue = FileTranscriptionQueue()
        let recovery = MeetingRecovery(
            audioDigest: Data([1, 2, 3]),
            missing: [SpeakerSegment(speakerId: "A", startTimeSeconds: 1, endTimeSeconds: 2)],
            recognized: [TranscribedSegment(speakerId: "B", startTimeSeconds: 0, endTimeSeconds: 1, text: "início")]
        )
        var preparations = 0
        queue.prepareForMode = { _ in preparations += 1 }
        var received: [Bool] = []
        queue.transcribeHandler = { request, _ in
            received.append(request.localOnly)
            var result = self.makeResult(text: "texto", fileName: source.lastPathComponent)
            if let retry = request.retryMeeting {
                #expect(retry.missing == recovery.missing)
                #expect(FileManager.default.fileExists(atPath: source.path))
            } else {
                result.meetingRecovery = recovery
            }
            return .init(result: result, recordID: nil)
        }
        let ids = queue.enqueue(urls: [source], mode: .meeting, ownsSourceFiles: true, localOnly: true)
        try await waitUntilIdle(queue)
        let retryID = try #require(queue.retryMissingSegments(itemID: ids[0], localOnly: false))
        queue.clearFinished()
        #expect(FileManager.default.fileExists(atPath: source.path))
        try await waitUntilIdle(queue)
        #expect(queue.item(id: retryID)?.status == .done)
        #expect(received == [true, true])
        #expect(preparations == 1)
        #expect(queue.retryMissingSegments(itemID: retryID, localOnly: false) == nil)
        // Uma repetição completa usa a mesma origem e a mesma proteção.
        queue.enqueue(urls: [source], mode: .plain)
        queue.clearFinished()
        #expect(FileManager.default.fileExists(atPath: source.path))
        try await waitUntilIdle(queue)
        #expect(received == [true, true, true])
        queue.clearFinished()
        #expect(!FileManager.default.fileExists(atPath: source.path))
    }

    @Test("Arquivo com extensão não suportada entra como falha visível")
    func unsupportedFileBecomesFailedItem() throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let queue = FileTranscriptionQueue()

        let txt = try makeFile(named: "notas.txt", in: dir)
        let ids = queue.enqueue(urls: [txt], mode: .plain)

        #expect(ids.count == 1)
        #expect(queue.items.count == 1)
        #expect(queue.failedCount == 1)
        #expect(queue.items[0].errorMessage?.contains("não é suportado") == true)
        // Nada aceito: a fila não deve nem tentar rodar.
        #expect(queue.isRunning == false)
    }

    @Test("Lote roda em série, na ordem, e conclui todos os itens")
    func processesBatchInOrder() async throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let queue = FileTranscriptionQueue()
        let recorder = OrderRecorder()
        installEchoHandler(on: queue, recorder: recorder)

        let urls = try (1...3).map { try makeFile(named: "\($0).wav", in: dir) }
        queue.enqueue(urls: urls, mode: .plain)

        try await waitUntilIdle(queue)

        #expect(recorder.values == ["1.wav", "2.wav", "3.wav"])
        #expect(queue.doneCount == 3)
        #expect(queue.failedCount == 0)
    }

    @Test("Texto consolidado traz o nome de cada arquivo e ignora não concluídos")
    func combinedTextIncludesFileNames() async throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let queue = FileTranscriptionQueue()
        installEchoHandler(on: queue)

        let ok = try makeFile(named: "audio1.wav", in: dir)
        let bad = try makeFile(named: "planilha.csv", in: dir)
        queue.enqueue(urls: [ok, bad], mode: .plain)

        try await waitUntilIdle(queue)

        let combined = queue.combinedText
        #expect(combined.contains("— audio1.wav —"))
        #expect(combined.contains("texto de audio1.wav"))
        #expect(combined.contains("planilha.csv") == false)
    }

    @Test("Falha do handler vira item .failed com a mensagem do erro")
    func handlerErrorMarksItemFailed() async throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let queue = FileTranscriptionQueue()
        queue.transcribeHandler = { _, _ in
            throw AudioFileTranscriber.TranscriberError.emptyAudio
        }

        let url = try makeFile(named: "curto.wav", in: dir)
        queue.enqueue(urls: [url], mode: .plain)
        try await waitUntilIdle(queue)

        #expect(queue.failedCount == 1)
        #expect(queue.items[0].errorMessage?.contains("vazio") == true)
    }

    @Test("onQueueFinished reporta os IDs concluídos e a contagem de falhas")
    func reportsFinishedCounts() async throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let queue = FileTranscriptionQueue()
        let recorder = OrderRecorder()
        queue.transcribeHandler = { request, _ in
            if request.url.lastPathComponent == "ruim.wav" {
                throw AudioFileTranscriber.TranscriberError.emptyAudio
            }
            return FileTranscriptionQueue.Outcome(
                result: FileTranscriptionResult(
                    text: "ok",
                    segments: nil,
                    sourceFileName: request.url.lastPathComponent,
                    durationSeconds: 1,
                    samples: []
                ),
                recordID: nil
            )
        }
        let finishedBox = FinishedBox()
        queue.onQueueFinished = { succeededIDs, failed in
            finishedBox.record(ids: succeededIDs, failed: failed)
            recorder.append("finished")
        }

        let good = try makeFile(named: "bom.wav", in: dir)
        let bad = try makeFile(named: "ruim.wav", in: dir)
        queue.enqueue(urls: [good, bad], mode: .plain)
        try await waitUntilIdle(queue)

        #expect(recorder.values == ["finished"])
        #expect(finishedBox.failed == 1)
        #expect(finishedBox.ids.count == 1)
        #expect(queue.item(id: finishedBox.ids[0])?.fileName == "bom.wav")
    }

    @Test("Clipboard do lote só considera o que terminou nesta rodada")
    func combinedTextIsScopedToRun() async throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let queue = FileTranscriptionQueue()
        installEchoHandler(on: queue)

        // Primeira rodada, deixada na lista.
        let antigo = try makeFile(named: "antigo.wav", in: dir)
        queue.enqueue(urls: [antigo], mode: .plain)
        try await waitUntilIdle(queue)

        // Segunda rodada: o consolidado desta rodada não pode trazer o antigo.
        let novo = try makeFile(named: "novo.wav", in: dir)
        let ids = queue.enqueue(urls: [novo], mode: .plain)
        try await waitUntilIdle(queue)

        let daRodada = queue.combinedText(for: ids)
        #expect(daRodada.contains("novo.wav"))
        #expect(daRodada.contains("antigo.wav") == false)

        // Já o botão "Copiar tudo" continua entregando a lista inteira.
        #expect(queue.combinedText.contains("antigo.wav"))
        #expect(queue.combinedText.contains("novo.wav"))
    }

    @MainActor
    final class FinishedBox {
        var ids: [UUID] = []
        var failed = 0
        func record(ids: [UUID], failed: Int) {
            self.ids = ids
            self.failed = failed
        }
    }

    @Test("prepareForMode roda antes do item de reunião")
    func callsPrepareForMode() async throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let queue = FileTranscriptionQueue()
        let recorder = OrderRecorder()
        queue.prepareForMode = { mode in
            recorder.append("prepare:\(mode.rawValue)")
        }
        queue.transcribeHandler = { request, _ in
            recorder.append("transcribe")
            return FileTranscriptionQueue.Outcome(
                result: FileTranscriptionResult(
                    text: "ok",
                    segments: nil,
                    sourceFileName: request.url.lastPathComponent,
                    durationSeconds: 1,
                    samples: []
                ),
                recordID: nil
            )
        }

        let url = try makeFile(named: "reuniao.wav", in: dir)
        queue.enqueue(urls: [url], mode: .meeting)
        try await waitUntilIdle(queue)

        #expect(recorder.values == ["prepare:meeting", "transcribe"])
    }

    // MARK: - Cancelamento e limpeza

    @Test("cancelAll marca os pendentes como cancelados")
    func cancelAllMarksPending() async throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let queue = FileTranscriptionQueue()
        // Handler que trava até ser cancelado: mantém a fila ocupada no item 1.
        queue.transcribeHandler = { _, _ in
            try await Task.sleep(nanoseconds: 5_000_000_000)
            throw CancellationError()
        }

        let urls = try (1...3).map { try makeFile(named: "\($0).wav", in: dir) }
        queue.enqueue(urls: urls, mode: .plain)

        // Espera o primeiro item sair de .pending
        let deadline = Date().addingTimeInterval(15)
        while queue.items[0].status.isPending {
            if Date() > deadline { Issue.record("Item 1 não começou"); return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        queue.cancelAll()
        try await waitUntilIdle(queue)

        #expect(queue.doneCount == 0)
        #expect(queue.items.allSatisfy { $0.status == .cancelled })
    }

    @Test("cancelAll preserva WAV em leitura e limpa apenas após cancelar", arguments: [false, true])
    func cancelAllDefersActiveFileCleanup(ownsSource: Bool) async throws {
        try await assertActiveFileCleanup(reset: false, ownsSource: ownsSource)
    }

    @Test("reset aguarda leitor antes de apagar temporários e preserva original", arguments: [false, true])
    func resetDefersActiveFileCleanup(ownsSource: Bool) async throws {
        try await assertActiveFileCleanup(reset: true, ownsSource: ownsSource)
    }

    private func assertActiveFileCleanup(reset: Bool, ownsSource: Bool) async throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = try makeFile(named: "origem.wav", in: dir)
        let prepared = try makeFile(named: "preparado.wav", in: dir)
        let queue = FileTranscriptionQueue()
        let (started, continuation) = AsyncStream<Void>.makeStream()
        let allowReadToFinish = DispatchSemaphore(value: 0)
        var transcribeCalled = false
        let transcriber = AudioFileTranscriber(
            transcribe: { _ in
                transcribeCalled = true
                return "não deveria transcrever"
            },
            diarizer: nil,
            loadSamples: { url in
                #expect(url == prepared)
                continuation.yield(())
                #expect(allowReadToFinish.wait(timeout: .now() + 5) == .success)
                #expect(FileManager.default.fileExists(atPath: url.path))
                return [Float](repeating: 0.1, count: 16_000)
            }
        )
        queue.transcribeHandler = { request, onProgress in
            let result = try await transcriber.transcribe(
                url: request.url,
                mode: request.mode,
                preTranscodedURL: request.preTranscodedURL,
                onProgress: onProgress
            )
            return FileTranscriptionQueue.Outcome(result: result, recordID: nil)
        }
        let id = try #require(queue.enqueue(urls: [source], mode: .plain, ownsSourceFiles: ownsSource).first)
        queue.attach(prepared: prepared, to: id)
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()

        if reset { queue.reset() } else { queue.cancelAll() }
        #expect(queue.isRunning)
        #expect(FileManager.default.fileExists(atPath: source.path))
        #expect(FileManager.default.fileExists(atPath: prepared.path))
        allowReadToFinish.signal()
        try await waitUntilIdle(queue)

        #expect(!transcribeCalled)
        #expect(!FileManager.default.fileExists(atPath: prepared.path))
        if !reset {
            #expect(queue.item(id: id)?.status == .cancelled)
            #expect(FileManager.default.fileExists(atPath: source.path))
            queue.clearFinished()
        }
        #expect(FileManager.default.fileExists(atPath: source.path) == !ownsSource)
    }

    @Test("clearFinished remove só os itens já finalizados")
    func clearFinishedKeepsPending() async throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let queue = FileTranscriptionQueue()
        installEchoHandler(on: queue)

        let urls = try (1...2).map { try makeFile(named: "\($0).wav", in: dir) }
        queue.enqueue(urls: urls, mode: .plain)
        try await waitUntilIdle(queue)

        #expect(queue.items.count == 2)
        queue.clearFinished()
        #expect(queue.items.isEmpty)
    }

    @Test("Transcrever de novo tira o item antigo, sem texto repetido no Copiar tudo")
    func removeDropsFinishedItem() async throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let queue = FileTranscriptionQueue()
        installEchoHandler(on: queue)

        let url = try makeFile(named: "audio.wav", in: dir)
        let first = try #require(queue.enqueue(urls: [url], mode: .plain).first)
        try await waitUntilIdle(queue)

        // Segunda rodada do MESMO arquivo, como no botão "Transcrever de novo".
        queue.remove(itemID: first)
        _ = queue.enqueue(urls: [url], mode: .plain)
        try await waitUntilIdle(queue)

        #expect(queue.items.count == 1)
        #expect(queue.item(id: first) == nil)
        // Uma ocorrência só: o item antigo não sobrou para duplicar o texto.
        #expect(queue.combinedText.components(separatedBy: "texto de audio.wav").count == 2)
        // O arquivo do usuário continua em disco.
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test("Item em execução não é removido pelo remove")
    func removeIgnoresRunningItem() async throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let queue = FileTranscriptionQueue()

        // Gate determinístico: mantém o item em execução até o teste tentar removê-lo.
        let started = AsyncStream<Void>.makeStream()
        var releaseContinuation: CheckedContinuation<Void, Never>?
        queue.transcribeHandler = { [self] request, _ in
            started.continuation.yield()
            await withCheckedContinuation { continuation in
                releaseContinuation = continuation
            }
            return FileTranscriptionQueue.Outcome(
                result: makeResult(text: "ok", fileName: request.url.lastPathComponent),
                recordID: nil
            )
        }

        let url = try makeFile(named: "lento.wav", in: dir)
        let id = try #require(queue.enqueue(urls: [url], mode: .plain).first)

        var iterator = started.stream.makeAsyncIterator()
        _ = await iterator.next()
        #expect(queue.item(id: id)?.status == .running)

        queue.remove(itemID: id)
        #expect(queue.items.count == 1)
        #expect(queue.item(id: id)?.status == .running)

        releaseContinuation?.resume()
        releaseContinuation = nil
        try await waitUntilIdle(queue)
        #expect(queue.item(id: id)?.status == .done)
    }

    @Test("Arquivo temporário de ingestão é apagado ao sair da fila")
    func removesOwnedSourceFile() async throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let queue = FileTranscriptionQueue()
        installEchoHandler(on: queue)

        let url = try makeFile(named: "recebido.wav", in: dir)
        queue.enqueue(urls: [url], mode: .plain, ownsSourceFiles: true)
        try await waitUntilIdle(queue)

        // Ainda existe enquanto o item está na lista (permite reprocessar).
        #expect(FileManager.default.fileExists(atPath: url.path))

        queue.clearFinished()
        #expect(FileManager.default.fileExists(atPath: url.path) == false)
    }

    @Test("Arquivo de origem que não é da fila nunca é apagado")
    func keepsUserOwnedSourceFile() async throws {
        let dir = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let queue = FileTranscriptionQueue()
        installEchoHandler(on: queue)

        let url = try makeFile(named: "meu-audio.wav", in: dir)
        queue.enqueue(urls: [url], mode: .plain)
        try await waitUntilIdle(queue)
        queue.clearFinished()

        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: - Memória

    @Test("Modo texto corrido descarta samples; reunião mantém para tocar trechos")
    func trimsSamplesOnlyForPlainMode() {
        let heavy = makeResult(text: "oi", fileName: "a.wav", samples: Array(repeating: 0.5, count: 16_000))

        let plain = FileTranscriptionQueue.trimmedForStorage(heavy, mode: .plain)
        #expect(plain.samples.isEmpty)
        #expect(plain.text == "oi")
        #expect(plain.durationSeconds == heavy.durationSeconds)

        let meeting = FileTranscriptionQueue.trimmedForStorage(heavy, mode: .meeting)
        #expect(meeting.samples.count == 16_000)
    }

    @Test("Reuniões longas conservam só a amostra de cada voz e os avisos de perda")
    func longMeetingRetainsOnlyPlayableSnippets() {
        let segments = [
            TranscribedSegment(speakerId: "A", startTimeSeconds: 0, endTimeSeconds: 12, text: "início"),
            TranscribedSegment(speakerId: "B", startTimeSeconds: 12, endTimeSeconds: 24, text: "fim")
        ]
        let samples = [Float](repeating: 0.1, count: 12 * 16_000) + [Float](repeating: 0.2, count: 12 * 16_000)
        let raw = FileTranscriptionResult(
            text: "transcrição parcial", segments: segments, sourceFileName: "a.wav",
            durationSeconds: 24, samples: samples, failedSegments: [10.0...11.0]
        )
        let stored = FileTranscriptionQueue.trimmedForStorage(raw, mode: .meeting)
        #expect(stored.samples.isEmpty)
        #expect(stored.failedSegments == raw.failedSegments)
        for speaker in ["A", "B"] {
            let expected = SpeakerSnippetBuilder.buildSnippet(samples: samples, segments: segments, speakerId: speaker)
            #expect(stored.speakerPreviews[speaker] == expected)
            #expect(stored.speakerPreviews[speaker]?.count == 10 * 16_000)
        }
    }

    @Test("Só formatos de ffmpeg entram no prefetch de transcodificação")
    func detectsFilesNeedingTranscoding() {
        #expect(FileTranscriptionQueue.needsTranscoding(URL(fileURLWithPath: "/tmp/a.opus")))
        #expect(FileTranscriptionQueue.needsTranscoding(URL(fileURLWithPath: "/tmp/a.OGG")))
        #expect(FileTranscriptionQueue.needsTranscoding(URL(fileURLWithPath: "/tmp/a.wav")) == false)
        #expect(FileTranscriptionQueue.needsTranscoding(URL(fileURLWithPath: "/tmp/a.m4a")) == false)
    }
}
