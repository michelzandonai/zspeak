import AppKit
import ApplicationServices
import AVFoundation
import Foundation
import os
import Testing
@testable import zspeak

@Suite("Performance e Main Thread (v1.0.115)")
struct PerformanceAndMainThreadTests {

    @Test("Default de cool-down é 0s para não-Bluetooth e Bluetooth nunca mantém hot-window")
    func nonBluetoothDefaultsToZeroWhileBluetoothStaysCold() async throws {
        let isolated = TestUserDefaults(prefix: "perf-bt-default")
        defer { isolated.cleanup() }
        let defaults = isolated.defaults

        #expect(AudioCapture.idleCooldownSeconds(defaults: defaults) == 0)
        #expect(AudioCapture.defaultNonBluetoothIdleCooldownSeconds == 0)
        #expect(MicrophonePage.defaultIdleCooldownSeconds == 0)

        defaults.set(60.0, forKey: AudioCapture.hotWindowIdleCooldownSecondsKey)
        #expect(AudioCapture.idleCooldownSeconds(defaults: defaults) == 60)

        let factory = PerfTestEngineFactory()
        let route = OSAllocatedUnfairLock(initialState: "airpods-pro")
        let capture = AudioCapture(
            engineFactory: { factory.makeEngine() },
            systemDefaultUIDProvider: { route.withLock { $0 } },
            isBluetoothTransportProvider: { $0 == "airpods-pro" },
            idleCooldownProvider: { AudioCapture.defaultNonBluetoothIdleCooldownSeconds }
        )

        // Em Bluetooth, warmUp continua no-op.
        try await capture.warmUp(deviceUID: nil)
        #expect(await capture.isHot == false)
        #expect(factory.startCount == 0)

        // Após stop() em Bluetooth, hot-window é desmontado imediatamente (proteção A2DP).
        try await capture.start(deviceUID: nil)
        factory.latest.emit(samples: [0.25, 0.5])
        try await waitUntil { await capture.firstSampleTimestamp != nil }
        _ = await capture.stop()
        #expect(await capture.isHot == false)
        #expect(factory.latest.isRunning == false)

        // Em microfone embutido com default 0s, warmUp e stop mantêm hot-window ativo.
        route.withLock { $0 = "builtin-mic" }
        try await capture.warmUp(deviceUID: nil)
        #expect(await capture.isHot == true)
        factory.latest.emit(samples: [0.1, 0.2])
        try await capture.start(deviceUID: nil)
        _ = await capture.stop()
        #expect(await capture.isHot == true)
        await capture.coolDown()
    }

    @Test("savePriorityOrder não dispara UserDefaults.didChangeNotification quando ordem não mudou")
    @MainActor
    func savePriorityOrderSkipsUnchangedWrite() {
        let isolated = TestUserDefaults(prefix: "perf-mic-order")
        defer { isolated.cleanup() }
        let defaults = isolated.defaults
        defaults.set(["builtin-mic", "usb-mic"], forKey: "microphonePriorityOrder")

        let manager = MicrophoneManager(
            skipBundlePermissionCheck: true,
            defaults: defaults,
            observeSystemEvents: false
        )
        manager.connectedDevicesProvider = {
            [
                MicrophoneInfo(id: "builtin-mic", name: "Built-in", isConnected: true),
                MicrophoneInfo(id: "usb-mic", name: "USB", isConnected: true),
            ]
        }
        manager.refreshDevices()

        let changeNotifications = OSAllocatedUnfairLock(initialState: 0)
        let token = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: defaults,
            queue: .main
        ) { _ in
            changeNotifications.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(token) }

        manager.refreshDevices()
        #expect(changeNotifications.withLock { $0 } == 0)
    }

    @Test("canStartWithSystemDefaultWithoutRefresh pula descoberta de devices no start padrão")
    @MainActor
    func startRecordingSkipsDeviceDiscoveryWhenDefaultUnblocked() async throws {
        let isolated = TestUserDefaults(prefix: "perf-skip-refresh")
        defer { isolated.cleanup() }
        let defaults = isolated.defaults

        let manager = MicrophoneManager(
            skipBundlePermissionCheck: true,
            defaults: defaults,
            observeSystemEvents: false
        )
        manager.authorizationStatusProvider = { .authorized }
        manager.permissionState = .authorized
        manager.useSystemDefault = true
        manager.systemDefaultUIDProvider = { "builtin-mic" }
        #expect(manager.canStartWithSystemDefaultWithoutRefresh() == true)

        manager.setBlocked("builtin-mic", blocked: true)
        #expect(manager.canStartWithSystemDefaultWithoutRefresh() == false)
        manager.setBlocked("builtin-mic", blocked: false)

        manager.useSystemDefault = false
        #expect(manager.canStartWithSystemDefaultWithoutRefresh() == false)
        manager.useSystemDefault = true

        var discoverCalls = 0
        manager.connectedDevicesProvider = {
            discoverCalls += 1
            return [MicrophoneInfo(id: "builtin-mic", name: "Built-in", isConnected: true)]
        }

        let controller = RecordingController(
            audioCapture: PerfImmediateAudioCapture(),
            transcriber: PerfStubTranscriber(),
            textInserter: PerfStubTextInserter(),
            microphoneManager: manager,
            userDefaults: defaults
        )
        controller.isModelReady = true
        controller.accessibilityGranted = true
        controller.shouldRunLivePreview = { false }

        controller.startRecordingIfIdle()
        try await waitUntilOnMain(timeout: .seconds(5), interval: .milliseconds(5)) {
            controller.state == .recording
        }
        #expect(discoverCalls == 0)

        controller.cancelRecording()
        try await waitUntilOnMain(timeout: .seconds(5), interval: .milliseconds(5)) {
            controller.state == .idle
        }
    }

    @Test("Fallback pós-falha do default executa refreshDevicesAsync e tenta próximo candidato")
    @MainActor
    func fallbackAfterDefaultStartFailureRefreshesDevices() async throws {
        let isolated = TestUserDefaults(prefix: "perf-fallback-refresh")
        defer { isolated.cleanup() }
        let defaults = isolated.defaults

        let manager = MicrophoneManager(
            skipBundlePermissionCheck: true,
            defaults: defaults,
            observeSystemEvents: false
        )
        manager.authorizationStatusProvider = { .authorized }
        manager.permissionState = .authorized
        manager.useSystemDefault = true
        let defaultUID = OSAllocatedUnfairLock<String?>(initialState: "dead-default")
        manager.systemDefaultUIDProvider = { defaultUID.withLock { $0 } }
        #expect(manager.canStartWithSystemDefaultWithoutRefresh() == true)

        let discoverCalls = OSAllocatedUnfairLock(initialState: 0)
        manager.connectedDevicesProvider = {
            discoverCalls.withLock { $0 += 1 }
            // Após a falha do default inicial, simula que o default virou bloqueado
            // e há um microfone alternativo conectado e permitido.
            defaultUID.withLock { $0 = "dead-default" }
            manager.setBlocked("dead-default", blocked: true)
            return [
                MicrophoneInfo(id: "dead-default", name: "Morto", isConnected: true),
                MicrophoneInfo(id: "usb-backup", name: "USB Backup", isConnected: true),
            ]
        }

        let audioCapture = PerfFailDefaultThenSucceedBackupCapture()
        let controller = RecordingController(
            audioCapture: audioCapture,
            transcriber: PerfStubTranscriber(),
            textInserter: PerfStubTextInserter(),
            microphoneManager: manager,
            userDefaults: defaults
        )
        controller.isModelReady = true
        controller.accessibilityGranted = true
        controller.shouldRunLivePreview = { false }

        controller.startRecordingIfIdle()
        try await waitUntilOnMain(timeout: .seconds(5), interval: .milliseconds(5)) {
            controller.state == .recording
        }

        #expect(discoverCalls.withLock { $0 } == 1)
        #expect(await audioCapture.startedUIDs == [nil, "usb-backup"])

        controller.cancelRecording()
        try await waitUntilOnMain(timeout: .seconds(5), interval: .milliseconds(5)) {
            controller.state == .idle
        }
    }

    @Test("TextInserter.captureRecordingTarget executa consulta AX fora da Main Thread")
    @MainActor
    func captureRecordingTargetRunsAXOffMainThread() async throws {
        let previousAppBackup = TextInserter.previousApp
        defer {
            TextInserter.setRecordingTargetResolverForTests(nil)
            TextInserter.resetLastPaste()
            TextInserter.previousApp = previousAppBackup
        }

        let gate = DispatchSemaphore(value: 0)
        let enteredResolver = OSAllocatedUnfairLock(initialState: false)
        let ranOnMainThread = OSAllocatedUnfairLock(initialState: true)
        let resolverCalls = OSAllocatedUnfairLock(initialState: 0)

        // Simula um app externo usando um PID distinto (sem depender de frontmostApplication).
        let fakeExternalPID: pid_t = ProcessInfo.processInfo.processIdentifier + 10_000

        TextInserter.setRecordingTargetResolverForTests { _ in
            enteredResolver.withLock { $0 = true }
            ranOnMainThread.withLock { $0 = Thread.isMainThread }
            resolverCalls.withLock { $0 += 1 }
            _ = gate.wait(timeout: .now() + .seconds(2))
            return (element: AXUIElementCreateSystemWide(), location: 7)
        }

        let started = ContinuousClock.now
        TextInserter.captureRecordingTarget(targetPIDOverride: fakeExternalPID)
        let callDuration = ContinuousClock.now - started

        // Não deve bloquear a Main Thread esperando o semáforo do resolver AX.
        #expect(callDuration < .milliseconds(100))

        try await waitUntil(timeout: .seconds(2), interval: .milliseconds(5)) {
            enteredResolver.withLock { $0 }
        }
        gate.signal()
        await TextInserter.awaitPendingRecordingTargetCapture()

        #expect(resolverCalls.withLock { $0 } == 1)
        #expect(ranOnMainThread.withLock { $0 } == false)
    }

    @Test("CloudSyncManager calcula digests SHA-256 e grava manifesto com fsync fora da Main Thread")
    @MainActor
    func cloudSyncDigestsAndManifestWriteRunOffMainThread() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zspeak-perf-cloud-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let isolated = TestUserDefaults(prefix: "perf-cloud-bg")
        defer { isolated.cleanup() }
        let defaults = isolated.defaults

        let accountStore = MacCloudAccountStore(
            userDefaults: defaults,
            tokenStorage: InMemoryMacCloudTokenStorage()
        )
        let profile = MacCloudUserProfile(
            id: UUID().uuidString.lowercased(),
            email: "perf@zspeak.local",
            name: "Perf Test",
            entitlements: ["zspeak-desktop"],
            createdAt: "2026-12-23T09:00:00Z"
        )
        accountStore.saveAuthSession(token: "tok-perf", user: profile)

        let transStore = TranscriptionStore(baseDirectory: dir, userDefaults: defaults)
        for index in 0..<150 {
            transStore.addRecord(
                text: "Registro de teste de performance número \(index)",
                modelName: "Parakeet Ultra",
                duration: 1.0,
                targetAppName: "Xcode",
                samples: nil
            )
        }
        let vocabStore = VocabularyStore(baseDirectory: dir)
        let promptStore = CorrectionPromptStore(baseDirectory: dir)
        let appState = AppState(skipBundlePermissionCheck: true, userDefaults: defaults)

        let manager = CloudSyncManager(
            accountStore: accountStore,
            client: PerfStubCloudClient(),
            userDefaults: defaults,
            appSupportDirectory: dir,
            periodicPullInterval: 0,
            observeSystemEvents: false
        )

        let digestOnMain = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let writeOnMain = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        manager.onBeforeDirtyDigestComputation = {
            digestOnMain.withLock { $0 = Thread.isMainThread }
        }
        manager.onBeforeManifestDiskWrite = {
            writeOnMain.withLock { $0 = Thread.isMainThread }
        }

        manager.attach(
            appState: appState,
            vocabularyStore: vocabStore,
            transcriptionStore: transStore,
            promptStore: promptStore
        )

        let ok = await manager.syncNow(userInitiated: true)
        #expect(ok == true)
        #expect(digestOnMain.withLock { $0 } == false)
        #expect(writeOnMain.withLock { $0 } == false)

        let manifestURL = dir.appendingPathComponent("cloud-sync-state.json")
        #expect(FileManager.default.fileExists(atPath: manifestURL.path))
        let data = try Data(contentsOf: manifestURL)
        #expect(!data.isEmpty)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let savedTrans = json?["transcriptions"] as? [String: String]
        #expect(savedTrans?.count == 150)
    }

    @Test("LocalDeviceName resolve nome local sem DNS e remove sufixo .local")
    func localDeviceNameResolution() {
        #expect(
            LocalDeviceName.resolve(
                computerNameProvider: { "  MacBook do Michel  " },
                hostNameProvider: { "host-qualquer.local" }
            ) == "MacBook do Michel"
        )
        #expect(
            LocalDeviceName.resolve(
                computerNameProvider: { "   " },
                hostNameProvider: { "Work-Mac.LOCAL" }
            ) == "Work-Mac"
        )
        #expect(
            LocalDeviceName.resolve(
                computerNameProvider: { nil },
                hostNameProvider: { "" }
            ) == "Mac"
        )
        #expect(!LocalDeviceName.current.isEmpty)
    }

    @Test("CTC tem toggle configurável (padrão ligado) e overlayResultExpanded não força live preview")
    @MainActor
    func ctcToggleAndOverlayExpandedDoesNotForceLivePreview() async throws {
        let isolated = TestUserDefaults(prefix: "perf-ctc-preview")
        defer { isolated.cleanup() }
        let defaults = isolated.defaults

        #expect(Transcriber.isCTCRescoringEnabled(defaults: defaults) == true)
        defaults.set(false, forKey: Transcriber.ctcRescoringEnabledDefaultsKey)
        #expect(Transcriber.isCTCRescoringEnabled(defaults: defaults) == false)

        defaults.set(false, forKey: TrayLivePreview.enabledDefaultsKey)
        defaults.set(true, forKey: "overlayResultExpanded")

        let manager = MicrophoneManager(
            skipBundlePermissionCheck: true,
            defaults: defaults,
            observeSystemEvents: false
        )
        manager.authorizationStatusProvider = { .authorized }
        manager.permissionState = .authorized

        let transcriber = PerfStubTranscriber()
        let controller = RecordingController(
            audioCapture: PerfImmediateAudioCapture(),
            transcriber: transcriber,
            textInserter: PerfStubTextInserter(),
            microphoneManager: manager,
            userDefaults: defaults
        )
        controller.isModelReady = true
        controller.accessibilityGranted = true

        controller.startRecordingIfIdle()
        try await waitUntilOnMain(timeout: .seconds(5), interval: .milliseconds(5)) {
            controller.state == .recording
        }
        controller.stopRecordingIfActive()
        try await waitUntilOnMain(timeout: .seconds(5), interval: .milliseconds(5)) {
            controller.state == .idle
        }
        #expect(await transcriber.livePreviewStartCount == 0)
    }
}

// MARK: - Doubles isolados

private final class PerfTestEngineFactory: @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (engines: [PerfTestEngine](), starts: 0))

    var startCount: Int { state.withLock { $0.starts } }
    var latest: PerfTestEngine { state.withLock { $0.engines.last! } }

    func makeEngine() -> any AudioCaptureEngine {
        let engine = PerfTestEngine { [self] in
            state.withLock { $0.starts += 1 }
        }
        state.withLock { $0.engines.append(engine) }
        return engine
    }
}

private final class PerfTestEngine: NSObject, AudioCaptureEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var tap: AVAudioNodeTapBlock?
    private let onStart: @Sendable () -> Void

    init(onStart: @escaping @Sendable () -> Void) {
        self.onStart = onStart
    }

    var isRunning: Bool { lock.withLock { running } }
    var inputFormat: AVAudioFormat { AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)! }
    var configurationChangeSource: AnyObject { self }
    func setVoiceProcessingEnabled(_ enabled: Bool) throws {}
    func installInputTap(_ block: @escaping AVAudioNodeTapBlock) { lock.withLock { tap = block } }
    func removeInputTap() { lock.withLock { tap = nil } }
    func prepare() {}
    func start() throws {
        lock.withLock { running = true }
        onStart()
    }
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

private actor PerfImmediateAudioCapture: AudioCapturing {
    nonisolated func currentAudioLevel() -> Float { 0 }
    nonisolated func isInputClipping() -> Bool { false }
    func start(deviceUID: String?, onFirstSample: (@Sendable () -> Void)?, onSamples: (@Sendable ([Float]) -> Void)?) async throws {
        onFirstSample?()
    }
    func stop() async -> [Float] { [Float](repeating: 0.1, count: 4_000) }
    func warmUp(deviceUID: String?) async throws {}
    func coolDown() async {}
}

private actor PerfStubTranscriber: Transcribing {
    private(set) var livePreviewStartCount = 0
    func initialize() async throws {}
    func transcribe(_ samples: [Float]) async throws -> String { "teste" }
    func startLiveTranscription(onUpdate: @escaping @Sendable (LiveTranscriptionUpdate) -> Void) async throws -> any LiveTranscriptionSession {
        livePreviewStartCount += 1
        return PerfStubLiveSession()
    }
}

private actor PerfStubLiveSession: LiveTranscriptionSession {
    func append(_ samples: [Float]) async {}
    func finish() async throws -> String { "" }
    func cancel() async {}
}

@MainActor
private final class PerfStubTextInserter: TextInserting {
    func insert(_ text: String) async -> Bool { true }
    func copyToClipboard(_ text: String) {}
    func replaceLastPaste(_ newText: String) async -> Bool { true }
}

private actor PerfFailDefaultThenSucceedBackupCapture: AudioCapturing {
    private(set) var startedUIDs: [String?] = []
    nonisolated func currentAudioLevel() -> Float { 0 }
    nonisolated func isInputClipping() -> Bool { false }
    func start(deviceUID: String?, onFirstSample: (@Sendable () -> Void)?, onSamples: (@Sendable ([Float]) -> Void)?) async throws {
        startedUIDs.append(deviceUID)
        if deviceUID == nil {
            throw AudioCaptureError.invalidFormat
        }
        onFirstSample?()
    }
    func stop() async -> [Float] { [] }
    func warmUp(deviceUID: String?) async throws {}
    func coolDown() async {}
}

private final class PerfStubCloudClient: MacCloudSyncClientProtocol, Sendable {
    func register(baseURL: String, name: String, email: String, password: String, inviteCode: String?) async throws -> MacCloudAuthResponse {
        throw MacCloudAPIError.serverError("not implemented")
    }
    func login(baseURL: String, email: String, password: String) async throws -> MacCloudAuthResponse {
        throw MacCloudAPIError.serverError("not implemented")
    }
    func logout(baseURL: String, token: String) async throws {}
    func me(baseURL: String, token: String) async throws -> MacCloudMeResponse {
        throw MacCloudAPIError.serverError("not implemented")
    }
    func changePassword(baseURL: String, token: String, currentPassword: String, newPassword: String, revokeOtherSessions: Bool) async throws {}
    func listSessions(baseURL: String, token: String) async throws -> [MacCloudSessionInfo] { [] }
    func revokeSession(baseURL: String, token: String, sessionId: String) async throws {}
    func pullSync(baseURL: String, token: String, since: String?, cursor: String?, limit: Int?) async throws -> MacCloudSyncPullResponse {
        MacCloudSyncPullResponse(
            ok: true,
            serverTime: "2026-12-23T09:00:00Z",
            nextCursor: "cursor-1",
            hasMore: false,
            vocabulary: [],
            transcriptions: [],
            correctionPrompts: [],
            preferences: nil
        )
    }
    func pushSync(baseURL: String, token: String, payload: MacCloudSyncPushRequest) async throws -> MacCloudSyncPushResponse {
        MacCloudSyncPushResponse(
            ok: true,
            serverTime: "2026-12-23T09:00:01Z",
            applied: MacCloudSyncPushApplied(
                vocabulary: payload.vocabulary.count,
                transcriptions: payload.transcriptions.count,
                correctionPrompts: payload.correctionPrompts.count,
                preferences: payload.preferences != nil,
                skippedCrossTenant: 0
            ),
            rekeyedVocabularyIds: nil,
            outcomes: MacCloudSyncPushOutcomes(
                vocabulary: MacCloudSyncEntityOutcomes(applied: payload.vocabulary.map(\.id)),
                transcriptions: MacCloudSyncEntityOutcomes(applied: payload.transcriptions.map(\.id)),
                correctionPrompts: MacCloudSyncEntityOutcomes(applied: payload.correctionPrompts.map(\.id)),
                preferences: payload.preferences == nil ? nil : "applied"
            )
        )
    }
}
