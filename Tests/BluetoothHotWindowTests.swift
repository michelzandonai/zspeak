import AVFoundation
import CoreAudio
import Foundation
import Testing
@testable import zspeak

@Suite("Bluetooth Hot Window - Protecao A2DP e Circuit Breaker")
struct BluetoothHotWindowTests {

    // MARK: - Caso (a): warmUp em dispositivo Bluetooth

    @Test("warmUp em device Bluetooth faz no-op sem abrir AVAudioEngine nem sobrescrever default")
    func warmUpOnBluetoothDeviceIsNoOp() async throws {
        let factory = BluetoothTestEngineFactory()
        let fakeHAL = BluetoothTestDefaultInputHAL(
            devices: ["builtin-mic": 10, "airpods-pro": 20],
            currentID: 20
        )
        let capture = AudioCapture(
            engineFactory: { factory.makeEngine() },
            systemDefaultUIDProvider: { fakeHAL.currentUID },
            isBluetoothTransportProvider: { $0 == "airpods-pro" },
            idleCooldownProvider: { 0 },
            defaultInputAccessor: fakeHAL.accessor
        )

        // Default do sistema é Bluetooth (deviceUID == nil).
        try await capture.warmUp(deviceUID: nil)
        #expect(await capture.isHot == false)
        #expect(await capture.isCapturing == false)
        #expect(factory.startCount == 0)
        #expect(fakeHAL.setCalls.isEmpty)

        // UID explícito Bluetooth também faz no-op sem chamar overrideSystemDefaultInput.
        fakeHAL.setCurrentID(10)
        try await capture.warmUp(deviceUID: "airpods-pro")
        #expect(await capture.isHot == false)
        #expect(await capture.isCapturing == false)
        #expect(factory.startCount == 0)
        #expect(fakeHAL.setCalls.isEmpty)
    }

    @Test("warmUp em device Bluetooth desmonta hot window anterior do mic embutido")
    func warmUpOnBluetoothTearsDownPreviousHotWindow() async throws {
        let factory = BluetoothTestEngineFactory()
        let route = BluetoothTestRoute(uid: "builtin-mic")
        let capture = AudioCapture(
            engineFactory: { factory.makeEngine() },
            systemDefaultUIDProvider: { route.uid },
            isBluetoothTransportProvider: { $0 == "airpods-pro" },
            now: { route.time },
            idleCooldownProvider: { 0 }
        )

        try await capture.warmUp(deviceUID: nil)
        #expect(await capture.isHot == true)
        let builtInEngine = factory.latest
        #expect(builtInEngine.isRunning == true)
        let startsBeforeBT = factory.startCount

        // AirPods Pro viram o default do sistema e warmUp é chamado novamente.
        route.uid = "airpods-pro"
        try await capture.warmUp(deviceUID: nil)

        #expect(await capture.isHot == false)
        #expect(await capture.isCapturing == false)
        #expect(builtInEngine.isRunning == false)
        #expect(factory.startCount == startsBeforeBT)
    }

    // MARK: - Caso (b): stop() em Bluetooth desmonta imediatamente

    @Test("stop() em microfone Bluetooth desmonta hot window imediatamente para devolver A2DP")
    func stopOnBluetoothTearsDownHotWindowImmediately() async throws {
        let factory = BluetoothTestEngineFactory()
        let route = BluetoothTestRoute(uid: "airpods-pro")
        let capture = AudioCapture(
            engineFactory: { factory.makeEngine() },
            systemDefaultUIDProvider: { route.uid },
            isBluetoothTransportProvider: { $0 == "airpods-pro" },
            now: { route.time },
            idleCooldownProvider: { 0 }
        )

        // Ditado em Bluetooth usa cold path e grava normalmente.
        try await capture.start(deviceUID: nil)
        let btEngine = factory.latest
        #expect(btEngine.isRunning == true)
        btEngine.emit(samples: [0.3, 0.6, 0.9])
        try await waitUntil { await capture.firstSampleTimestamp != nil }

        let samples = await capture.stop()
        #expect(samples == [0.3, 0.6, 0.9])
        #expect(await capture.isHot == false)
        #expect(await capture.isCapturing == false)
        #expect(btEngine.isRunning == false)
    }

    @Test("stop() desmonta hot window se default virou Bluetooth durante gravação no mic embutido")
    func stopTearsDownIfDefaultSwitchedToBluetoothDuringRecording() async throws {
        let factory = BluetoothTestEngineFactory()
        let route = BluetoothTestRoute(uid: "builtin-mic")
        let capture = AudioCapture(
            engineFactory: { factory.makeEngine() },
            systemDefaultUIDProvider: { route.uid },
            isBluetoothTransportProvider: { $0 == "airpods-pro" },
            now: { route.time },
            idleCooldownProvider: { 0 }
        )

        try await capture.warmUp(deviceUID: nil)
        factory.latest.emit(samples: [0.2])
        try await capture.start(deviceUID: nil)

        // Durante a gravação, usuário conecta os AirPods Pro.
        route.uid = "airpods-pro"
        let engine = factory.latest
        let samples = await capture.stop()
        #expect(samples == [0.2])
        #expect(await capture.isHot == false)
        #expect(engine.isRunning == false)
    }

    @Test("stop() desmonta hot window em start com UID explícito sem override quando default vira Bluetooth durante gravação")
    func stopTearsDownWhenExplicitNonOverriddenDeviceSwitchesDefaultToBluetooth() async throws {
        let factory = BluetoothTestEngineFactory()
        let fakeHAL = BluetoothTestDefaultInputHAL(
            devices: ["builtin-mic": 10, "airpods-pro": 20],
            currentID: 10
        )
        let capture = AudioCapture(
            engineFactory: { factory.makeEngine() },
            systemDefaultUIDProvider: { fakeHAL.currentUID },
            isBluetoothTransportProvider: { $0 == "airpods-pro" },
            idleCooldownProvider: { 0 },
            defaultInputAccessor: fakeHAL.accessor
        )

        // useSystemDefault=false com preferido "builtin-mic" já sendo o padrão do HAL:
        // overrideSystemDefaultInput não sobrescreve (overriddenDefaultInputDeviceID == nil).
        try await capture.start(deviceUID: "builtin-mic")
        #expect(fakeHAL.setCalls.isEmpty)
        let engine = factory.latest
        engine.emit(samples: [0.4, 0.5])
        try await waitUntil { await capture.firstSampleTimestamp != nil }

        // AirPods Pro conectam durante a gravação e assumem o default do HAL.
        fakeHAL.setCurrentID(20)
        let samples = await capture.stop()
        #expect(samples == [0.4, 0.5])
        #expect(await capture.isHot == false)
        #expect(engine.isRunning == false)
    }

    @Test("Não-regressão: microfone embutido mantém hot window e pre-roll após stop()")
    func builtInMicKeepsHotWindowAndFastPathPreRoll() async throws {
        let factory = BluetoothTestEngineFactory()
        let route = BluetoothTestRoute(uid: "builtin-mic")
        let capture = AudioCapture(
            engineFactory: { factory.makeEngine() },
            systemDefaultUIDProvider: { route.uid },
            isBluetoothTransportProvider: { $0 == "airpods-pro" },
            now: { route.time },
            idleCooldownProvider: { 60 }
        )

        try await capture.warmUp(deviceUID: nil)
        #expect(await capture.isHot == true)
        let engine = factory.latest
        engine.emit(samples: [0.15, 0.25])

        let firstSample = AtomicInt()
        try await capture.start(deviceUID: nil, onFirstSample: { firstSample.increment() })
        #expect(firstSample.current == 1)
        #expect(factory.startCount == 1, "Fast path no mic embutido não deve recriar o engine")

        let samples = await capture.stop()
        #expect(samples == [0.15, 0.25])
        #expect(await capture.isHot == true)
        #expect(engine.isRunning == true)
        await capture.coolDown()
    }

    // MARK: - Caso (c): handleConfigurationChange em Bluetooth não relança rewarm

    @Test("handleConfigurationChange com default Bluetooth não dispara onHotWindowInvalidated nem loop")
    func configurationChangeWithBluetoothDefaultSuppressesRewarm() async throws {
        let factory = BluetoothTestEngineFactory()
        let route = BluetoothTestRoute(uid: "builtin-mic")
        let invalidatedCount = AtomicInt()
        let capture = AudioCapture(
            engineFactory: { factory.makeEngine() },
            systemDefaultUIDProvider: { route.uid },
            isBluetoothTransportProvider: { $0 == "airpods-pro" },
            now: { route.time },
            idleCooldownProvider: { 0 },
            rewarmDebounce: .milliseconds(20),
            onHotWindowInvalidated: { invalidatedCount.increment() }
        )

        try await capture.warmUp(deviceUID: nil)
        #expect(await capture.isHot == true)
        let oldEngine = factory.latest

        // AirPods Pro conectam e o HAL dispara AVAudioEngineConfigurationChange.
        route.uid = "airpods-pro"
        oldEngine.notifyConfigurationChange()
        try await waitUntil { await capture.isHot == false }

        // Aguarda além do debounce para provar que onHotWindowInvalidated não dispara.
        try await Task.sleep(for: .milliseconds(80))
        #expect(invalidatedCount.current == 0)
        #expect(await capture.isHot == false)
        #expect(oldEngine.isRunning == false)

        // Mesmo que scheduleDebouncedWarmUp seja chamado em seguida em BT, continua no-op.
        await capture.scheduleDebouncedWarmUp(deviceUID: nil, delay: .milliseconds(10))
        try await Task.sleep(for: .milliseconds(50))
        #expect(await capture.isHot == false)
    }

    // MARK: - Caso (d): Circuit breaker contra loop de config changes consecutivos

    @Test("Circuit breaker bloqueia rewarm automático após >= 2 invalidações em < 10s e libera após janela ou gravação")
    func circuitBreakerBlocksConsecutiveInvalidationsAndResets() async throws {
        let factory = BluetoothTestEngineFactory()
        let route = BluetoothTestRoute(uid: "usb-instavel", time: 1_000)
        let invalidatedCount = AtomicInt()
        let capture = AudioCapture(
            engineFactory: { factory.makeEngine() },
            systemDefaultUIDProvider: { route.uid },
            isBluetoothTransportProvider: { _ in false },
            now: { route.time },
            idleCooldownProvider: { 0 },
            rewarmDebounce: .milliseconds(15),
            onHotWindowInvalidated: { invalidatedCount.increment() }
        )

        // 1ª invalidação em t=1000: dispara callback normalmente.
        try await capture.warmUp(deviceUID: nil)
        await capture.simulateConfigurationChange()
        try await waitUntil { invalidatedCount.current == 1 }
        #expect(await capture.isAutoRewarmCircuitOpen == false)

        // 2ª invalidação em t=1002.6 (< 10s): aciona circuit breaker e suprime callback.
        route.time = 1_002.6
        try await capture.warmUp(deviceUID: nil)
        await capture.simulateConfigurationChange()
        #expect(await capture.isHot == false)
        #expect(await capture.isAutoRewarmCircuitOpen == true)

        try await Task.sleep(for: .milliseconds(50))
        #expect(invalidatedCount.current == 1, "2ª invalidação em < 10s não deve relançar rewarm automático")

        // scheduleDebouncedWarmUp também fica bloqueado enquanto a janela do breaker está aberta.
        route.time = 1_005.0
        await capture.scheduleDebouncedWarmUp(deviceUID: nil, delay: .milliseconds(10))
        try await Task.sleep(for: .milliseconds(50))
        #expect(await capture.isHot == false)

        // Após a janela de 10s expirar (t=1013 > 1002.6 + 10), rewarm automático volta a funcionar.
        route.time = 1_013.0
        #expect(await capture.isAutoRewarmCircuitOpen == false)
        await capture.scheduleDebouncedWarmUp(deviceUID: nil, delay: .milliseconds(10))
        try await waitUntil { await capture.isHot == true }

        // Nova sequência de 2 invalidações abre o breaker; iniciar gravação real reseta imediatamente.
        await capture.simulateConfigurationChange()
        try await waitUntil { invalidatedCount.current == 2 }
        route.time = 1_015.0
        try await capture.warmUp(deviceUID: nil)
        await capture.simulateConfigurationChange()
        #expect(await capture.isAutoRewarmCircuitOpen == true)

        try await capture.start(deviceUID: nil)
        #expect(await capture.isAutoRewarmCircuitOpen == false)
        _ = await capture.stop()
        await capture.coolDown()
    }

    // MARK: - Caso (e): scheduleDebouncedWarmUpAudioCapture com firstCandidate != systemDefault / BT bloqueado

    @Test("scheduleDebouncedWarmUpAudioCapture com default BT bloqueado chama coolDown e nunca sobrescreve HAL")
    @MainActor
    func debouncedWarmUpWithBlockedBluetoothDefaultCoolsDownWithoutHALOverride() async throws {
        let isolated = TestUserDefaults(prefix: "bt-blocked-default")
        defer { isolated.cleanup() }
        let defaults = isolated.defaults

        let factory = BluetoothTestEngineFactory()
        let fakeHAL = BluetoothTestDefaultInputHAL(
            devices: ["builtin-mic": 10, "airpods-pro": 20],
            currentID: 10
        )
        let micCapture = AudioCapture(
            engineFactory: { factory.makeEngine() },
            systemDefaultUIDProvider: { fakeHAL.currentUID },
            isBluetoothTransportProvider: { $0 == "airpods-pro" },
            idleCooldownProvider: { 0 },
            rewarmDebounce: .milliseconds(15),
            defaultInputAccessor: fakeHAL.accessor
        )
        let recordingCapture = RecordingAudioCapture(
            microphone: micCapture,
            includesSystemAudio: { false },
            includesMicrophone: { true }
        )

        let micManager = MicrophoneManager(
            skipBundlePermissionCheck: true,
            defaults: defaults,
            observeSystemEvents: false
        )
        micManager.permissionState = .authorized
        micManager.useSystemDefault = true
        micManager.systemDefaultUIDProvider = { fakeHAL.currentUID }
        micManager.isBluetoothTransportProvider = { $0 == "airpods-pro" }
        micManager.connectedDevicesProvider = {
            [
                MicrophoneInfo(id: "airpods-pro", name: "AirPods Pro", isConnected: true),
                MicrophoneInfo(id: "builtin-mic", name: "MacBook Pro Microphone", isConnected: true),
            ]
        }
        micManager.refreshDevices()
        micManager.setBlocked("airpods-pro", blocked: true)

        let appState = AppState(
            skipBundlePermissionCheck: true,
            microphoneManager: micManager,
            audioCapture: recordingCapture,
            userDefaults: defaults
        )
        appState.isModelReady = true

        // 1. Aquece inicialmente com mic embutido como padrão do sistema.
        await appState.warmUpAudioCapture()
        #expect(await micCapture.isHot == true)
        #expect(fakeHAL.setCalls.isEmpty)

        // 2. AirPods Pro (bloqueados) viram o padrão do sistema:
        //    recordingCandidateUIDs() devolve ["builtin-mic"] (!= systemDefault "airpods-pro").
        fakeHAL.setCurrentID(20)
        #expect(micManager.recordingCandidateUIDs() == ["builtin-mic"])

        appState.scheduleDebouncedWarmUpAudioCapture(delay: .milliseconds(10))

        try await waitUntil { await micCapture.isHot == false }
        try await Task.sleep(for: .milliseconds(60))
        #expect(await micCapture.isHot == false)
        #expect(fakeHAL.setCalls.isEmpty, "Nunca pode chamar overrideSystemDefaultInput em idle quando firstCandidate != systemDefault")
        #expect(fakeHAL.currentID == 20)

        // 3. Mesmo com todos os microfones bloqueados, deve manter coolDown (isHot == false).
        micManager.setBlocked("builtin-mic", blocked: true)
        #expect(micManager.recordingCandidateUIDs().isEmpty)
        await appState.warmUpAudioCapture()
        appState.scheduleDebouncedWarmUpAudioCapture(delay: .milliseconds(10))
        try await Task.sleep(for: .milliseconds(40))
        #expect(await micCapture.isHot == false)
        #expect(fakeHAL.setCalls.isEmpty)
    }

    // MARK: - Caso (f): Callback imediato + onRouteOrWakeChange trocando embutido -> BT

    @Test("Troca de mic embutido para Bluetooth dispara coolDown imediato antes do debounce de 400ms e mantém isHot == false")
    @MainActor
    func routeChangeFromBuiltInToBluetoothCoolsDownImmediatelyBeforeDebounce() async throws {
        let isolated = TestUserDefaults(prefix: "bt-immediate-cooldown")
        defer { isolated.cleanup() }
        let defaults = isolated.defaults

        let factory = BluetoothTestEngineFactory()
        let route = BluetoothTestRoute(uid: "builtin-mic")
        let micCapture = AudioCapture(
            engineFactory: { factory.makeEngine() },
            systemDefaultUIDProvider: { route.uid },
            isBluetoothTransportProvider: { $0 == "airpods-pro" },
            now: { route.time },
            idleCooldownProvider: { 0 },
            rewarmDebounce: .milliseconds(25)
        )
        let recordingCapture = RecordingAudioCapture(
            microphone: micCapture,
            includesSystemAudio: { false },
            includesMicrophone: { true }
        )

        let micManager = MicrophoneManager(
            skipBundlePermissionCheck: true,
            defaults: defaults,
            observeSystemEvents: false
        )
        micManager.permissionState = .authorized
        micManager.useSystemDefault = true
        micManager.routeChangeDebounceNanoseconds = 400_000_000 // 400 ms reais
        micManager.systemDefaultUIDProvider = { route.uid }
        micManager.isBluetoothTransportProvider = { $0 == "airpods-pro" }
        micManager.connectedDevicesProvider = {
            [
                MicrophoneInfo(id: "builtin-mic", name: "MacBook Pro Microphone", isConnected: true),
                MicrophoneInfo(id: "airpods-pro", name: "AirPods Pro", isConnected: true),
            ]
        }

        let appState = AppState(
            skipBundlePermissionCheck: true,
            microphoneManager: micManager,
            audioCapture: recordingCapture,
            userDefaults: defaults
        )
        appState.isModelReady = true
        #expect(micManager.onImmediateRouteChange != nil)

        // Aquece no mic embutido.
        await appState.warmUpAudioCapture()
        #expect(await micCapture.isHot == true)
        let startsWhileBuiltIn = factory.startCount

        // AirPods Pro assumem o default do HAL.
        route.uid = "airpods-pro"
        let triggeredAt = ContinuousClock.now
        micManager.notifyRouteOrWakeChange(defaultInputChanged: true)

        // coolDown precisa desmontar o hot window IMEDIATAMENTE (bem antes do debounce de 400ms).
        try await waitUntil(timeout: .milliseconds(250), interval: .milliseconds(5)) {
            await micCapture.isHot == false
        }
        let elapsed = ContinuousClock.now - triggeredAt
        #expect(elapsed < .milliseconds(250), "coolDown imediato deve ocorrer antes do debounce de 400ms (levou \(elapsed))")

        // Depois de passar o debounce de 400ms + rewarmDebounce, continua frio e sem reabrir engine.
        try await Task.sleep(for: .milliseconds(500))
        #expect(await micCapture.isHot == false)
        #expect(factory.startCount == startsWhileBuiltIn)
    }

    @Test("Callback imediato não interrompe gravação ativa quando rota muda durante ditado")
    @MainActor
    func immediateRouteChangeDoesNotInterruptActiveRecording() async throws {
        let isolated = TestUserDefaults(prefix: "bt-no-interrupt-recording")
        defer { isolated.cleanup() }
        let defaults = isolated.defaults

        let factory = BluetoothTestEngineFactory()
        let route = BluetoothTestRoute(uid: "builtin-mic")
        let micCapture = AudioCapture(
            engineFactory: { factory.makeEngine() },
            systemDefaultUIDProvider: { route.uid },
            isBluetoothTransportProvider: { $0 == "airpods-pro" },
            now: { route.time },
            idleCooldownProvider: { 0 }
        )
        let recordingCapture = RecordingAudioCapture(
            microphone: micCapture,
            includesSystemAudio: { false },
            includesMicrophone: { true }
        )
        let micManager = MicrophoneManager(
            skipBundlePermissionCheck: true,
            defaults: defaults,
            observeSystemEvents: false
        )
        micManager.permissionState = .authorized
        micManager.systemDefaultUIDProvider = { route.uid }
        micManager.isBluetoothTransportProvider = { $0 == "airpods-pro" }

        let appState = AppState(
            skipBundlePermissionCheck: true,
            microphoneManager: micManager,
            audioCapture: recordingCapture,
            userDefaults: defaults
        )
        appState.isModelReady = true
        appState.state = .recording

        try await micCapture.start(deviceUID: nil)
        let activeEngine = factory.latest
        #expect(activeEngine.isRunning == true)

        route.uid = "airpods-pro"
        micManager.notifyRouteOrWakeChange(defaultInputChanged: true)
        try await Task.sleep(for: .milliseconds(40))

        #expect(activeEngine.isRunning == true)
        #expect(await micCapture.isCapturing == true)
        _ = await micCapture.stop()
    }

    @Test("Evento de rota sem mudança de padrão em microfone não-BT não dispara coolDown imediato")
    @MainActor
    func unrelatedDeviceEventOnNonBluetoothDefaultKeepsHotWindow() {
        let isolated = TestUserDefaults(prefix: "bt-no-spurious-cooldown")
        defer { isolated.cleanup() }
        let micManager = MicrophoneManager(
            skipBundlePermissionCheck: true,
            defaults: isolated.defaults,
            observeSystemEvents: false
        )
        micManager.connectedDevicesProvider = {
            [MicrophoneInfo(id: "builtin-mic", name: "Built-in", isConnected: true)]
        }
        micManager.systemDefaultUIDProvider = { "builtin-mic" }
        micManager.isBluetoothTransportProvider = { _ in false }

        var immediateCount = 0
        // Primeira chamada estabelece o default observado ("builtin-mic").
        micManager.notifyRouteOrWakeChange(defaultInputChanged: false)
        micManager.onImmediateRouteChange = { immediateCount += 1 }

        // Evento de dispositivos sem mudança de padrão (ex.: monitor HDMI conectado).
        micManager.notifyRouteOrWakeChange(defaultInputChanged: false)
        #expect(immediateCount == 0)

        // Mudança explícita de padrão dispara imediatamente.
        micManager.notifyRouteOrWakeChange(defaultInputChanged: true)
        #expect(immediateCount == 1)
    }

    // MARK: - Caso (g): Default de hotWindowIdleCooldownSeconds = 0 preservando valores explícitos

    @Test("hotWindowIdleCooldownSeconds ausente retorna 0, alinha MicrophonePage e preserva 60/180 explícitos")
    func idleCooldownDefaultsToZeroAndPreservesExplicitValues() {
        let isolated = TestUserDefaults(prefix: "bt-cooldown-default")
        defer { isolated.cleanup() }
        let defaults = isolated.defaults

        // Ausente → 0s (defaultNonBluetoothIdleCooldownSeconds), alinhado com MicrophonePage.
        #expect(defaults.object(forKey: AudioCapture.hotWindowIdleCooldownSecondsKey) == nil)
        #expect(AudioCapture.idleCooldownSeconds(defaults: defaults) == 0)
        #expect(AudioCapture.idleCooldownSeconds(defaults: defaults) == AudioCapture.defaultNonBluetoothIdleCooldownSeconds)
        #expect(MicrophonePage.defaultIdleCooldownSeconds == AudioCapture.defaultNonBluetoothIdleCooldownSeconds)

        // Valor explícito 60 (preset Bluetooth/economia) preservado.
        defaults.set(AudioCapture.recommendedBluetoothIdleCooldownSeconds, forKey: AudioCapture.hotWindowIdleCooldownSecondsKey)
        #expect(AudioCapture.idleCooldownSeconds(defaults: defaults) == 60)

        // Outro valor explícito positivo funciona normalmente.
        defaults.set(180.0, forKey: AudioCapture.hotWindowIdleCooldownSecondsKey)
        #expect(AudioCapture.idleCooldownSeconds(defaults: defaults) == 180)
    }

    @Test("RecordingController.resolveHotWindowEligibility cobre sem mic, candidatos vazios, não-padrão e Bluetooth")
    @MainActor
    func hotWindowEligibilitySharedHelperCoversAllGuards() {
        let isolated = TestUserDefaults(prefix: "bt-eligibility")
        defer { isolated.cleanup() }
        let defaults = isolated.defaults

        let micManager = MicrophoneManager(
            skipBundlePermissionCheck: true,
            defaults: defaults,
            observeSystemEvents: false
        )
        micManager.permissionState = .authorized
        defaults.set(["builtin-mic", "usb-mic", "airpods-pro"], forKey: "microphonePriorityOrder")
        micManager.connectedDevicesProvider = {
            [
                MicrophoneInfo(id: "builtin-mic", name: "Built-in", isConnected: true),
                MicrophoneInfo(id: "usb-mic", name: "USB Mic", isConnected: true),
                MicrophoneInfo(id: "airpods-pro", name: "AirPods Pro", isConnected: true),
            ]
        }
        micManager.systemDefaultUIDProvider = { "builtin-mic" }
        micManager.isBluetoothTransportProvider = { $0 == "airpods-pro" }
        micManager.refreshDevices()

        let systemAudioFlag = AtomicBool()
        let includeMicFlag = AtomicBool()
        includeMicFlag.set(true)
        let controller = RecordingController(
            audioCapture: EligibilityStubAudioCapture(),
            transcriber: EligibilityStubTranscriber(),
            textInserter: EligibilityStubTextInserter(),
            microphoneManager: micManager,
            userDefaults: defaults,
            includesSystemAudio: { systemAudioFlag.current },
            includesMicrophone: { includeMicFlag.current }
        )
        controller.isModelReady = true

        // 1. Default não-BT elegível.
        #expect(controller.resolveHotWindowEligibility(requireModelReady: true) == .warmUp(deviceUID: nil))

        // 2. Default BT → coolDown.
        micManager.systemDefaultUIDProvider = { "airpods-pro" }
        #expect(controller.resolveHotWindowEligibility(requireModelReady: true) == .coolDown)

        // 3. Default BT bloqueado (firstCandidate = "builtin-mic" != systemDefault) → coolDown.
        micManager.setBlocked("airpods-pro", blocked: true)
        #expect(controller.resolveHotWindowEligibility(requireModelReady: true) == .coolDown)
        micManager.setBlocked("airpods-pro", blocked: false)

        // 4. Prioridade customizada com preferido != systemDefault → coolDown.
        micManager.systemDefaultUIDProvider = { "builtin-mic" }
        micManager.useSystemDefault = false
        defaults.set(["usb-mic", "builtin-mic"], forKey: "microphonePriorityOrder")
        micManager.connectedDevicesProvider = {
            [
                MicrophoneInfo(id: "usb-mic", name: "USB Mic", isConnected: true),
                MicrophoneInfo(id: "builtin-mic", name: "Built-in", isConnected: true),
            ]
        }
        micManager.refreshDevices()
        #expect(micManager.microphones.first?.id == "usb-mic")
        #expect(controller.resolveHotWindowEligibility(requireModelReady: true) == .coolDown)

        // 5. Prioridade customizada com preferido == systemDefault não-BT → warmUp(usb-mic).
        micManager.systemDefaultUIDProvider = { "usb-mic" }
        #expect(controller.resolveHotWindowEligibility(requireModelReady: true) == .warmUp(deviceUID: "usb-mic"))

        // 6. Sem microfone (somente áudio do computador) → coolDown.
        systemAudioFlag.set(true)
        includeMicFlag.set(false)
        #expect(controller.resolveHotWindowEligibility(requireModelReady: true) == .coolDown)

        // 7. Todos os microfones bloqueados → coolDown.
        systemAudioFlag.set(false)
        includeMicFlag.set(true)
        micManager.setBlocked("usb-mic", blocked: true)
        micManager.setBlocked("builtin-mic", blocked: true)
        #expect(controller.resolveHotWindowEligibility(requireModelReady: true) == .coolDown)

        // 8. Modelo ainda não pronto com requireModelReady: true → ignore.
        controller.isModelReady = false
        #expect(controller.resolveHotWindowEligibility(requireModelReady: true) == .ignore)
    }

    @Test("preferLocalMicrophoneOverBluetooth escolhe mic físico local sobre AirPods, ignora virtuais e faz fallback se ausente")
    @MainActor
    func preferLocalMicrophoneOverBluetoothPolicy() {
        let isolated = TestUserDefaults(prefix: "bt-prefer-local")
        defer { isolated.cleanup() }
        let defaults = isolated.defaults

        let micManager = MicrophoneManager(
            skipBundlePermissionCheck: true,
            defaults: defaults,
            observeSystemEvents: false
        )
        #expect(micManager.preferLocalMicrophoneOverBluetooth == true)
        micManager.permissionState = .authorized
        micManager.useSystemDefault = true
        micManager.systemDefaultUIDProvider = { "airpods-pro" }
        micManager.isBluetoothTransportProvider = { $0 == "airpods-pro" }
        micManager.isLocalMicrophoneProvider = { $0 == "builtin-mic" || $0 == "usb-mic" }
        defaults.set(["virtual-teams", "iphone-continuity", "airpods-pro", "builtin-mic"], forKey: "microphonePriorityOrder")
        micManager.connectedDevicesProvider = {
            [
                MicrophoneInfo(id: "virtual-teams", name: "Teams Audio", isConnected: true),
                MicrophoneInfo(id: "iphone-continuity", name: "iPhone", isConnected: true),
                MicrophoneInfo(id: "airpods-pro", name: "AirPods Pro", isConnected: true),
                MicrophoneInfo(id: "builtin-mic", name: "MacBook Pro Microphone", isConnected: true),
            ]
        }
        micManager.refreshDevices()

        // Ignora virtual/Continuity e prefere o mic físico local, mantendo AirPods como fallback.
        #expect(micManager.recordingCandidateUIDs() == ["builtin-mic", nil])
        #expect(micManager.canStartWithSystemDefaultWithoutRefresh() == true)

        // Desligando o toggle, volta a usar diretamente o padrão do sistema (AirPods).
        micManager.preferLocalMicrophoneOverBluetooth = false
        #expect(micManager.recordingCandidateUIDs() == [nil])
        micManager.preferLocalMicrophoneOverBluetooth = true

        // Sem mic físico local (ex.: MacBook fechado sem USB), cai para o padrão Bluetooth.
        micManager.connectedDevicesProvider = {
            [
                MicrophoneInfo(id: "virtual-teams", name: "Teams Audio", isConnected: true),
                MicrophoneInfo(id: "airpods-pro", name: "AirPods Pro", isConnected: true),
            ]
        }
        micManager.refreshDevices()
        #expect(micManager.recordingCandidateUIDs() == [nil])
        #expect(micManager.canStartWithSystemDefaultWithoutRefresh() == false)
    }

    @Test("Vínculo direto (AUHAL) mantém hot-window no mic local com AirPods padrão sem alterar default global")
    @MainActor
    func directBindingKeepsLocalHotWindowOverBluetoothDefault() async throws {
        let isolated = TestUserDefaults(prefix: "bt-direct-binding")
        defer { isolated.cleanup() }
        let defaults = isolated.defaults

        let factory = BluetoothTestEngineFactory(supportsDirectDeviceBinding: true)
        let fakeHAL = BluetoothTestDefaultInputHAL(
            devices: ["builtin-mic": 10, "airpods-pro": 20],
            currentID: 20
        )
        let micCapture = AudioCapture(
            engineFactory: { factory.makeEngine() },
            systemDefaultUIDProvider: { fakeHAL.currentUID },
            isBluetoothTransportProvider: { $0 == "airpods-pro" },
            idleCooldownProvider: { 0 },
            defaultInputAccessor: fakeHAL.accessor
        )
        let recordingCapture = RecordingAudioCapture(
            microphone: micCapture,
            includesSystemAudio: { false },
            includesMicrophone: { true }
        )
        #expect(recordingCapture.supportsDirectDeviceBinding == true)

        let micManager = MicrophoneManager(
            skipBundlePermissionCheck: true,
            defaults: defaults,
            observeSystemEvents: false
        )
        micManager.permissionState = .authorized
        micManager.useSystemDefault = true
        micManager.systemDefaultUIDProvider = { fakeHAL.currentUID }
        micManager.isBluetoothTransportProvider = { $0 == "airpods-pro" }
        micManager.isLocalMicrophoneProvider = { $0 == "builtin-mic" }
        micManager.connectedDevicesProvider = {
            [
                MicrophoneInfo(id: "airpods-pro", name: "AirPods Pro", isConnected: true),
                MicrophoneInfo(id: "builtin-mic", name: "MacBook Pro Microphone", isConnected: true),
            ]
        }
        micManager.refreshDevices()

        let controller = RecordingController(
            audioCapture: recordingCapture,
            transcriber: EligibilityStubTranscriber(),
            textInserter: EligibilityStubTextInserter(),
            microphoneManager: micManager,
            userDefaults: defaults
        )
        controller.isModelReady = true

        #expect(controller.resolveHotWindowEligibility(requireModelReady: true) == .warmUp(deviceUID: "builtin-mic"))
        await controller.warmUpAudioCapture()
        #expect(await micCapture.isHot == true)
        #expect(factory.boundUIDs == ["builtin-mic"])
        #expect(fakeHAL.setCalls.isEmpty, "Nunca deve alterar DefaultInputDevice global com vínculo direto")
        #expect(fakeHAL.currentID == 20)

        factory.latest.emit(samples: [0.2, 0.4])
        let firstSample = AtomicInt()
        try await micCapture.start(deviceUID: "builtin-mic", onFirstSample: { firstSample.increment() })
        #expect(firstSample.current == 1)
        #expect(factory.startCount == 1, "Deve usar fast path sem recriar o engine")

        let samples = await micCapture.stop()
        #expect(samples == [0.2, 0.4])
        #expect(await micCapture.isHot == true, "Hot-window local deve permanecer ativo mesmo com AirPods como padrão")
        #expect(fakeHAL.setCalls.isEmpty)
        await micCapture.coolDown()
    }

    @Test("Troca de MacBook para AirPods com vínculo direto preserva hot-window no microfone local")
    @MainActor
    func directBindingRouteChangeToBluetoothKeepsLocalHotWindow() async throws {
        let isolated = TestUserDefaults(prefix: "bt-direct-route-change")
        defer { isolated.cleanup() }
        let defaults = isolated.defaults

        let route = BluetoothTestRoute(uid: "builtin-mic")
        let factory = BluetoothTestEngineFactory(supportsDirectDeviceBinding: true)
        let micCapture = AudioCapture(
            engineFactory: { factory.makeEngine() },
            systemDefaultUIDProvider: { route.uid },
            isBluetoothTransportProvider: { $0 == "airpods-pro" },
            now: { route.time },
            idleCooldownProvider: { 0 }
        )
        let recordingCapture = RecordingAudioCapture(
            microphone: micCapture,
            includesSystemAudio: { false },
            includesMicrophone: { true }
        )
        let micManager = MicrophoneManager(
            skipBundlePermissionCheck: true,
            defaults: defaults,
            observeSystemEvents: false
        )
        micManager.permissionState = .authorized
        micManager.useSystemDefault = true
        micManager.systemDefaultUIDProvider = { route.uid }
        micManager.isBluetoothTransportProvider = { $0 == "airpods-pro" }
        micManager.isLocalMicrophoneProvider = { $0 == "builtin-mic" }
        micManager.connectedDevicesProvider = {
            [
                MicrophoneInfo(id: "builtin-mic", name: "MacBook Pro Microphone", isConnected: true),
                MicrophoneInfo(id: "airpods-pro", name: "AirPods Pro", isConnected: true),
            ]
        }
        micManager.refreshDevices()

        let controller = RecordingController(
            audioCapture: recordingCapture,
            transcriber: EligibilityStubTranscriber(),
            textInserter: EligibilityStubTextInserter(),
            microphoneManager: micManager,
            userDefaults: defaults
        )
        controller.isModelReady = true

        route.uid = "airpods-pro"
        controller.handleImmediateRouteChange()
        try await waitUntil { await micCapture.isHot == true }
        #expect(factory.boundUIDs.last == "builtin-mic")
        await micCapture.coolDown()
    }
}

// MARK: - Doubles isolados (sem dependência de hardware)

private final class BluetoothTestRoute: @unchecked Sendable {
    private let lock = NSLock()
    private var storedUID: String?
    private var storedTime: CFAbsoluteTime

    init(uid: String?, time: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) {
        self.storedUID = uid
        self.storedTime = time
    }

    var uid: String? {
        get { lock.withLock { storedUID } }
        set { lock.withLock { storedUID = newValue } }
    }

    var time: CFAbsoluteTime {
        get { lock.withLock { storedTime } }
        set { lock.withLock { storedTime = newValue } }
    }
}

private final class BluetoothTestDefaultInputHAL: @unchecked Sendable {
    private let lock = NSLock()
    private let devices: [String: AudioDeviceID]
    private var storedCurrentID: AudioDeviceID
    private var storedSetCalls: [AudioDeviceID] = []

    init(devices: [String: AudioDeviceID], currentID: AudioDeviceID) {
        self.devices = devices
        self.storedCurrentID = currentID
    }

    var currentID: AudioDeviceID { lock.withLock { storedCurrentID } }
    var setCalls: [AudioDeviceID] { lock.withLock { storedSetCalls } }
    var currentUID: String? {
        lock.withLock {
            devices.first { $0.value == storedCurrentID }?.key
        }
    }

    func setCurrentID(_ newID: AudioDeviceID) {
        lock.withLock { storedCurrentID = newID }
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
                    storedCurrentID = newID
                }
            }
        )
    }
}

private final class BluetoothTestEngineFactory: @unchecked Sendable {
    private let lock = NSLock()
    private var engines: [BluetoothTestEngine] = []
    private var starts = 0
    private var storedBoundUIDs: [String?] = []
    let supportsDirectDeviceBinding: Bool

    init(supportsDirectDeviceBinding: Bool = false) {
        self.supportsDirectDeviceBinding = supportsDirectDeviceBinding
    }

    var count: Int { lock.withLock { engines.count } }
    var startCount: Int { lock.withLock { starts } }
    var boundUIDs: [String?] { lock.withLock { storedBoundUIDs } }
    var latest: BluetoothTestEngine { lock.withLock { engines.last! } }

    func makeEngine() -> any AudioCaptureEngine {
        let engine = BluetoothTestEngine(
            supportsDirectDeviceBinding: supportsDirectDeviceBinding,
            onBind: { [self] uid in
                lock.withLock { storedBoundUIDs.append(uid) }
            },
            onStart: { [self] in
                lock.withLock { starts += 1 }
            }
        )
        lock.withLock { engines.append(engine) }
        return engine
    }
}

private final class BluetoothTestEngine: NSObject, AudioCaptureEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var tap: AVAudioNodeTapBlock?
    let supportsDirectDeviceBinding: Bool
    private let onBind: @Sendable (String?) -> Void
    private let onStart: @Sendable () -> Void

    init(
        supportsDirectDeviceBinding: Bool = false,
        onBind: @escaping @Sendable (String?) -> Void = { _ in },
        onStart: @escaping @Sendable () -> Void
    ) {
        self.supportsDirectDeviceBinding = supportsDirectDeviceBinding
        self.onBind = onBind
        self.onStart = onStart
    }

    func bindInputDevice(uniqueID: String?) throws {
        onBind(uniqueID)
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

    func notifyConfigurationChange() {
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: self)
    }
}

private actor EligibilityStubAudioCapture: AudioCapturing {
    nonisolated func currentAudioLevel() -> Float { 0 }
    nonisolated func isInputClipping() -> Bool { false }
    func start(deviceUID: String?, onFirstSample: (@Sendable () -> Void)?, onSamples: (@Sendable ([Float]) -> Void)?) async throws {}
    func stop() async -> [Float] { [] }
    func warmUp(deviceUID: String?) async throws {}
    func coolDown() async {}
}

private actor EligibilityStubTranscriber: Transcribing {
    func initialize() async throws {}
    func transcribe(_ samples: [Float]) async throws -> String { "" }
    func startLiveTranscription(onUpdate: @escaping @Sendable (LiveTranscriptionUpdate) -> Void) async throws -> any LiveTranscriptionSession {
        fatalError("Não esperado neste teste")
    }
}

@MainActor
private final class EligibilityStubTextInserter: TextInserting {
    func insert(_ text: String) async -> Bool { true }
    func copyToClipboard(_ text: String) {}
    func replaceLastPaste(_ newText: String) async -> Bool { true }
}
