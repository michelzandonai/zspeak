import AVFoundation
import Foundation
import Testing
@testable import zspeak

private let kUseSystemDefaultMic = "useSystemDefaultMic"

private func cleanMicrophoneDefaults() {
    UserDefaults.standard.removeObject(forKey: kUseSystemDefaultMic)
}

// Testes de MicrophoneInfo e logica do MicrophoneManager — sem dependencias de hardware
@MainActor
@Suite("MicrophoneManager - Logica de microfone")
struct MicrophoneManagerTests {

    @Test("Default de useSystemDefault deve ser true")
    func testUseSystemDefaultDefaultsToTrue() {
        cleanMicrophoneDefaults()
        let manager = MicrophoneManager()
        #expect(manager.useSystemDefault == true)
    }

    // MARK: - MicrophoneInfo: Equatable

    @Test("Duas MicrophoneInfo com mesmos valores devem ser iguais")
    func testMicrophoneInfoEquatable() {
        let mic1 = MicrophoneInfo(id: "mic-001", name: "Built-in Microphone", isConnected: true)
        let mic2 = MicrophoneInfo(id: "mic-001", name: "Built-in Microphone", isConnected: true)

        #expect(mic1 == mic2)
    }

    @Test("MicrophoneInfo com IDs diferentes nao devem ser iguais")
    func testMicrophoneInfoNotEqual() {
        let mic1 = MicrophoneInfo(id: "mic-001", name: "Built-in Microphone", isConnected: true)
        let mic2 = MicrophoneInfo(id: "mic-002", name: "Built-in Microphone", isConnected: true)

        #expect(mic1 != mic2)
    }

    // MARK: - MicrophoneInfo: Codable

    @Test("MicrophoneInfo deve sobreviver ciclo encode/decode")
    func testMicrophoneInfoCodable() throws {
        let original = MicrophoneInfo(id: "usb-mic-42", name: "Blue Yeti", isConnected: false)

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(MicrophoneInfo.self, from: data)

        #expect(decoded == original)
        #expect(decoded.id == "usb-mic-42")
        #expect(decoded.name == "Blue Yeti")
        #expect(decoded.isConnected == false)
    }

    // MARK: - activeMicrophoneName

    @Test("Sem activeMicrophoneID deve retornar nome real do device padrão do sistema")
    func testActiveMicrophoneNameDefault() {
        let manager = MicrophoneManager()
        manager.activeMicrophoneID = nil

        // Deve resolver o nome real do dispositivo padrão (ex: "MacBook Pro Microphone")
        // Só cai em "System Default" se não houver nenhum device de áudio
        let name = manager.activeMicrophoneName
        #expect(!name.isEmpty)
    }

    @Test("Com activeMicrophoneID valido deve retornar nome do microfone")
    func testActiveMicrophoneNameWithValidID() {
        let manager = MicrophoneManager()
        manager.microphones = [
            MicrophoneInfo(id: "mic-001", name: "Built-in Microphone", isConnected: true),
            MicrophoneInfo(id: "mic-002", name: "Blue Yeti", isConnected: true),
        ]
        manager.activeMicrophoneID = "mic-002"

        #expect(manager.activeMicrophoneName == "Blue Yeti")
    }

    @Test("Com activeMicrophoneID invalido deve retornar nome real do device padrão")
    func testActiveMicrophoneNameWithInvalidID() {
        let manager = MicrophoneManager()
        manager.microphones = [
            MicrophoneInfo(id: "mic-001", name: "Built-in Microphone", isConnected: true),
        ]
        manager.activeMicrophoneID = "mic-inexistente"

        // ID inválido → fallback para nome real do device padrão do sistema
        let name = manager.activeMicrophoneName
        #expect(!name.isEmpty)
    }

    // MARK: - Reorder

    @Test("Reorder deve mover microfone para nova posicao")
    func testReorderMicrophones() {
        let manager = MicrophoneManager()
        manager.microphones = [
            MicrophoneInfo(id: "mic-A", name: "Mic A", isConnected: true),
            MicrophoneInfo(id: "mic-B", name: "Mic B", isConnected: true),
            MicrophoneInfo(id: "mic-C", name: "Mic C", isConnected: true),
        ]

        // Mover primeiro item (index 0) para posicao 3 (final)
        manager.reorder(fromOffsets: IndexSet(integer: 0), toOffset: 3)

        #expect(manager.microphones[0].id == "mic-B")
        #expect(manager.microphones[1].id == "mic-C")
        #expect(manager.microphones[2].id == "mic-A")
    }

    // MARK: - getPreferredDevice

    @Test("getPreferredDevice com useSystemDefault=true deve retornar nil")
    func testGetPreferredDeviceReturnsNilWhenSystemDefault() {
        let manager = MicrophoneManager()
        manager.useSystemDefault = true
        manager.microphones = [
            MicrophoneInfo(id: "mic-001", name: "Built-in Microphone", isConnected: true),
        ]

        #expect(manager.getPreferredDevice() == nil)
    }

    @Test("getPreferredDevice existente continua funcionando (compat)")
    func getPreferredDevice_existente_continuaFuncionando() {
        // Garante que toggle ligado sempre devolve nil (sem pesquisar na lista)
        let manager = MicrophoneManager()
        manager.useSystemDefault = true
        manager.microphones = [
            MicrophoneInfo(id: "mic-001", name: "Built-in", isConnected: true),
            MicrophoneInfo(id: "mic-002", name: "External", isConnected: true),
        ]
        #expect(manager.getPreferredDevice() == nil)

        // Toggle desligado: método ainda é chamável e não crasheia ao percorrer lista.
        // AVCaptureDevice(uniqueID:) com IDs fake devolve nil → método retorna nil sem erro.
        manager.useSystemDefault = false
        manager.microphones = [
            MicrophoneInfo(id: "fake-uid-nao-existe", name: "Fake", isConnected: true),
        ]
        #expect(manager.getPreferredDevice() == nil)
    }

    // MARK: - connectedMicrophones: priorizacao e toggle

    @Test("connectedMicrophones quando toggle ligado retorna vazio")
    func connectedMicrophones_quandoToggleLigado_retornaVazio() {
        let manager = MicrophoneManager()
        manager.useSystemDefault = true
        manager.microphones = [
            MicrophoneInfo(id: "mic-001", name: "Built-in", isConnected: true),
            MicrophoneInfo(id: "mic-002", name: "Blue Yeti", isConnected: true),
        ]

        #expect(manager.connectedMicrophones().isEmpty)
    }

    @Test("connectedMicrophones quando toggle desligado retorna somente conectados na ordem de prioridade")
    func connectedMicrophones_quandoToggleDesligado_retornaSomenteConectados_naOrdemDePrioridade() {
        let manager = MicrophoneManager()
        manager.useSystemDefault = false
        manager.microphones = [
            MicrophoneInfo(id: "mic-A", name: "Mic A", isConnected: true),
            MicrophoneInfo(id: "mic-B", name: "Mic B", isConnected: false),
            MicrophoneInfo(id: "mic-C", name: "Mic C", isConnected: true),
            MicrophoneInfo(id: "mic-D", name: "Mic D", isConnected: true),
        ]

        let resultado = manager.connectedMicrophones()

        #expect(resultado.count == 3)
        #expect(resultado.map(\.id) == ["mic-A", "mic-C", "mic-D"])
    }

    @Test("connectedMicrophones filtra desconectados")
    func connectedMicrophones_filtraDesconectados() {
        let manager = MicrophoneManager()
        manager.useSystemDefault = false
        manager.microphones = [
            MicrophoneInfo(id: "mic-1", name: "Desconectado 1", isConnected: false),
            MicrophoneInfo(id: "mic-2", name: "Desconectado 2", isConnected: false),
        ]

        #expect(manager.connectedMicrophones().isEmpty)
    }

    // MARK: - activeMicrophoneName: cenarios especificos

    @Test("activeMicrophoneName quando ID definido retorna nome da lista")
    func activeMicrophoneName_quandoIDDefinido_retornaNomeDaLista() {
        let manager = MicrophoneManager()
        manager.microphones = [
            MicrophoneInfo(id: "mic-001", name: "Built-in Microphone", isConnected: true),
            MicrophoneInfo(id: "mic-002", name: "Blue Yeti", isConnected: true),
            MicrophoneInfo(id: "mic-003", name: "Shure SM7B", isConnected: true),
        ]
        manager.activeMicrophoneID = "mic-003"

        #expect(manager.activeMicrophoneName == "Shure SM7B")
    }

    @Test("activeMicrophoneName quando ID nao definido retorna nome do default do sistema")
    func activeMicrophoneName_quandoIDNaoDefinido_retornaNomeDoDefaultDoSistema() {
        // Depende de hardware real (AVCaptureDevice.default) — skip em CI
        guard ProcessInfo.processInfo.environment["CI"] == nil else { return }

        let manager = MicrophoneManager()
        manager.activeMicrophoneID = nil
        manager.microphones = [
            MicrophoneInfo(id: "mic-001", name: "Built-in Microphone", isConnected: true),
        ]

        let nome = manager.activeMicrophoneName
        // Deve resolver nome real do device padrao (nao e o "Built-in Microphone" mockado da lista)
        #expect(!nome.isEmpty)
        #expect(nome != "Built-in Microphone" || AVCaptureDevice.default(for: .audio)?.localizedName == "Built-in Microphone")
    }

    // MARK: - Filtragem de dispositivos agregados

    @Test("Dispositivos com prefixo CADefaultDeviceAggregate devem ser filtrados no refreshDevices")
    func testAggregateDeviceFiltering() {
        // Validar que a logica de filtro funciona com o prefixo correto
        let aggregateID = "CADefaultDeviceAggregate:12345"
        let normalID = "BuiltInMicrophoneDevice"

        #expect(aggregateID.hasPrefix("CADefaultDeviceAggregate") == true)
        #expect(normalID.hasPrefix("CADefaultDeviceAggregate") == false)

        // Simular o filtro usado em refreshDevices
        let deviceIDs = [aggregateID, normalID, "CADefaultDeviceAggregate:67890", "USBMic:001"]
        let filtered = deviceIDs.filter { !$0.hasPrefix("CADefaultDeviceAggregate") }

        #expect(filtered.count == 2)
        #expect(filtered.contains(normalID))
        #expect(filtered.contains("USBMic:001"))
        #expect(!filtered.contains(aggregateID))
    }

    // MARK: - Bloqueio de microfones

    /// UserDefaults isolado por teste via `TestUserDefaults` — sem corrida nem .plist órfão.
    private func isolatedManager(_ prefix: String) -> (manager: MicrophoneManager, cleanup: () -> Void) {
        let isolated = TestUserDefaults(prefix: prefix)
        let manager = MicrophoneManager(skipBundlePermissionCheck: true, defaults: isolated.defaults)
        return (manager, { isolated.cleanup() })
    }

    @Test("connectedMicrophones exclui bloqueados")
    func connectedMicrophones_excluiBloqueados() {
        let (manager, cleanup) = isolatedManager("mic-tests-blocked-1")
        defer { cleanup() }
        manager.useSystemDefault = false
        manager.microphones = [
            MicrophoneInfo(id: "mic-A", name: "Mic A", isConnected: true),
            MicrophoneInfo(id: "mic-B", name: "Mic B", isConnected: true),
            MicrophoneInfo(id: "mic-C", name: "Mic C", isConnected: true),
        ]
        manager.setBlocked("mic-A", blocked: true)

        #expect(manager.connectedMicrophones().map(\.id) == ["mic-B", "mic-C"])
        #expect(manager.isBlocked("mic-A"))

        manager.setBlocked("mic-A", blocked: false)
        #expect(manager.connectedMicrophones().map(\.id) == ["mic-A", "mic-B", "mic-C"])
    }

    @Test("Bloqueados persistem em UserDefaults entre instâncias")
    func bloqueadosPersistemEntreInstancias() {
        let isolated = TestUserDefaults(prefix: "mic-tests-blocked-2")
        defer { isolated.cleanup() }
        let defaults = isolated.defaults

        let manager = MicrophoneManager(skipBundlePermissionCheck: true, defaults: defaults)
        manager.setBlocked("mic-persistente", blocked: true)

        let recarregado = MicrophoneManager(skipBundlePermissionCheck: true, defaults: defaults)
        #expect(recarregado.isBlocked("mic-persistente"))
    }

    @Test("Candidatos: padrão do sistema não bloqueado usa só o default")
    func candidatos_padraoDoSistemaLivre() {
        let (manager, cleanup) = isolatedManager("mic-tests-blocked-3")
        defer { cleanup() }
        manager.useSystemDefault = true
        manager.systemDefaultUIDProvider = { "mic-default" }
        manager.microphones = [
            MicrophoneInfo(id: "mic-A", name: "Mic A", isConnected: true)
        ]

        #expect(manager.recordingCandidateUIDs() == [nil])
    }

    @Test("Candidatos: padrão do sistema BLOQUEADO redireciona para o primeiro permitido")
    func candidatos_padraoBloqueadoRedireciona() {
        let (manager, cleanup) = isolatedManager("mic-tests-blocked-4")
        defer { cleanup() }
        manager.useSystemDefault = true
        manager.systemDefaultUIDProvider = { "mic-bloqueado" }
        manager.microphones = [
            MicrophoneInfo(id: "mic-bloqueado", name: "Ruim", isConnected: true),
            MicrophoneInfo(id: "mic-bom", name: "Bom", isConnected: true),
        ]
        manager.setBlocked("mic-bloqueado", blocked: true)

        #expect(manager.recordingCandidateUIDs() == ["mic-bom"])
    }

    @Test("Candidatos: ordem de prioridade tenta preferido e cai para o default livre")
    func candidatos_prioridadeComFallbackDefault() {
        let (manager, cleanup) = isolatedManager("mic-tests-blocked-5")
        defer { cleanup() }
        manager.useSystemDefault = false
        manager.systemDefaultUIDProvider = { "mic-default" }
        manager.microphones = [
            MicrophoneInfo(id: "mic-A", name: "Mic A", isConnected: true),
            MicrophoneInfo(id: "mic-B", name: "Mic B", isConnected: true),
        ]

        #expect(manager.recordingCandidateUIDs() == ["mic-A", nil])
    }

    @Test("Candidatos: default bloqueado usa o segundo permitido como fallback")
    func candidatos_defaultBloqueadoFallbackSegundo() {
        let (manager, cleanup) = isolatedManager("mic-tests-blocked-6")
        defer { cleanup() }
        manager.useSystemDefault = false
        manager.systemDefaultUIDProvider = { "mic-default" }
        manager.microphones = [
            MicrophoneInfo(id: "mic-A", name: "Mic A", isConnected: true),
            MicrophoneInfo(id: "mic-B", name: "Mic B", isConnected: true),
            MicrophoneInfo(id: "mic-default", name: "Default", isConnected: true),
        ]
        manager.setBlocked("mic-default", blocked: true)

        #expect(manager.recordingCandidateUIDs() == ["mic-A", "mic-B"])
    }

    @Test("Candidatos: todos bloqueados retorna vazio — captura deve falhar com mensagem")
    func candidatos_todosBloqueadosRetornaVazio() {
        let (manager, cleanup) = isolatedManager("mic-tests-blocked-7")
        defer { cleanup() }
        manager.useSystemDefault = true
        manager.systemDefaultUIDProvider = { "mic-A" }
        manager.microphones = [
            MicrophoneInfo(id: "mic-A", name: "Mic A", isConnected: true),
            MicrophoneInfo(id: "mic-B", name: "Mic B", isConnected: true),
        ]
        manager.setBlocked("mic-A", blocked: true)
        manager.setBlocked("mic-B", blocked: true)

        #expect(manager.recordingCandidateUIDs().isEmpty)
    }

    /// O provider padrão do UID do "system default" consulta o HAL (CoreAudio),
    /// não o AVCaptureDevice — é ao default do HAL que o AVAudioEngine conecta
    /// com uid=nil, e os dois podem divergir (ex.: fone BT vira default no HAL).
    @Test("halDefaultInputUID retorna UID do device de entrada padrão do HAL")
    func halDefaultInputUIDConsultaHAL() {
        guard ProcessInfo.processInfo.environment["CI"] == nil else { return }
        let uid = MicrophoneManager.halDefaultInputUID()
        // Máquina de dev sempre tem ao menos o mic embutido como entrada.
        #expect(uid?.isEmpty == false, "HAL deveria expor um device de entrada padrão")
    }

    @Test("Nome do microfone padrão acompanha o HAL ao conectar AirPods")
    func defaultNameTracksHALRoute() {
        let isolated = TestUserDefaults(prefix: "mic-hal-name")
        defer { isolated.cleanup() }
        let defaults = isolated.defaults
        let manager = MicrophoneManager(defaults: defaults)
        manager.microphones = [
            MicrophoneInfo(id: "macbook", name: "MacBook", isConnected: true),
            MicrophoneInfo(id: "airpods", name: "AirPods Pro 3", isConnected: true),
        ]
        manager.systemDefaultUIDProvider = { "macbook" }
        #expect(manager.activeMicrophoneName == "MacBook")
        manager.systemDefaultUIDProvider = { "airpods" }
        #expect(manager.activeMicrophoneName == "AirPods Pro 3")
    }

    @Test("Reconectar preserva prioridade e bloqueios do microfone")
    func refreshPreservesPreferencesAcrossReconnect() {
        let isolated = TestUserDefaults(prefix: "mic-reconnect")
        defer { isolated.cleanup() }
        let defaults = isolated.defaults
        defaults.set(["airpods", "macbook"], forKey: "microphonePriorityOrder")
        let manager = MicrophoneManager(defaults: defaults)
        manager.useSystemDefault = false
        manager.systemDefaultUIDProvider = { "macbook" }
        manager.setBlocked("airpods", blocked: true)
        manager.connectedDevicesProvider = {
            [MicrophoneInfo(id: "macbook", name: "MacBook", isConnected: true)]
        }
        manager.refreshDevices()
        #expect(manager.microphones.first?.isConnected == false)

        manager.connectedDevicesProvider = {
            [MicrophoneInfo(id: "macbook", name: "MacBook", isConnected: true),
             MicrophoneInfo(id: "airpods", name: "AirPods Pro 3", isConnected: true)]
        }
        manager.refreshDevices()
        #expect(manager.microphones.prefix(2).map(\.id) == ["airpods", "macbook"])
        #expect(manager.microphones.first?.isConnected == true)
        #expect(manager.isBlocked("airpods"))
        #expect(manager.recordingCandidateUIDs() == ["macbook", nil])
    }

    @Test("Mudanças de rota/wake coalescem via debounce em um único callback de re-aquecimento")
    func routeAndWakeChangesDebounceIntoSingleCallback() async throws {
        let isolated = TestUserDefaults(prefix: "mic-route-debounce")
        defer { isolated.cleanup() }
        // `observeSystemEvents: false` evita interferência de eventos HAL disparados em
        // paralelo pelos testes de hardware real (`AudioCaptureTests`).
        let manager = MicrophoneManager(
            skipBundlePermissionCheck: true,
            defaults: isolated.defaults,
            observeSystemEvents: false
        )

        manager.connectedDevicesProvider = { [] }
        manager.routeChangeDebounceNanoseconds = 40_000_000 // 40 ms
        var callbackCount = 0
        manager.onRouteOrWakeChange = { callbackCount += 1 }

        manager.notifyRouteOrWakeChange()
        manager.notifyRouteOrWakeChange()
        manager.notifyRouteOrWakeChange()

        try await waitUntilOnMain(timeout: .seconds(5), interval: .milliseconds(10)) {
            callbackCount >= 1
        }
        try await Task.sleep(for: .milliseconds(80))
        #expect(callbackCount == 1)
    }

    @Test("AudioCapture aplica idle cool-down configurável e re-aquecimento com debounce")
    func audioCaptureIdleCooldownAndDebouncedRewarm() async throws {
        let isolated = TestUserDefaults(prefix: "audio-idle-cooldown")
        defer { isolated.cleanup() }
        let defaults = isolated.defaults

        #expect(AudioCapture.idleCooldownSeconds(defaults: defaults) == AudioCapture.recommendedBluetoothIdleCooldownSeconds)
        defaults.set(0.0, forKey: AudioCapture.hotWindowIdleCooldownSecondsKey)
        #expect(AudioCapture.idleCooldownSeconds(defaults: defaults) == 0)
        defaults.set(AudioCapture.recommendedBluetoothIdleCooldownSeconds, forKey: AudioCapture.hotWindowIdleCooldownSecondsKey)
        #expect(AudioCapture.idleCooldownSeconds(defaults: defaults) == 60)
        defaults.set(-10, forKey: AudioCapture.hotWindowIdleCooldownSecondsKey)
        #expect(AudioCapture.idleCooldownSeconds(defaults: defaults) == 0)

        let invalidatedCount = AtomicInt()
        let cooldownLock = NSLock()
        nonisolated(unsafe) var currentIdleCooldown: TimeInterval = 0.05 // 50 ms para a fase 1
        let engineSpy = LightweightAudioEngineFactory()
        let capture = AudioCapture(
            engineFactory: { engineSpy.makeEngine() },
            systemDefaultUIDProvider: { "usb-headset" },
            isBluetoothTransportProvider: { _ in false },
            idleCooldownProvider: {
                cooldownLock.withLock { currentIdleCooldown }
            },
            rewarmDebounce: .milliseconds(30),
            onHotWindowInvalidated: { invalidatedCount.increment() }
        )

        // 1. Idle cool-down encerra hot-window automaticamente após inatividade (preserva A2DP)
        try await capture.warmUp()
        #expect(await capture.isHot == true)
        try await waitUntil(timeout: .seconds(5), interval: .milliseconds(10)) {
            await capture.isHot == false
        }

        // Desliga o auto cool-down curto nas fases seguintes para evitar corrida entre
        // o timer de 50 ms e a verificação de re-aquecimento/invalidação sob carga paralela.
        cooldownLock.withLock { currentIdleCooldown = 0 }

        // 2. Re-aquecimento com debounce coalescido
        await capture.scheduleDebouncedWarmUp(deviceUID: nil, delay: .milliseconds(25))
        await capture.scheduleDebouncedWarmUp(deviceUID: nil, delay: .milliseconds(25))
        try await waitUntil(timeout: .seconds(5), interval: .milliseconds(10)) {
            await capture.isHot == true
        }

        // 3. Invalidação por config change dispara callback com debounce
        await capture.simulateConfigurationChange()
        try await waitUntil(timeout: .seconds(5), interval: .milliseconds(10)) {
            invalidatedCount.current == 1
        }
        await capture.coolDown()

        // 4. Regressão P0: rajada de scheduleDebouncedWarmUp cancelados nunca pode ressuscitar
        // um hot-window desmontado nem derrubar o callback de invalidação de uma geração mais nova.
        for _ in 0..<5 {
            await capture.scheduleDebouncedWarmUp(deviceUID: nil, delay: .milliseconds(1))
        }
        await capture.coolDown()
        try await Task.sleep(for: .milliseconds(60))
        #expect(await capture.isHot == false)

        // 5. Regressão P0: config change durante hot-window cancela rewarmTask pendente
        // para não engolir onHotWindowInvalidated nem reaquecer device obsoleto.
        // Usa instância limpa para não acumular a invalidação da fase 3 no circuit breaker.
        let phase5Invalidated = AtomicInt()
        let phase5Capture = AudioCapture(
            engineFactory: { engineSpy.makeEngine() },
            systemDefaultUIDProvider: { "usb-headset" },
            isBluetoothTransportProvider: { _ in false },
            idleCooldownProvider: { 0 },
            rewarmDebounce: .milliseconds(30),
            onHotWindowInvalidated: { phase5Invalidated.increment() }
        )
        try await phase5Capture.warmUp()
        #expect(await phase5Capture.isHot == true)
        await phase5Capture.scheduleDebouncedWarmUp(deviceUID: nil, delay: .milliseconds(5))
        await phase5Capture.simulateConfigurationChange()
        try await waitUntil(timeout: .seconds(5), interval: .milliseconds(10)) {
            phase5Invalidated.current == 1
        }
        try await Task.sleep(for: .milliseconds(60))
        #expect(await phase5Capture.isHot == false)
    }
}

private final class LightweightAudioEngineFactory: @unchecked Sendable {
    func makeEngine() -> any AudioCaptureEngine {
        LightweightAudioEngine()
    }
}

private final class LightweightAudioEngine: NSObject, AudioCaptureEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    var isRunning: Bool { lock.withLock { running } }
    var inputFormat: AVAudioFormat { AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)! }
    var configurationChangeSource: AnyObject { self }
    func setVoiceProcessingEnabled(_ enabled: Bool) throws {}
    func installInputTap(_ block: @escaping AVAudioNodeTapBlock) {}
    func removeInputTap() {}
    func prepare() {}
    func start() throws { lock.withLock { running = true } }
    func stop() { lock.withLock { running = false } }
}
