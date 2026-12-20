import AVFoundation
import CoreAudio
import FluidAudio
import Foundation
import Testing
@testable import zspeak

@Suite("Onda 1 - Audio/ASR macOS")
struct Onda1AudioTests {

    // MARK: - MA-1: Serialização de MLModels

    @Test("ModelExecutionGate serializa acessos e prioriza batch sobre preview")
    func modelGateSerializesAndPrioritizesHigh() async throws {
        let gate = Transcriber.ModelExecutionGate()
        let concurrency = SafeCounter()
        let order = ExecutionOrderRecorder()
        let holderStarted = AsyncGate()
        let holderRelease = AsyncGate()

        let holder = Task {
            try await gate.withLock(priority: .preview) {
                concurrency.enter()
                order.append("holder")
                await holderStarted.open()
                await holderRelease.wait()
                concurrency.leave()
            }
        }

        await holderStarted.wait()

        let queuedPreview = Task {
            try await gate.withLock(priority: .preview) {
                concurrency.enter()
                order.append("preview")
                concurrency.leave()
            }
        }
        try await Task.sleep(for: .milliseconds(20))

        let queuedBatch = Task {
            try await gate.withLock(priority: .high) {
                concurrency.enter()
                order.append("batch")
                concurrency.leave()
            }
        }
        try await Task.sleep(for: .milliseconds(20))

        await holderRelease.open()
        try await holder.value
        try await queuedPreview.value
        try await queuedBatch.value

        #expect(concurrency.peak == 1)
        #expect(order.values == ["holder", "batch", "preview"])
    }

    @Test("ModelExecutionGate descarta preview cancelada enquanto aguardava na fila")
    func modelGateSkipsCancelledPreview() async throws {
        let gate = Transcriber.ModelExecutionGate()
        let holderStarted = AsyncGate()
        let holderRelease = AsyncGate()
        let previewRan = AtomicInt()

        let holder = Task {
            try await gate.withLock(priority: .high) {
                await holderStarted.open()
                await holderRelease.wait()
            }
        }
        await holderStarted.wait()

        let preview = Task {
            try await gate.withLock(priority: .preview, checkCancellation: true) {
                previewRan.increment()
            }
        }
        try await Task.sleep(for: .milliseconds(20))
        preview.cancel()
        await holderRelease.open()

        try await holder.value
        do {
            try await preview.value
            Issue.record("Preview cancelada deveria lançar CancellationError")
        } catch {
            #expect(error is CancellationError)
        }
        #expect(previewRan.current == 0)
    }

    // MARK: - MA-2: Restauração do default input e espera cooperativa

    @Test("stop() restaura default input imediatamente após override de microfone não-default")
    func stopRestoresOverriddenDefaultInput() async throws {
        let fakeHAL = FakeDefaultInputHAL(
            devices: ["builtin-mic": 10, "usb-mic": 20],
            currentID: 10
        )
        let factory = Onda1CaptureEngineFactory()
        let capture = AudioCapture(
            engineFactory: { factory.makeEngine() },
            systemDefaultUIDProvider: { fakeHAL.currentUID },
            idleCooldownProvider: { 0 },
            defaultInputAccessor: fakeHAL.accessor
        )

        try await capture.start(deviceUID: "usb-mic")
        #expect(fakeHAL.currentID == 20)
        factory.latest.emit(samples: [0.4, 0.5])
        try await waitUntil { await capture.firstSampleTimestamp != nil }

        let samples = await capture.stop()
        #expect(samples == [0.4, 0.5])
        #expect(fakeHAL.currentID == 10)
        #expect(await capture.isHot == false)
    }

    @Test("stop() mantém hot window quando não houve override do default input")
    func stopKeepsHotWindowWhenUsingDefaultInput() async throws {
        let fakeHAL = FakeDefaultInputHAL(
            devices: ["builtin-mic": 10],
            currentID: 10
        )
        let factory = Onda1CaptureEngineFactory()
        let capture = AudioCapture(
            engineFactory: { factory.makeEngine() },
            systemDefaultUIDProvider: { fakeHAL.currentUID },
            idleCooldownProvider: { 0 },
            defaultInputAccessor: fakeHAL.accessor
        )

        try await capture.start(deviceUID: "builtin-mic")
        #expect(fakeHAL.setCalls.isEmpty)
        factory.latest.emit(samples: [0.2])
        try await waitUntil { await capture.firstSampleTimestamp != nil }

        let samples = await capture.stop()
        #expect(samples == [0.2])
        #expect(await capture.isHot == true)
        #expect(fakeHAL.currentID == 10)
        await capture.coolDown()
    }

    @Test("cancelamento durante espera cooperativa do HAL restaura default sem travar")
    func cancelledOverrideRestoresPromptly() async throws {
        // HAL simulado que nunca reflete o novo ID para exercitar o loop de Task.sleep.
        let fakeHAL = FakeDefaultInputHAL(
            devices: ["builtin-mic": 10, "slow-bt": 30],
            currentID: 10,
            applySetToCurrent: false
        )
        let factory = Onda1CaptureEngineFactory()
        let capture = AudioCapture(
            engineFactory: { factory.makeEngine() },
            systemDefaultUIDProvider: { fakeHAL.currentUID },
            idleCooldownProvider: { 0 },
            defaultInputAccessor: fakeHAL.accessor
        )

        let started = ContinuousClock.now
        let task = Task {
            try await capture.warmUp(deviceUID: "slow-bt")
        }
        try await Task.sleep(for: .milliseconds(40))
        task.cancel()

        do {
            try await task.value
            Issue.record("warmUp cancelado deveria lançar CancellationError")
        } catch {
            #expect(error is CancellationError)
        }
        #expect(ContinuousClock.now - started < .milliseconds(250))
        #expect(fakeHAL.setCalls == [30])
        #expect(fakeHAL.currentID == 10)
        #expect(await capture.isHot == false)
    }

    // MARK: - MA-3: FFmpegTranscoder e StderrBuffer

    @Test("StderrBuffer preserva UTF-8 multibyte partido entre chunks e faz parse incremental")
    func stderrBufferHandlesSplitUTF8AndIncrementalProgress() {
        let buffer = StderrBuffer()
        let line = "Duration: 00:00:10.00, título: áudio ç🎵\nout_time_us=5000000\r\nfalha: operação inválida"
        let bytes = Array(line.utf8)

        // Alimenta de 1 em 1 byte para partir todos os caracteres multibyte.
        for byte in bytes {
            buffer.append(Data([byte]))
        }
        buffer.finish()

        let progress = buffer.parseProgress()
        #expect(progress.durationDetected == true)
        #expect(abs((progress.progress ?? 0) - 0.5) < 0.001)
        #expect(buffer.lastNonProgressLines()?.contains("áudio ç🎵") == true)
        #expect(buffer.lastNonProgressLines()?.contains("operação inválida") == true)

        // Segunda chamada sem nova linha não deve re-detectar duração.
        let second = buffer.parseProgress()
        #expect(second.durationDetected == false)
        #expect(second.progress == nil)
    }

    @Test("StderrBuffer mantém ring buffer limitado mesmo sem Duration")
    func stderrBufferCapsRingBufferWithoutDuration() {
        let buffer = StderrBuffer()

        for i in 0..<2_000 {
            buffer.append(Data("frame=\(i)\nout_time_us=\(i * 1000)\n".utf8))
            _ = buffer.parseProgress()
        }
        for i in 0..<200 {
            buffer.append(Data("erro linha \(i)\n".utf8))
        }

        #expect(buffer.bufferedNonProgressCount == StderrBuffer.maxNonProgressLines)
        let tail = buffer.lastNonProgressLines() ?? ""
        #expect(tail == (195..<200).map { "erro linha \($0)" }.joined(separator: "\n"))
    }

    @Test("StderrBuffer descarta linha malformada gigante sem newline")
    func stderrBufferCapsOversizedPendingLine() {
        let buffer = StderrBuffer()
        let oversized = Data(repeating: 0x41, count: StderrBuffer.maxPendingLineBytes + 128)
        buffer.append(oversized)
        #expect(buffer.bufferedNonProgressCount == 1)
    }

    @Test("FFmpegTranscoder escala SIGTERM para SIGKILL em timeout quando processo ignora TERM")
    func ffmpegEscalatesSigkillOnTimeout() async throws {
        let tmp = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let inputURL = tmp.appendingPathComponent("input.wav")
        let readyURL = tmp.appendingPathComponent("ready")
        try Data("fake".utf8).write(to: inputURL)

        let stubbornScript = tmp.appendingPathComponent("ignore-term.py")
        let script = """
        #!/usr/bin/env python3
        import pathlib, signal, time
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        pathlib.Path("\(readyURL.path)").write_text("ok")
        time.sleep(30)
        """
        try script.write(to: stubbornScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubbornScript.path)

        let started = ContinuousClock.now
        do {
            _ = try await FFmpegTranscoder.shared.transcodeToWAV(
                inputURL: inputURL,
                timeout: 0.8,
                executableOverride: stubbornScript
            )
            Issue.record("Esperado FFmpegError.timeout")
        } catch FFmpegTranscoder.FFmpegError.timeout {
            // OK
        }
        let elapsed = ContinuousClock.now - started
        // Garante que SIG_IGN já estava instalado antes do timeout e que o processo
        // só encerrou após a carência (~500ms) com escalonamento para SIGKILL.
        #expect(FileManager.default.fileExists(atPath: readyURL.path))
        #expect(elapsed >= .milliseconds(1200))
        #expect(elapsed < .seconds(3))
    }

    @Test("FFmpegTranscoder escala SIGTERM para SIGKILL em cancelamento quando processo ignora TERM")
    func ffmpegEscalatesSigkillOnCancellation() async throws {
        let tmp = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let inputURL = tmp.appendingPathComponent("input.wav")
        let readyURL = tmp.appendingPathComponent("ready-cancel")
        try Data("fake".utf8).write(to: inputURL)

        let stubbornScript = tmp.appendingPathComponent("ignore-term-cancel.py")
        let script = """
        #!/usr/bin/env python3
        import pathlib, signal, time
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        pathlib.Path("\(readyURL.path)").write_text("ok")
        time.sleep(30)
        """
        try script.write(to: stubbornScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubbornScript.path)

        let task = Task {
            try await FFmpegTranscoder.shared.transcodeToWAV(
                inputURL: inputURL,
                timeout: 30,
                executableOverride: stubbornScript
            )
        }
        // Espera o processo confirmar que instalou SIG_IGN antes de cancelar.
        try await waitUntil(timeout: .seconds(5), interval: .milliseconds(10)) {
            FileManager.default.fileExists(atPath: readyURL.path)
        }
        let cancelledAt = ContinuousClock.now
        task.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        let elapsedSinceCancel = ContinuousClock.now - cancelledAt
        // Deve esperar a carência (~500ms) após SIGTERM ignorado e morrer por SIGKILL.
        #expect(elapsedSinceCancel >= .milliseconds(450))
        #expect(elapsedSinceCancel < .seconds(3))
    }

    @Test("FFmpegTranscoder não trava quando processo despeja volume grande em stdout")
    func ffmpegDoesNotDeadlockOnLargeStdout() async throws {
        let tmp = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let inputURL = tmp.appendingPathComponent("input.wav")
        try Data("fake".utf8).write(to: inputURL)

        // O último argumento passado pelo transcoder é o caminho do WAV de saída.
        let noisyScript = tmp.appendingPathComponent("noisy-stdout.sh")
        let script = """
        #!/bin/sh
        for last; do :; done
        # > 1 MB em stdout para exceder o buffer do pipe caso stdout não seja nullDevice.
        yes "stdout-data-payload-0123456789abcdef" | head -n 40000
        printf "RIFF" > "$last"
        exit 0
        """
        try script.write(to: noisyScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: noisyScript.path)

        let outputURL = try await FFmpegTranscoder.shared.transcodeToWAV(
            inputURL: inputURL,
            timeout: 5,
            executableOverride: noisyScript
        )
        defer { try? FileManager.default.removeItem(at: outputURL) }
        #expect(FileManager.default.fileExists(atPath: outputURL.path))
    }

    @Test("FFmpegTranscoder propaga launchFailed quando executável não existe")
    func ffmpegLaunchFailedCleanly() async throws {
        let tmp = try makeTmpDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let inputURL = tmp.appendingPathComponent("input.wav")
        try Data("fake".utf8).write(to: inputURL)
        let missing = tmp.appendingPathComponent("nao-existe")

        do {
            _ = try await FFmpegTranscoder.shared.transcodeToWAV(
                inputURL: inputURL,
                executableOverride: missing
            )
            Issue.record("Esperado launchFailed")
        } catch FFmpegTranscoder.FFmpegError.launchFailed {
            // OK
        }
    }

    // MARK: - MA-4: Guarda PT-BR multi-palavra e substituição CTC por offset reverso

    @Test("shouldExcludeSpanFromEnglishCTC bloqueia spans multi-palavra com palavras de colisão PT-BR")
    func ctcGuardBlocksMultiWordPTBRCollisions() {
        for blocked in ["a parte", "na pasta", "esta pronto", "deploy pronto", "meu microfone", "para remover", "git remoto"] {
            #expect(
                PTBRVocabularyGuard.shouldExcludeSpanFromEnglishCTC(blocked),
                "Deveria bloquear '\(blocked)'"
            )
        }
        for allowed in ["cloud code", "swift ui", "open ai", "zspeak"] {
            #expect(
                !PTBRVocabularyGuard.shouldExcludeSpanFromEnglishCTC(allowed),
                "Não deveria bloquear '\(allowed)'"
            )
        }
    }

    @Test("resolveCTCRescoring substitui apenas a ocorrência exata em caso misto com palavra repetida")
    func resolveCTCRescoringReplacesExactDuplicateOccurrence() throws {
        let timings: [TokenTiming] = [
            TokenTiming(token: "▁fica", tokenId: 1, startTime: 0.0, endTime: 0.2, confidence: 0.9),
            TokenTiming(token: "▁na", tokenId: 2, startTime: 0.2, endTime: 0.3, confidence: 0.9),
            TokenTiming(token: "▁pasta", tokenId: 3, startTime: 0.3, endTime: 0.5, confidence: 0.9),
            TokenTiming(token: "▁foo", tokenId: 4, startTime: 0.5, endTime: 0.7, confidence: 0.9),
            TokenTiming(token: "▁e", tokenId: 5, startTime: 0.7, endTime: 0.8, confidence: 0.9),
            TokenTiming(token: "▁depois", tokenId: 6, startTime: 0.8, endTime: 1.0, confidence: 0.9),
            TokenTiming(token: "▁foo.", tokenId: 7, startTime: 1.0, endTime: 1.2, confidence: 0.9),
        ]
        let replacements = try decodeReplacements([
            ("na pasta", "paste"),
            ("foo", "bar"),
        ])

        let resolution = Transcriber.resolveCTCRescoring(
            originalText: "fica na pasta foo e depois foo.",
            rescoredText: "fica paste foo e depois bar.",
            replacements: replacements,
            tokenTimings: timings
        )

        #expect(resolution.blocked.map(\.originalWord) == ["na pasta"])
        #expect(resolution.accepted.map(\.replacementWord) == ["bar"])
        #expect(resolution.text == "fica na pasta foo e depois bar.")
    }

    @Test("resolveCTCRescoring aplica múltiplas edições em ordem reversa sem deslocar offsets")
    func resolveCTCRescoringAppliesReverseOrderEdits() throws {
        let timings: [TokenTiming] = [
            TokenTiming(token: "▁foo", tokenId: 1, startTime: 0.0, endTime: 0.2, confidence: 0.9),
            TokenTiming(token: "▁a", tokenId: 2, startTime: 0.2, endTime: 0.3, confidence: 0.9),
            TokenTiming(token: "▁parte", tokenId: 3, startTime: 0.3, endTime: 0.5, confidence: 0.9),
            TokenTiming(token: "▁foo", tokenId: 4, startTime: 0.5, endTime: 0.7, confidence: 0.9),
        ]
        let replacements = try decodeReplacements([
            ("foo", "alpha-beta"),
            ("a parte", "paste"),
            ("foo", "zspeak"),
        ])

        let resolution = Transcriber.resolveCTCRescoring(
            originalText: "foo a parte foo",
            rescoredText: "alpha-beta paste zspeak",
            replacements: replacements,
            tokenTimings: timings
        )

        #expect(resolution.blocked.map(\.originalWord) == ["a parte"])
        #expect(resolution.accepted.count == 2)
        #expect(resolution.text == "alpha-beta a parte zspeak")
    }

    // MARK: - Helpers

    private func makeTmpDir() throws -> URL {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        return tmp
    }

    private func decodeReplacements(_ pairs: [(String, String)]) throws -> [VocabularyRescorer.RescoringResult] {
        let payload = pairs.map { original, replacement in
            """
            {
              "originalWord": "\(original)",
              "originalScore": -1.0,
              "replacementWord": "\(replacement)",
              "replacementScore": -0.3,
              "shouldReplace": true,
              "reason": "ctc"
            }
            """
        }.joined(separator: ",")
        return try JSONDecoder().decode(
            [VocabularyRescorer.RescoringResult].self,
            from: Data("[\(payload)]".utf8)
        )
    }
}

private final class SafeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var active = 0
    private var maxSeen = 0

    func enter() {
        lock.withLock {
            active += 1
            if active > maxSeen { maxSeen = active }
        }
    }

    func leave() {
        lock.withLock { active -= 1 }
    }

    var peak: Int { lock.withLock { maxSeen } }
}

private final class ExecutionOrderRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    var values: [String] { lock.withLock { storage } }
    func append(_ value: String) { lock.withLock { storage.append(value) } }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}

private final class FakeDefaultInputHAL: @unchecked Sendable {
    private let lock = NSLock()
    private let devices: [String: AudioDeviceID]
    private var storedCurrentID: AudioDeviceID
    private let applySetToCurrent: Bool
    private var storedSetCalls: [AudioDeviceID] = []

    init(devices: [String: AudioDeviceID], currentID: AudioDeviceID, applySetToCurrent: Bool = true) {
        self.devices = devices
        self.storedCurrentID = currentID
        self.applySetToCurrent = applySetToCurrent
    }

    var currentID: AudioDeviceID { lock.withLock { storedCurrentID } }
    var setCalls: [AudioDeviceID] { lock.withLock { storedSetCalls } }
    var currentUID: String? {
        lock.withLock {
            devices.first { $0.value == storedCurrentID }?.key
        }
    }

    var accessor: AudioCapture.SystemDefaultInputAccessor {
        AudioCapture.SystemDefaultInputAccessor(
            findDeviceID: { [self] uid in
                guard let id = devices[uid] else {
                    throw AudioCaptureError.coreAudioDeviceNotFound(uid: uid)
                }
                return id
            },
            currentID: { [self] in
                lock.withLock { storedCurrentID }
            },
            setID: { [self] newID in
                lock.withLock {
                    storedSetCalls.append(newID)
                    if applySetToCurrent {
                        storedCurrentID = newID
                    }
                }
            }
        )
    }
}

private final class Onda1CaptureEngineFactory: @unchecked Sendable {
    private let lock = NSLock()
    private var engines: [Onda1CaptureEngine] = []
    var latest: Onda1CaptureEngine { lock.withLock { engines.last! } }

    func makeEngine() -> any AudioCaptureEngine {
        let engine = Onda1CaptureEngine()
        lock.withLock { engines.append(engine) }
        return engine
    }
}

private final class Onda1CaptureEngine: NSObject, AudioCaptureEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var tap: AVAudioNodeTapBlock?

    var isRunning: Bool { lock.withLock { running } }
    var inputFormat: AVAudioFormat { AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)! }
    var configurationChangeSource: AnyObject { self }
    func setVoiceProcessingEnabled(_ enabled: Bool) throws {}
    func installInputTap(_ block: @escaping AVAudioNodeTapBlock) { lock.withLock { tap = block } }
    func removeInputTap() { lock.withLock { tap = nil } }
    func prepare() {}
    func start() throws { lock.withLock { running = true } }
    func stop() { lock.withLock { running = false } }

    func emit(samples: [Float]) {
        guard let callback = lock.withLock({ tap }) else { return }
        let buffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(max(1, samples.count)))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for (index, sample) in samples.enumerated() {
            buffer.floatChannelData![0][index] = sample
        }
        callback(buffer, AVAudioTime(sampleTime: 0, atRate: 16_000))
    }
}
