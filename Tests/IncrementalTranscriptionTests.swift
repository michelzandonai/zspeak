import CoreML
import Foundation
import Testing
@testable import zspeak

@Suite("IncrementalTranscription")
struct IncrementalTranscriptionTests {

    private static func makeSpeechWave(count: Int, phaseOffset: Int = 0) -> [Float] {
        (0..<count).map { index in
            let sampleIndex = index + phaseOffset
            return 0.25 * sin(2 * .pi * 240 * Float(sampleIndex) / 16_000)
                + 0.05 * cos(2 * .pi * 510 * Float(sampleIndex) / 16_000)
        }
    }

    // MARK: - Compute Units do Encoder

    @Test("macOS usa .all por padrão e aceita override via UserDefaults")
    func encoderComputeUnitsDefaultAndOverrides() {
        let isolated = TestUserDefaults(prefix: "encoder-units")
        defer { isolated.cleanup() }
        let defaults = isolated.defaults

        #expect(Transcriber.preferredEncoderComputeUnits == .all)
        #expect(Transcriber.resolvedEncoderComputeUnits(defaults: defaults) == .all)

        defaults.set("ane", forKey: Transcriber.encoderComputeUnitsDefaultsKey)
        #expect(Transcriber.resolvedEncoderComputeUnits(defaults: defaults) == .cpuAndNeuralEngine)

        defaults.set("GPU", forKey: Transcriber.encoderComputeUnitsDefaultsKey)
        #expect(Transcriber.resolvedEncoderComputeUnits(defaults: defaults) == .cpuAndGPU)

        defaults.set(" auto ", forKey: Transcriber.encoderComputeUnitsDefaultsKey)
        #expect(Transcriber.resolvedEncoderComputeUnits(defaults: defaults) == .all)

        defaults.set("invalido", forKey: Transcriber.encoderComputeUnitsDefaultsKey)
        #expect(Transcriber.resolvedEncoderComputeUnits(defaults: defaults) == .all)
    }

    // MARK: - Fingerprint de alinhamento de amostras

    @Test("LiveCommittedPrefix valida alinhamento bit a bit no início e na fronteira")
    func committedPrefixFingerprintValidation() {
        let audio = Self.makeSpeechWave(count: 200_000)
        let cut = 140_000
        let fpLen = LiveCommittedPrefix.fingerprintLength
        let prefix = LiveCommittedPrefix(
            text: "bloco confirmado",
            committedSampleCount: cut,
            startFingerprint: audio[0..<fpLen].map(\.bitPattern),
            endFingerprint: audio[(cut - fpLen)..<cut].map(\.bitPattern)
        )

        #expect(prefix.matchesPrefix(of: audio))

        var alteredStart = audio
        alteredStart[0] += 0.0001
        #expect(!prefix.matchesPrefix(of: alteredStart))

        var alteredBoundary = audio
        alteredBoundary[cut - 1] += 0.0001
        #expect(!prefix.matchesPrefix(of: alteredBoundary))

        let shorterAudio = Array(audio.prefix(cut - 1))
        #expect(!prefix.matchesPrefix(of: shorterAudio))
    }

    // MARK: - CumulativeLiveTranscriptionSession incremental

    @Test("Sessão com transcribeCommit devolve prefixo alinhado após estourar janela de 12 s")
    func sessionReturnsAlignedCommittedPrefixAfterWindowOverflow() async throws {
        let audio = Self.makeSpeechWave(count: 15 * 16_000)
        let commitCalls = IncrementalCallCounter()
        let previewCalls = IncrementalCallCounter()
        let session = CumulativeLiveTranscriptionSession(
            transcribePreview: { _ in
                await previewCalls.increment()
                return "previa da cauda"
            },
            transcribeCommit: { _ in
                await commitCalls.increment()
                return "primeiro bloco finalizado"
            },
            onUpdate: { _ in }
        )

        await session.append(audio)
        try await waitUntil(timeout: .seconds(2), interval: .milliseconds(10)) {
            await commitCalls.value >= 1
        }

        let prefix = await session.cancelImmediatelyReturningCommittedPrefix()
        let resolved = try #require(prefix)
        #expect(resolved.text == "primeiro bloco finalizado")
        #expect(resolved.committedSampleCount >= 8 * 16_000)
        #expect(resolved.committedSampleCount <= 12 * 16_000)
        #expect(resolved.matchesPrefix(of: audio))
    }

    @Test("Sessão legada sem transcribeCommit nunca devolve prefixo incremental")
    func legacySessionWithoutFinalCommitReturnsNilPrefix() async throws {
        let audio = Self.makeSpeechWave(count: 14 * 16_000)
        let calls = IncrementalCallCounter()
        let session = CumulativeLiveTranscriptionSession(
            transcribePreview: { _ in
                await calls.increment()
                return "apenas previa"
            },
            onUpdate: { _ in }
        )

        await session.append(audio)
        try await waitUntil(timeout: .seconds(2), interval: .milliseconds(10)) {
            await calls.value >= 2
        }

        let prefix = await session.cancelImmediatelyReturningCommittedPrefix()
        #expect(prefix == nil)
    }

    @Test("Commit final já em voo conclui ao encerrar em vez de ser descartado")
    func inFlightFinalCommitIsPreservedOnStop() async throws {
        let audio = Self.makeSpeechWave(count: 13 * 16_000)
        let gate = BlockingCommitGate()
        let session = CumulativeLiveTranscriptionSession(
            transcribePreview: { _ in "previa" },
            transcribeCommit: { _ in
                await gate.run(returning: "bloco concluido no stop")
            },
            onUpdate: { _ in }
        )

        await session.append(audio)
        try await waitUntil(timeout: .seconds(2), interval: .milliseconds(5)) {
            await gate.isRunning
        }

        let stopTask = Task {
            await session.cancelImmediatelyReturningCommittedPrefix()
        }
        try await Task.sleep(for: .milliseconds(25))
        await gate.release()

        let prefix = try #require(await stopTask.value)
        #expect(prefix.text == "bloco concluido no stop")
        #expect(prefix.matchesPrefix(of: audio))
    }

    @Test("Falha em um commit invalida o prefixo incremental para garantir fallback completo")
    func commitErrorInvalidatesIncrementalPrefix() async throws {
        let audio = Self.makeSpeechWave(count: 26 * 16_000)
        let attempts = IncrementalCallCounter()
        let session = CumulativeLiveTranscriptionSession(
            transcribePreview: { _ in "previa" },
            transcribeCommit: { _ in
                let count = await attempts.increment()
                if count == 1 {
                    throw NSError(domain: "IncrementalTest", code: 1)
                }
                return "segundo bloco"
            },
            onUpdate: { _ in }
        )

        await session.append(audio)
        try await waitUntil(timeout: .seconds(2), interval: .milliseconds(10)) {
            await attempts.value >= 2
        }

        let prefix = await session.cancelImmediatelyReturningCommittedPrefix()
        #expect(prefix == nil)
    }

    // MARK: - RecordingController ponta a ponta com blocos incrementais

    @Test("Gravação longa reaproveita prefixo confirmado e transcreve somente a cauda no stop")
    @MainActor
    func longRecordingTranscribesOnlyTailAndPersistsFullAudio() async throws {
        let isolated = TestUserDefaults(prefix: "recording-incremental-tail")
        defer { isolated.cleanup() }
        let defaults = isolated.defaults

        let fullAudio = Self.makeSpeechWave(count: 15 * 16_000)
        let capture = StreamingFakeAudioCapture(fullSamples: fullAudio)
        let transcriber = IncrementalSpyTranscriber(
            commitText: "bloco ja confirmado",
            tailText: "cauda final"
        )
        let inserter = IncrementalTextInserterSpy()
        let micManager = MicrophoneManager(
            skipBundlePermissionCheck: true,
            defaults: defaults,
            observeSystemEvents: false
        )
        micManager.authorizationStatusProvider = { .authorized }
        micManager.permissionState = .authorized

        var persistedSamplesCount: Int?
        var persistedText: String?

        let controller = RecordingController(
            audioCapture: capture,
            transcriber: transcriber,
            textInserter: inserter,
            microphoneManager: micManager,
            userDefaults: defaults
        )
        controller.isModelReady = true
        controller.accessibilityGranted = true
        controller.shouldRunLivePreview = { true }
        controller.applyVocabularyReplacements = { $0.replacingOccurrences(of: "cauda final", with: "cauda final ajustada") }
        controller.persistTranscription = { text, _, _, _, samples in
            persistedText = text
            persistedSamplesCount = samples?.count
            return UUID()
        }

        controller.startRecordingIfIdle()
        try await waitUntilOnMain(timeout: .seconds(2), interval: .milliseconds(5)) {
            controller.state == .recording
        }
        try await waitUntil(timeout: .seconds(2), interval: .milliseconds(10)) {
            await transcriber.commitCallCount >= 1
        }

        controller.stopRecordingIfActive()
        try await waitUntilOnMain(timeout: .seconds(2), interval: .milliseconds(5)) {
            controller.state == .idle
        }

        #expect(inserter.insertedTexts == ["bloco ja confirmado cauda final ajustada"])
        #expect(persistedText == "bloco ja confirmado cauda final ajustada")
        #expect(persistedSamplesCount == fullAudio.count)

        let finalSampleCount = try #require(await transcriber.lastFinalSampleCount)
        // A transcrição final recebeu somente a cauda (<= 7 s + padding), muito menor que os 15 s totais.
        #expect(finalSampleCount < 10 * 16_000, "esperava só a cauda, mas transcreveu \(finalSampleCount) samples")
    }

    @Test("Cauda silenciosa após bloco confirmado entrega prefixo sem nova chamada ASR")
    @MainActor
    func silentTailAfterCommittedBlockSkipsFinalASR() async throws {
        let isolated = TestUserDefaults(prefix: "recording-incremental-silent-tail")
        defer { isolated.cleanup() }
        let defaults = isolated.defaults

        // 12,5 s de fala + 2,5 s de silêncio puro na cauda
        let speech = Self.makeSpeechWave(count: 12 * 16_000 + 8_000)
        let silence = [Float](repeating: 0, count: 40_000)
        let fullAudio = speech + silence
        let capture = StreamingFakeAudioCapture(fullSamples: fullAudio)
        let inserter = IncrementalTextInserterSpy()
        let micManager = MicrophoneManager(
            skipBundlePermissionCheck: true,
            defaults: defaults,
            observeSystemEvents: false
        )
        micManager.authorizationStatusProvider = { .authorized }
        micManager.permissionState = .authorized

        let exactPrefix = LiveCommittedPrefix(
            text: "fala completa ja confirmada",
            committedSampleCount: speech.count,
            startFingerprint: fullAudio[0..<LiveCommittedPrefix.fingerprintLength].map(\.bitPattern),
            endFingerprint: fullAudio[(speech.count - LiveCommittedPrefix.fingerprintLength)..<speech.count].map(\.bitPattern)
        )
        let fixedTranscriber = FixedPrefixSpyTranscriber(prefix: exactPrefix, finalText: "nao deveria rodar")

        let controller = RecordingController(
            audioCapture: capture,
            transcriber: fixedTranscriber,
            textInserter: inserter,
            microphoneManager: micManager,
            userDefaults: defaults
        )
        controller.isModelReady = true
        controller.accessibilityGranted = true
        controller.shouldRunLivePreview = { true }
        controller.trimSpeechForASR = { samples in
            let maxAbs = samples.map(abs).max() ?? 0
            if maxAbs < 0.01 {
                return SpeechTrimResult(
                    samples: [],
                    originalSampleCount: samples.count,
                    startSampleIndex: 0,
                    endSampleIndex: 0
                )
            }
            return SpeechTrimResult(
                samples: samples,
                originalSampleCount: samples.count,
                startSampleIndex: 0,
                endSampleIndex: samples.count
            )
        }

        controller.startRecordingIfIdle()
        try await waitUntilOnMain(timeout: .seconds(2), interval: .milliseconds(5)) {
            controller.state == .recording
        }
        try await waitUntil(timeout: .seconds(2), interval: .milliseconds(5)) {
            await fixedTranscriber.sessionStarted
        }

        controller.stopRecordingIfActive()
        try await waitUntilOnMain(timeout: .seconds(2), interval: .milliseconds(5)) {
            controller.state == .idle
        }

        #expect(inserter.insertedTexts == ["fala completa ja confirmada"])
        #expect(await fixedTranscriber.finalTranscribeCalls == 0)
    }

    @Test("Bloco inicial só de ruído/silêncio pula ASR via prepareCommitSamples e mantém fala da cauda")
    @MainActor
    func silentCommittedBlockSkipsCommitASRAndTranscribesSpokenTail() async throws {
        let isolated = TestUserDefaults(prefix: "recording-incremental-silent-commit")
        defer { isolated.cleanup() }
        let defaults = isolated.defaults

        let silencePrefix = [Float](repeating: 0.002, count: 12 * 16_000)
        let spokenTail = Self.makeSpeechWave(count: 3 * 16_000)
        let fullAudio = silencePrefix + spokenTail
        let capture = StreamingFakeAudioCapture(fullSamples: fullAudio)
        let transcriber = IncrementalSpyTranscriber(
            commitText: "nao deveria transcrever ruido",
            tailText: "somente a fala real"
        )
        let inserter = IncrementalTextInserterSpy()
        let micManager = MicrophoneManager(
            skipBundlePermissionCheck: true,
            defaults: defaults,
            observeSystemEvents: false
        )
        micManager.authorizationStatusProvider = { .authorized }
        micManager.permissionState = .authorized

        let trimInvocations = IncrementalCallCounter()
        let controller = RecordingController(
            audioCapture: capture,
            transcriber: transcriber,
            textInserter: inserter,
            microphoneManager: micManager,
            userDefaults: defaults
        )
        controller.isModelReady = true
        controller.accessibilityGranted = true
        controller.shouldRunLivePreview = { true }
        controller.trimSpeechForASR = { samples in
            await trimInvocations.increment()
            // Rejeita blocos com apenas ruído baixo (< 0.05), preservando fala real.
            let peak = samples.map(abs).max() ?? 0
            guard peak >= 0.05 else {
                return SpeechTrimResult(
                    samples: [],
                    originalSampleCount: samples.count,
                    startSampleIndex: 0,
                    endSampleIndex: 0
                )
            }
            return SpeechTrimResult(
                samples: samples,
                originalSampleCount: samples.count,
                startSampleIndex: 0,
                endSampleIndex: samples.count
            )
        }

        controller.startRecordingIfIdle()
        try await waitUntilOnMain(timeout: .seconds(2), interval: .milliseconds(5)) {
            controller.state == .recording
        }
        try await waitUntil(timeout: .seconds(2), interval: .milliseconds(10)) {
            await trimInvocations.value >= 1
        }

        controller.stopRecordingIfActive()
        try await waitUntilOnMain(timeout: .seconds(2), interval: .milliseconds(5)) {
            controller.state == .idle
        }

        #expect(await transcriber.commitCallCount == 0)
        #expect(inserter.insertedTexts == ["somente a fala real"])
        let finalSamples = try #require(await transcriber.lastFinalSampleCount)
        #expect(finalSamples < 10 * 16_000)
    }

    @Test("Retry em segundo candidato de microfone desativa reaproveitamento incremental")
    @MainActor
    func candidateRetryDisablesIncrementalReuse() async throws {
        let isolated = TestUserDefaults(prefix: "recording-incremental-retry")
        defer { isolated.cleanup() }
        let defaults = isolated.defaults

        let fullAudio = Self.makeSpeechWave(count: 15 * 16_000)
        let capture = FailFirstCandidateAudioCapture(fullSamples: fullAudio)
        let prefix = LiveCommittedPrefix(
            text: "prefixo de tentativa anterior",
            committedSampleCount: 10 * 16_000,
            startFingerprint: fullAudio[0..<LiveCommittedPrefix.fingerprintLength].map(\.bitPattern),
            endFingerprint: fullAudio[(10 * 16_000 - LiveCommittedPrefix.fingerprintLength)..<(10 * 16_000)].map(\.bitPattern)
        )
        let transcriber = FixedPrefixSpyTranscriber(prefix: prefix, finalText: "batch apos retry")
        let inserter = IncrementalTextInserterSpy()
        let micManager = MicrophoneManager(
            skipBundlePermissionCheck: true,
            defaults: defaults,
            observeSystemEvents: false
        )
        micManager.useSystemDefault = false
        micManager.connectedDevicesProvider = {
            [
                MicrophoneInfo(id: "mic-falho", name: "Mic 1", isConnected: true),
                MicrophoneInfo(id: "mic-ok", name: "Mic 2", isConnected: true),
            ]
        }
        micManager.systemDefaultUIDProvider = { "mic-ok" }
        micManager.refreshDevices()
        micManager.authorizationStatusProvider = { .authorized }
        micManager.permissionState = .authorized

        let controller = RecordingController(
            audioCapture: capture,
            transcriber: transcriber,
            textInserter: inserter,
            microphoneManager: micManager,
            userDefaults: defaults
        )
        controller.isModelReady = true
        controller.accessibilityGranted = true
        controller.shouldRunLivePreview = { true }

        controller.startRecordingIfIdle()
        try await waitUntilOnMain(timeout: .seconds(2), interval: .milliseconds(5)) {
            controller.state == .recording
        }
        try await waitUntil(timeout: .seconds(2), interval: .milliseconds(5)) {
            await transcriber.sessionStarted
        }

        controller.stopRecordingIfActive()
        try await waitUntilOnMain(timeout: .seconds(2), interval: .milliseconds(5)) {
            controller.state == .idle
        }

        #expect(inserter.insertedTexts == ["batch apos retry"])
        #expect(await transcriber.finalTranscribeCalls == 1)
        let received = try #require(await transcriber.lastFinalSampleCount)
        #expect(received >= fullAudio.count)
    }

    @Test("Divergência de fingerprint cai com segurança para transcrição completa")
    @MainActor
    func fingerprintMismatchFallsBackToFullBatchTranscription() async throws {
        let isolated = TestUserDefaults(prefix: "recording-incremental-mismatch")
        defer { isolated.cleanup() }
        let defaults = isolated.defaults

        let fullAudio = Self.makeSpeechWave(count: 15 * 16_000)
        let differentAudio = Self.makeSpeechWave(count: 15 * 16_000, phaseOffset: 500)
        let capture = StreamingFakeAudioCapture(fullSamples: fullAudio)
        let badPrefix = LiveCommittedPrefix(
            text: "prefixo desalinhado",
            committedSampleCount: 10 * 16_000,
            startFingerprint: differentAudio[0..<LiveCommittedPrefix.fingerprintLength].map(\.bitPattern),
            endFingerprint: differentAudio[(10 * 16_000 - LiveCommittedPrefix.fingerprintLength)..<(10 * 16_000)].map(\.bitPattern)
        )
        let transcriber = FixedPrefixSpyTranscriber(prefix: badPrefix, finalText: "batch completo seguro")
        let inserter = IncrementalTextInserterSpy()
        let micManager = MicrophoneManager(
            skipBundlePermissionCheck: true,
            defaults: defaults,
            observeSystemEvents: false
        )
        micManager.authorizationStatusProvider = { .authorized }
        micManager.permissionState = .authorized

        let controller = RecordingController(
            audioCapture: capture,
            transcriber: transcriber,
            textInserter: inserter,
            microphoneManager: micManager,
            userDefaults: defaults
        )
        controller.isModelReady = true
        controller.accessibilityGranted = true
        controller.shouldRunLivePreview = { true }

        controller.startRecordingIfIdle()
        try await waitUntilOnMain(timeout: .seconds(2), interval: .milliseconds(5)) {
            controller.state == .recording
        }
        try await waitUntil(timeout: .seconds(2), interval: .milliseconds(5)) {
            await transcriber.sessionStarted
        }

        controller.stopRecordingIfActive()
        try await waitUntilOnMain(timeout: .seconds(2), interval: .milliseconds(5)) {
            controller.state == .idle
        }

        #expect(inserter.insertedTexts == ["batch completo seguro"])
        #expect(await transcriber.finalTranscribeCalls == 1)
        let received = try #require(await transcriber.lastFinalSampleCount)
        #expect(received >= fullAudio.count)
    }
}

// MARK: - Helpers de teste

private actor IncrementalCallCounter {
    private(set) var value = 0
    @discardableResult
    func increment() -> Int {
        value += 1
        return value
    }
}

private actor BlockingCommitGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var isRunning = false

    func run(returning text: String) async -> String {
        isRunning = true
        await withCheckedContinuation { continuation = $0 }
        isRunning = false
        return text
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

private actor StreamingFakeAudioCapture: AudioCapturing {
    let fullSamples: [Float]

    init(fullSamples: [Float]) {
        self.fullSamples = fullSamples
    }

    nonisolated func currentAudioLevel() -> Float { 0 }
    nonisolated func isInputClipping() -> Bool { false }

    func start(
        deviceUID: String?,
        onFirstSample: (@Sendable () -> Void)?,
        onSamples: (@Sendable ([Float]) -> Void)?
    ) async throws {
        onFirstSample?()
        if let onSamples {
            let chunkSize = 16_000
            for offset in stride(from: 0, to: fullSamples.count, by: chunkSize) {
                let end = min(offset + chunkSize, fullSamples.count)
                onSamples(Array(fullSamples[offset..<end]))
            }
        }
    }

    func stop() async -> [Float] { fullSamples }
    func warmUp(deviceUID: String?) async throws {}
    func coolDown() async {}
}

private actor FailFirstCandidateAudioCapture: AudioCapturing {
    let fullSamples: [Float]
    private var attempts = 0

    init(fullSamples: [Float]) {
        self.fullSamples = fullSamples
    }

    nonisolated func currentAudioLevel() -> Float { 0 }
    nonisolated func isInputClipping() -> Bool { false }

    func start(
        deviceUID: String?,
        onFirstSample: (@Sendable () -> Void)?,
        onSamples: (@Sendable ([Float]) -> Void)?
    ) async throws {
        attempts += 1
        if attempts == 1 {
            throw AudioCaptureError.invalidFormat
        }
        onFirstSample?()
        onSamples?(fullSamples)
    }

    func stop() async -> [Float] { fullSamples }
    func warmUp(deviceUID: String?) async throws {}
    func coolDown() async {}
}

private actor IncrementalSpyTranscriber: Transcribing {
    let commitText: String
    let tailText: String
    private(set) var commitCallCount = 0
    private(set) var lastFinalSampleCount: Int?

    init(commitText: String, tailText: String) {
        self.commitText = commitText
        self.tailText = tailText
    }

    func initialize() async throws {}

    func transcribe(_ samples: [Float]) async throws -> String {
        lastFinalSampleCount = samples.count
        return tailText
    }

    func startLiveTranscription(
        onUpdate: @escaping @Sendable (LiveTranscriptionUpdate) -> Void
    ) async throws -> any LiveTranscriptionSession {
        try await startLiveTranscription(vocabularyScope: .global, prepareCommitSamples: nil, onUpdate: onUpdate)
    }

    func startLiveTranscription(
        vocabularyScope: VocabularyEntryContext,
        prepareCommitSamples: (@Sendable ([Float]) async -> [Float]?)?,
        onUpdate: @escaping @Sendable (LiveTranscriptionUpdate) -> Void
    ) async throws -> any LiveTranscriptionSession {
        _ = vocabularyScope
        return CumulativeLiveTranscriptionSession(
            transcribePreview: { _ in "previa" },
            transcribeCommit: { [weak self] rawSamples in
                guard let self else { return "" }
                if let prepareCommitSamples, await prepareCommitSamples(rawSamples) == nil {
                    return ""
                }
                return await self.recordCommit()
            },
            onUpdate: onUpdate
        )
    }

    private func recordCommit() -> String {
        commitCallCount += 1
        return commitText
    }
}

private actor FixedPrefixLiveSession: LiveTranscriptionSession {
    let prefix: LiveCommittedPrefix?
    init(prefix: LiveCommittedPrefix?) { self.prefix = prefix }
    func append(_ samples: [Float]) async {}
    func finish() async throws -> String { prefix?.text ?? "" }
    func cancel() async {}
    func cancelImmediately() async {}
    func cancelImmediatelyReturningCommittedPrefix() async -> LiveCommittedPrefix? { prefix }
}

private actor FixedPrefixSpyTranscriber: Transcribing {
    let prefix: LiveCommittedPrefix?
    let finalText: String
    private(set) var sessionStarted = false
    private(set) var finalTranscribeCalls = 0
    private(set) var lastFinalSampleCount: Int?

    init(prefix: LiveCommittedPrefix?, finalText: String) {
        self.prefix = prefix
        self.finalText = finalText
    }

    func initialize() async throws {}

    func transcribe(_ samples: [Float]) async throws -> String {
        finalTranscribeCalls += 1
        lastFinalSampleCount = samples.count
        return finalText
    }

    func startLiveTranscription(
        onUpdate: @escaping @Sendable (LiveTranscriptionUpdate) -> Void
    ) async throws -> any LiveTranscriptionSession {
        sessionStarted = true
        return FixedPrefixLiveSession(prefix: prefix)
    }
}

@MainActor
private final class IncrementalTextInserterSpy: TextInserting {
    var insertedTexts: [String] = []
    func insert(_ text: String) async -> Bool {
        insertedTexts.append(text)
        return true
    }
    func copyToClipboard(_ text: String) {}
    func replaceLastPaste(_ newText: String) async -> Bool { true }
}
