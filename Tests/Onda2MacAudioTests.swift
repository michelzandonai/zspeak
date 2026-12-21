import AVFoundation
import CoreAudio
import FluidAudio
import Foundation
import Testing
@testable import zspeak

@Suite("Onda 2 - Audio/ASR macOS")
struct Onda2MacAudioTests {

    // MARK: - MA-5: DiarizationManager (coalescência, idleTimer, cache de modelos, progresso)

    @Test("DiarizationManager coalesce chamadas concorrentes a prepare() em um único loadModels")
    func diarizationPrepareCoalescesConcurrentCalls() async throws {
        let harness = FakeDiarizerHarness(loadDelay: .milliseconds(80))
        let manager = DiarizationManager(idleTimeout: 60, backend: harness.backend)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<5 {
                group.addTask {
                    try await manager.prepare()
                }
            }
            try await group.waitForAll()
        }

        #expect(harness.loadCount == 1)
        #expect(harness.runnerSpeakers == [nil])
        #expect(await manager.modelState == .ready)
    }

    @Test("DiarizationManager limpa prepareTask após erro permitindo nova tentativa")
    func diarizationPrepareClearsTaskOnFailureAndRetries() async throws {
        let harness = FakeDiarizerHarness(failLoadsRemaining: 1)
        let manager = DiarizationManager(idleTimeout: 60, backend: harness.backend)

        await #expect(throws: DiarizationManager.DiarizerError.self) {
            try await manager.prepare()
        }
        if case .error = await manager.modelState {
            // OK
        } else {
            Issue.record("Estado deveria ser .error após falha no prepare()")
        }

        try await manager.prepare()
        #expect(harness.loadCount == 2)
        #expect(await manager.modelState == .ready)
    }

    @Test("DiarizationManager suspende idleTimer durante diarize() concorrente e descarrega após o fim")
    func diarizationSuspendsIdleTimerWhileActive() async throws {
        let harness = FakeDiarizerHarness(processDelay: .milliseconds(180))
        let manager = DiarizationManager(idleTimeout: 0.06, backend: harness.backend)

        try await manager.prepare()
        async let first = manager.diarize(samples: [Float](repeating: 0.1, count: 16_000), numSpeakers: nil)
        try await Task.sleep(for: .milliseconds(60))
        async let second = manager.diarize(samples: [Float](repeating: 0.2, count: 16_000), numSpeakers: nil)

        // Mesmo após ultrapassar o idleTimeout (60 ms), os modelos continuam prontos.
        try await Task.sleep(for: .milliseconds(90))
        #expect(await manager.activeDiarizeCount >= 1)
        #expect(await manager.modelState == .ready)

        let segmentsA = try await first
        let segmentsB = try await second
        #expect(segmentsA.count == 1)
        #expect(segmentsB.count == 1)
        #expect(await manager.activeDiarizeCount == 0)

        // Depois que todas as diarizações terminam, o idleTimer volta a rodar e descarrega.
        try await waitUntil(timeout: .seconds(2), interval: .milliseconds(15)) {
            await manager.modelState == .notReady
        }
        #expect(harness.loadCount == 1)
    }

    @Test("DiarizationManager reaproveita modelos em cache ao trocar numSpeakers sem recarregar")
    func diarizationCachesModelsAcrossNumSpeakersChanges() async throws {
        let harness = FakeDiarizerHarness()
        let manager = DiarizationManager(idleTimeout: 60, backend: harness.backend)

        try await manager.prepare()
        _ = try await manager.diarize(samples: [Float](repeating: 0.1, count: 16_000), numSpeakers: 2)
        _ = try await manager.diarize(samples: [Float](repeating: 0.1, count: 16_000), numSpeakers: 3)
        _ = try await manager.diarize(samples: [Float](repeating: 0.1, count: 16_000), numSpeakers: 3)

        #expect(harness.loadCount == 1)
        #expect(harness.runnerSpeakers == [nil, 2, 3])
    }

    @Test("DiarizationManager.deleteModels() invalida prepare() em voo sem ressuscitar cache")
    func diarizationDeleteModelsInvalidatesInFlightPrepare() async throws {
        let loadStarted = Onda2AsyncGate()
        let allowLoadFinish = Onda2AsyncGate()
        let harness = FakeDiarizerHarness(
            onLoadStarted: { await loadStarted.open() },
            waitBeforeLoadFinishes: { await allowLoadFinish.wait() }
        )
        let manager = DiarizationManager(idleTimeout: 60, backend: harness.backend)

        let prepareTask = Task {
            try await manager.prepare()
        }
        await loadStarted.wait()
        try await manager.deleteModels()
        await allowLoadFinish.open()

        await #expect(throws: CancellationError.self) {
            try await prepareTask.value
        }
        #expect(await manager.modelState == .notReady)
    }

    @Test("AudioFileTranscriber conecta progressCallback real da diarização")
    @MainActor
    func audioFileTranscriberForwardsRealDiarizationProgress() async throws {
        let harness = FakeDiarizerHarness(
            processDelay: .milliseconds(30),
            progressSteps: [(1, 4), (2, 4), (4, 4)]
        )
        let diarizer = DiarizationManager(idleTimeout: 60, backend: harness.backend)
        let audio = [Float](repeating: 0.1, count: 32_000)

        var observedDiarizing: [(elapsed: TimeInterval, estimated: TimeInterval)] = []
        let transcriber = AudioFileTranscriber(
            transcribe: { _ in "ola reuniao" },
            diarizer: diarizer,
            loadSamples: { _ in audio }
        )

        let result = try await transcriber.transcribe(
            url: URL(fileURLWithPath: "/reuniao.wav"),
            mode: .meeting,
            numSpeakers: 2
        ) { phase in
            if case .diarizing(let elapsed, let estimated) = phase {
                observedDiarizing.append((elapsed, estimated))
            }
        }

        #expect(result.segments?.count == 1)
        #expect(harness.progressCallbackInvocations == 3)
        #expect(observedDiarizing.count >= 2)
        // Testa a função pura de ETA com progresso real.
        let eta = AudioFileTranscriber.diarizationEstimatedTotal(
            elapsed: 10,
            chunksProcessed: 2,
            totalChunks: 4,
            fallback: 99
        )
        #expect(abs(eta - 20) < 0.001)
        #expect(
            AudioFileTranscriber.diarizationEstimatedTotal(
                elapsed: 10,
                chunksProcessed: 0,
                totalChunks: 4,
                fallback: 99
            ) == 99
        )
    }

    // MARK: - MA-7: SpeechSignalConditioner vDSP/in-place e liberação de samples >30 min

    @Test("SpeechSignalConditioner in-place (vDSP) preserva resultado do high-pass e normalização")
    func speechSignalConditionerInPlaceMatchesOutOfPlace() {
        let quiet = (0..<16_000).map { Float(0.02) * sin(2 * .pi * 220 * Float($0) / 16_000) }
        var spiky = quiet
        spiky[120] = 0.90

        for signal in [quiet, spiky] {
            var inPlaceHP = signal
            SpeechSignalConditioner.highPassFilterInPlace(&inPlaceHP)
            #expect(inPlaceHP == SpeechSignalConditioner.highPassFiltered(signal))

            var inPlaceNorm = inPlaceHP
            SpeechSignalConditioner.normalizeLoudnessInPlace(&inPlaceNorm)
            let outOfPlaceNorm = SpeechSignalConditioner.normalizedLoudness(inPlaceHP)
            #expect(inPlaceNorm.count == outOfPlaceNorm.count)
            var maxDiff: Float = 0
            for index in 0..<inPlaceNorm.count {
                maxDiff = max(maxDiff, abs(inPlaceNorm[index] - outOfPlaceNorm[index]))
            }
            #expect(maxDiff < 1e-6)
        }
    }

    @Test("SpeechSignalConditioner in-place respeita toggle desligado")
    func speechSignalConditionerInPlaceRespectsDisabledToggle() {
        let isolated = TestUserDefaults(prefix: "test-onda2-conditioner")
        defer { isolated.cleanup() }
        isolated.defaults.set(false, forKey: SpeechSignalConditioner.defaultsEnabledKey)

        let original: [Float] = [0.01, -0.02, 0.03, -0.04]
        var samples = original
        SpeechSignalConditioner.conditionAudioInPlaceIfEnabled(&samples, defaults: isolated.defaults)
        #expect(samples == original)
    }

    @Test("preparePlainAudioOffMainActor preserva original e entrega WAV/samples corretos acima de 8s")
    func preparePlainAudioInPlacePreservesOriginal() async throws {
        let original = (0..<(32 * 16_000)).map { Float(0.02) * sin(2 * .pi * 220 * Float($0) / 16_000) }
        let snapshotFirst = original[0]
        let artifact = try await AudioFileTranscriber.preparePlainAudioOffMainActor(
            samples: original,
            writeDiskBackedWAV: false
        )
        #expect(original[0] == snapshotFirst)
        #expect(artifact.tempWAV == nil)
        #expect(artifact.samples.count == original.count)
        let peak = artifact.samples.map(abs).max() ?? 0
        #expect(peak > 0.05)
    }

    @Test("FileTranscriptionCoordinator libera samples quando durationSeconds > 30 min e preserva previews")
    @MainActor
    func coordinatorReleasesOversizedSamplesAndPreservesMeetingPreviews() {
        let longDuration = FileTranscriptionCoordinator.maxPersistedAudioDurationSeconds + 1
        let shortDuration = FileTranscriptionCoordinator.maxPersistedAudioDurationSeconds
        let samples = [Float](repeating: 0.25, count: 32_000)

        let plainLong = FileTranscriptionResult(
            text: "longo",
            segments: nil,
            sourceFileName: "longo.wav",
            durationSeconds: longDuration,
            samples: samples
        )
        let releasedPlain = FileTranscriptionCoordinator.releaseSamplesIfOversized(plainLong, mode: .plain)
        #expect(releasedPlain.samples.isEmpty)
        #expect(releasedPlain.text == "longo")

        let plainBoundary = FileTranscriptionResult(
            text: "limite",
            segments: nil,
            sourceFileName: "limite.wav",
            durationSeconds: shortDuration,
            samples: samples
        )
        let keptPlain = FileTranscriptionCoordinator.releaseSamplesIfOversized(plainBoundary, mode: .plain)
        #expect(keptPlain.samples.count == samples.count)

        let seg = TranscribedSegment(speakerId: "Speaker 0", startTimeSeconds: 0, endTimeSeconds: 2, text: "oi")
        let meetingLong = FileTranscriptionResult(
            text: "[00:00] Speaker 0: oi",
            segments: [seg],
            sourceFileName: "reuniao.wav",
            durationSeconds: longDuration,
            samples: samples
        )
        let releasedMeeting = FileTranscriptionCoordinator.releaseSamplesIfOversized(meetingLong, mode: .meeting)
        #expect(releasedMeeting.samples.isEmpty)
        #expect(releasedMeeting.speakerPreviews["Speaker 0"]?.isEmpty == false)
    }

    // MARK: - MA-6: FileTranscriptionQueue prefetch cancel + AudioCapture resampler reset

    @Test("FileTranscriptionQueue cancela prefetchTask apenas quando o item cancelado é o prefetchItemID")
    @MainActor
    func queueCancelsPrefetchOnlyForMatchingItem() async throws {
        let queue = FileTranscriptionQueue()
        let firstStarted = Onda2AsyncGate()
        let firstRelease = Onda2AsyncGate()
        let prefetchStarted = Onda2AsyncGate()
        let cancelledURLs = URLRecorder()
        let startedURLs = URLRecorder()
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zspeak-onda2-queue-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        queue.isFFmpegAvailable = { true }
        queue.prefetchTranscoder = { url in
            startedURLs.append(url.lastPathComponent)
            if url.lastPathComponent == "b.opus" {
                await prefetchStarted.open()
                do {
                    try await Task.sleep(for: .seconds(10))
                } catch {
                    cancelledURLs.append(url.lastPathComponent)
                    return nil
                }
            }
            let out = tmpDir.appendingPathComponent("\(url.lastPathComponent).wav")
            try? Data([0x52, 0x49, 0x46, 0x46]).write(to: out)
            return out
        }
        queue.transcribeHandler = { request, _ in
            if request.url.lastPathComponent == "a.wav" {
                await firstStarted.open()
                await firstRelease.wait()
            }
            return .init(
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

        let ids = queue.enqueue(
            urls: [
                tmpDir.appendingPathComponent("a.wav"),
                tmpDir.appendingPathComponent("b.opus"),
                tmpDir.appendingPathComponent("c.opus"),
                tmpDir.appendingPathComponent("d.opus"),
            ],
            mode: .plain
        )
        await firstStarted.wait()
        await prefetchStarted.wait()
        #expect(queue.prefetchItemID == ids[1])

        // Cancelar um item pendente diferente NÃO deve cancelar o prefetch de b.opus.
        queue.cancel(itemID: ids[2])
        #expect(queue.prefetchItemID == ids[1])
        #expect(cancelledURLs.values.isEmpty)

        // Cancelar o item prefetched deve cancelar b.opus e reagendar prefetch para d.opus.
        queue.cancel(itemID: ids[1])
        try await waitUntil(timeout: .seconds(2), interval: .milliseconds(10)) {
            cancelledURLs.values.contains("b.opus") && startedURLs.values.contains("d.opus")
        }
        await firstRelease.open()
        try await waitUntil(timeout: .seconds(2), interval: .milliseconds(10)) {
            await MainActor.run { !queue.isRunning }
        }
        #expect(queue.prefetchItemID == nil)
        #expect(queue.item(id: ids[1])?.status == .cancelled)
        #expect(queue.item(id: ids[2])?.status == .cancelled)
        #expect(queue.item(id: ids[3])?.status == .done)
    }

    @Test("AudioCapture reseta streamResampler em erros/reinício fora do hot window, mas preserva no fast path")
    func audioCaptureResetsResamplerOutsideHotWindow() async throws {
        let factory = Onda2CaptureEngineFactory()
        let capture = AudioCapture(
            engineFactory: { factory.makeEngine() },
            systemDefaultUIDProvider: { "builtin" },
            idleCooldownProvider: { 0 }
        )

        // 1. warmUp com formato inválido reseta o resampler.
        factory.nextInputFormat = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)
        factory.nextFailStart = true
        await #expect(throws: (any Error).self) {
            try await capture.warmUp(deviceUID: nil)
        }
        let afterWarmUpFail = await capture.resamplerResetCount
        #expect(afterWarmUpFail >= 2)

        // 2. warmUp válido + promoção fast path NÃO reseta no start().
        factory.nextFailStart = false
        try await capture.warmUp(deviceUID: nil)
        let afterWarmUpOk = await capture.resamplerResetCount
        factory.latest.emit(samples: [0.1, 0.2, 0.3])
        try await capture.start(deviceUID: nil)
        #expect(await capture.resamplerResetCount == afterWarmUpOk)
        _ = await capture.stop()

        // 3. start() com erro em ambos os attempts (retry + catch) reseta o resampler.
        await capture.coolDown()
        let beforeColdFail = await capture.resamplerResetCount
        factory.alwaysFailStart = true
        await #expect(throws: (any Error).self) {
            try await capture.start(deviceUID: nil)
        }
        #expect(await capture.resamplerResetCount >= beforeColdFail + 3)
        factory.alwaysFailStart = false

        // 4. stop() quando engine não está rodando também reseta o resampler.
        let beforeStoppedStop = await capture.resamplerResetCount
        _ = await capture.stop()
        #expect(await capture.resamplerResetCount == beforeStoppedStop + 1)
    }

    // MARK: - MA-8: Hotpath sem alocação intermediária + flag language: .portuguese

    @Test("StreamingResampler.process(_:consuming:) mantém saída idêntica ao retorno em array")
    func streamingResamplerConsumingMatchesArray() throws {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
        let resamplerA = StreamingResampler()
        let resamplerB = StreamingResampler()

        var collectedA: [Float] = []
        var collectedB: [Float] = []
        for block in 0..<8 {
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
            buffer.frameLength = 512
            for frame in 0..<512 {
                let sampleIndex = block * 512 + frame
                buffer.floatChannelData![0][frame] = Float(sin(2 * .pi * 440 * Double(sampleIndex) / 48_000)) * 0.4
            }
            collectedA.append(contentsOf: try resamplerA.process(buffer))
            try resamplerB.process(buffer) { span in
                collectedB.append(contentsOf: span)
            }
        }
        #expect(collectedA == collectedB)
        #expect(resamplerA.resetCount == 0)
        resamplerA.reset()
        #expect(resamplerA.resetCount == 1)
    }

    @Test("LiveSampleEmitter.ingest/emit emite fora do lock em blocos exatos e múltiplos")
    func liveSampleEmitterIngestAndEmit() {
        let emitter = LiveSampleEmitter(chunkSampleCount: 4)
        let collected = Onda2ChunkCollector()
        emitter.reset { chunk in
            collected.append(chunk)
        }

        let part1: [Float] = [1, 2]
        let emission1 = part1.withUnsafeBufferPointer { emitter.ingest($0) }
        #expect(emission1 == nil)

        let part2: [Float] = [3, 4, 5, 6, 7, 8, 9]
        let emission2 = part2.withUnsafeBufferPointer { emitter.ingest($0) }
        #expect(emission2 != nil)
        if let emission2 {
            emitter.emit(emission2)
        }
        emitter.flush()

        #expect(collected.chunks == [[1, 2, 3, 4], [5, 6, 7, 8], [9]])
    }

    @Test("PreRollBuffer.append(UnsafeBufferPointer) lida com wrap e overflow acima da capacidade")
    func preRollUnsafeBufferAppend() {
        let buffer = PreRollBuffer(capacity: 4)
        let first: [Float] = [1, 2, 3]
        first.withUnsafeBufferPointer { buffer.append($0) }
        let wrap: [Float] = [4, 5]
        wrap.withUnsafeBufferPointer { buffer.append($0) }
        #expect(buffer.snapshot() == [2, 3, 4, 5])

        let overflow: [Float] = [10, 11, 12, 13, 14, 15]
        overflow.withUnsafeBufferPointer { buffer.append($0) }
        #expect(buffer.snapshot() == [12, 13, 14, 15])
    }

    @Test("Transcriber mantém language hint nil por padrão e habilita .portuguese via flag")
    func transcriberLanguageHintFlag() {
        let isolated = TestUserDefaults(prefix: "test-onda2-script-filter")
        defer { isolated.cleanup() }

        #expect(Transcriber.preferredLanguageHint(defaults: isolated.defaults) == nil)
        isolated.defaults.set(true, forKey: Transcriber.scriptFilterDefaultsKey)
        #expect(Transcriber.preferredLanguageHint(defaults: isolated.defaults) == .portuguese)
        isolated.defaults.set(false, forKey: Transcriber.scriptFilterDefaultsKey)
        #expect(Transcriber.preferredLanguageHint(defaults: isolated.defaults) == nil)
    }
}

// MARK: - Helpers locais de teste

private final class FakeDiarizerHarness: @unchecked Sendable {
    private let lock = NSLock()
    private let loadDelay: Duration?
    private let processDelay: Duration?
    private let progressSteps: [(Int, Int)]
    private let onLoadStarted: (@Sendable () async -> Void)?
    private let waitBeforeLoadFinishes: (@Sendable () async -> Void)?
    private var _failLoadsRemaining: Int
    private var _loadCount = 0
    private var _runnerSpeakers: [Int?] = []
    private var _progressCallbackInvocations = 0

    init(
        loadDelay: Duration? = nil,
        processDelay: Duration? = nil,
        failLoadsRemaining: Int = 0,
        progressSteps: [(Int, Int)] = [],
        onLoadStarted: (@Sendable () async -> Void)? = nil,
        waitBeforeLoadFinishes: (@Sendable () async -> Void)? = nil
    ) {
        self.loadDelay = loadDelay
        self.processDelay = processDelay
        self._failLoadsRemaining = failLoadsRemaining
        self.progressSteps = progressSteps
        self.onLoadStarted = onLoadStarted
        self.waitBeforeLoadFinishes = waitBeforeLoadFinishes
    }

    var loadCount: Int { lock.withLock { _loadCount } }
    var runnerSpeakers: [Int?] { lock.withLock { _runnerSpeakers } }
    var progressCallbackInvocations: Int { lock.withLock { _progressCallbackInvocations } }

    var backend: DiarizationManager.Backend {
        DiarizationManager.Backend(
            loadModels: { [self] _ in
                let shouldFail: Bool = lock.withLock {
                    _loadCount += 1
                    if _failLoadsRemaining > 0 {
                        _failLoadsRemaining -= 1
                        return true
                    }
                    return false
                }
                if let onLoadStarted {
                    await onLoadStarted()
                }
                if let loadDelay {
                    try await Task.sleep(for: loadDelay)
                }
                if let waitBeforeLoadFinishes {
                    await waitBeforeLoadFinishes()
                }
                if shouldFail {
                    throw NSError(domain: "FakeDiarizer", code: 1, userInfo: [NSLocalizedDescriptionKey: "falha simulada"])
                }
                return NSNumber(value: 1)
            },
            makeRunner: { [self] _, numSpeakers in
                lock.withLock { _runnerSpeakers.append(numSpeakers) }
                return DiarizationManager.Runner { [self] _, progressCallback in
                    for step in progressSteps {
                        progressCallback?(step.0, step.1)
                        lock.withLock { _progressCallbackInvocations += 1 }
                        if let processDelay {
                            try await Task.sleep(for: processDelay)
                        }
                    }
                    if progressSteps.isEmpty, let processDelay {
                        try await Task.sleep(for: processDelay)
                    }
                    return [SpeakerSegment(speakerId: "Speaker 0", startTimeSeconds: 0, endTimeSeconds: 1.5)]
                }
            }
        )
    }
}

private actor Onda2AsyncGate {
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

private final class URLRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    var values: [String] { lock.withLock { storage } }
    func append(_ value: String) { lock.withLock { storage.append(value) } }
}

private final class Onda2ChunkCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [[Float]] = []
    var chunks: [[Float]] { lock.withLock { storage } }
    func append(_ chunk: [Float]) { lock.withLock { storage.append(chunk) } }
}

private final class Onda2CaptureEngineFactory: @unchecked Sendable {
    private let lock = NSLock()
    private var engines: [Onda2CaptureEngine] = []
    var nextInputFormat: AVAudioFormat?
    var nextFailStart = false
    var alwaysFailStart = false
    var latest: Onda2CaptureEngine { lock.withLock { engines.last! } }

    func makeEngine() -> any AudioCaptureEngine {
        let shouldFail = lock.withLock { () -> Bool in
            if alwaysFailStart { return true }
            let val = nextFailStart
            nextFailStart = false
            return val
        }
        let format = lock.withLock { nextInputFormat }
        let engine = Onda2CaptureEngine(
            inputFormat: format ?? AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!,
            shouldFailStart: shouldFail
        )
        lock.withLock { engines.append(engine) }
        return engine
    }
}

private final class Onda2CaptureEngine: NSObject, AudioCaptureEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var tap: AVAudioNodeTapBlock?
    private let configuredFormat: AVAudioFormat
    private let shouldFailStart: Bool

    init(inputFormat: AVAudioFormat, shouldFailStart: Bool) {
        self.configuredFormat = inputFormat
        self.shouldFailStart = shouldFailStart
    }

    var isRunning: Bool { lock.withLock { running } }
    var inputFormat: AVAudioFormat { configuredFormat }
    var configurationChangeSource: AnyObject { self }
    func setVoiceProcessingEnabled(_ enabled: Bool) throws {}
    func installInputTap(_ block: @escaping AVAudioNodeTapBlock) { lock.withLock { tap = block } }
    func removeInputTap() { lock.withLock { tap = nil } }
    func prepare() {}
    func start() throws {
        if shouldFailStart {
            throw NSError(domain: "Onda2FakeEngine", code: -10868, userInfo: nil)
        }
        lock.withLock { running = true }
    }
    func stop() { lock.withLock { running = false } }

    func emit(samples: [Float]) {
        guard let callback = lock.withLock({ tap }) else { return }
        let buffer = AVAudioPCMBuffer(pcmFormat: configuredFormat, frameCapacity: AVAudioFrameCount(max(1, samples.count)))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for (index, sample) in samples.enumerated() {
            buffer.floatChannelData![0][index] = sample
        }
        callback(buffer, AVAudioTime(sampleTime: 0, atRate: configuredFormat.sampleRate))
    }
}
