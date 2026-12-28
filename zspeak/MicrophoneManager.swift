import AVFoundation
import AppKit
import CoreAudio
import os.log

private let logger = Logger(subsystem: "com.zspeak", category: "MicrophoneManager")

struct MicrophoneInfo: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let name: String
    var isConnected: Bool
}

enum MicrophonePermissionState: Equatable {
    case unavailable
    case notDetermined
    case denied
    case restricted
    case authorized

    init(status: AVAuthorizationStatus, hasUsageDescription: Bool) {
        guard hasUsageDescription else {
            self = .unavailable
            return
        }

        switch status {
        case .notDetermined:
            self = .notDetermined
        case .denied:
            self = .denied
        case .restricted:
            self = .restricted
        case .authorized:
            self = .authorized
        @unknown default:
            self = .denied
        }
    }

    var isGranted: Bool {
        self == .authorized
    }
}

@Observable
@MainActor
final class MicrophoneManager {

    // MARK: - Public properties

    var microphones: [MicrophoneInfo] = []
    var useSystemDefault: Bool {
        didSet {
            defaults.set(useSystemDefault, forKey: "useSystemDefaultMic")
        }
    }
    /// Quando ativo (padrão), se o microfone padrão do macOS for Bluetooth,
    /// prefere o microfone físico local (embutido/USB) para evitar que os fones
    /// saiam de A2DP 48 kHz estéreo e reduzir a latência de início (~0 ms).
    var preferLocalMicrophoneOverBluetooth: Bool {
        didSet {
            defaults.set(preferLocalMicrophoneOverBluetooth, forKey: Self.preferLocalMicrophoneOverBluetoothKey)
        }
    }
    /// Microfones BLOQUEADOS: nunca são usados — nem como preferido, nem como
    /// fallback, nem quando são o padrão do sistema (a captura redireciona
    /// para o primeiro permitido).
    var blockedMicrophoneIDs: Set<String> {
        didSet {
            defaults.set(Array(blockedMicrophoneIDs).sorted(), forKey: Self.blockedIDsKey)
        }
    }
    var activeMicrophoneID: String?
    var permissionState: MicrophonePermissionState
    /// Injetável: a permissão real depende do processo que roda os testes.
    @ObservationIgnored
    var authorizationStatusProvider: () -> AVAuthorizationStatus = { AVCaptureDevice.authorizationStatus(for: .audio) }
    private let skipBundlePermissionCheck: Bool
    /// Injetável para testes isolarem persistência (evita corrida entre testes
    /// paralelos escrevendo no `.standard` e vazamento para o app real).
    @ObservationIgnored
    private let defaults: UserDefaults

    static let blockedIDsKey = "blockedMicrophoneIDs"
    static let preferLocalMicrophoneOverBluetoothKey = "preferLocalMicrophoneOverBluetooth"

    /// Seam testável do UID do device padrão do sistema (xctest headless pode
    /// não expor AVCaptureDevice). Consulta o HAL primeiro: é ao default do HAL
    /// que o AVAudioEngine conecta com uid=nil — `AVCaptureDevice.default` pode
    /// divergir dele (ex.: mic Bluetooth vira default no HAL sem refletir ali),
    /// e o bloqueio precisa valer para o device que será usado de fato.
    @ObservationIgnored
    var systemDefaultUIDProvider: () -> String? = {
        MicrophoneManager.halDefaultInputUID() ?? AVCaptureDevice.default(for: .audio)?.uniqueID
    }

    /// Seam testável para identificar transporte Bluetooth sem depender do HAL real.
    @ObservationIgnored
    var isBluetoothTransportProvider: @Sendable (String) -> Bool = {
        MicrophoneManager.isBluetoothTransport(deviceUID: $0)
    }

    /// Seam testável para identificar microfones físicos locais (embutido/USB/etc.),
    /// excluindo Bluetooth, virtuais (Teams) e Continuity/iPhone.
    @ObservationIgnored
    var isLocalMicrophoneProvider: @Sendable (String) -> Bool = {
        MicrophoneManager.isLocalPhysicalMicrophone(deviceUID: $0)
    }

    @ObservationIgnored
    private var usesCustomConnectedDevicesProvider = false

    @ObservationIgnored
    var connectedDevicesProvider: () -> [MicrophoneInfo] = {
        MicrophoneManager.discoverConnectedDevices()
    } {
        didSet { usesCustomConnectedDevicesProvider = true }
    }

    nonisolated private static func discoverConnectedDevices() -> [MicrophoneInfo] {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified
        )
        return session.devices.map {
            MicrophoneInfo(id: $0.uniqueID, name: $0.localizedName, isConnected: true)
        }
    }

    /// UID do device de entrada padrão do HAL (CoreAudio), ou nil se a consulta
    /// falhar (ex.: nenhum device de entrada).
    nonisolated static func halDefaultInputUID() -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
        ) == noErr, deviceID != kAudioObjectUnknown else { return nil }

        var uidAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var uidRef: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &uidRef) { pointer in
            AudioObjectGetPropertyData(deviceID, &uidAddress, 0, nil, &uidSize, pointer)
        }
        // kAudioDevicePropertyDeviceUID entrega CFString retido (+1); takeRetainedValue evita vazamento.
        guard status == noErr, let cfUID = uidRef?.takeRetainedValue() else { return nil }
        let result = cfUID as String
        return result.isEmpty ? nil : result
    }

    // Tokens dos observers de NotificationCenter — removidos no deinit para evitar
    // callbacks em instâncias liberadas durante testes (onde várias instâncias são
    // criadas e descartadas em sequência).
    //
    // `@ObservationIgnored` evita que o macro @Observable injete tracking numa
    // property puramente interna. `nonisolated(unsafe)` é necessário porque em
    // Swift 6 o deinit de classe @MainActor é não-isolado; o acesso é seguro porque
    // escritas só ocorrem no init/observe* (main actor) e a leitura no deinit só
    // roda quando nenhuma outra referência existe.
    /// Callback disparado imediatamente (antes do debounce de 400 ms) quando o
    /// microfone padrão de entrada muda ou passa a ser Bluetooth. Permite
    /// desmontar o hot-window imediatamente sem migrar o engine ocioso para BT.
    @ObservationIgnored
    var onImmediateRouteChange: (@MainActor () -> Void)?

    /// Callback disparado com debounce após mudanças de rota HAL, conexão/desconexão
    /// de microfone ou wake do sistema. Permite re-aquecer o hot-window respeitando
    /// bloqueios e preferências atuais.
    @ObservationIgnored
    var onRouteOrWakeChange: (@MainActor () -> Void)?

    /// Janela de debounce para coalescer rajadas de eventos HAL/AVCapture/wake.
    @ObservationIgnored
    var routeChangeDebounceNanoseconds: UInt64 = 400_000_000

    @ObservationIgnored
    private var lastObservedDefaultInputUID: String?

    @ObservationIgnored
    private nonisolated(unsafe) var routeChangeDebounceTask: Task<Void, Never>?

    @ObservationIgnored
    private nonisolated(unsafe) var deviceRefreshTask: Task<Void, Never>?

    /// Consulta CoreAudio para identificar se o dispositivo usa transporte Bluetooth
    /// (útil para recomendar ou aplicar idle cool-down preservando áudio A2DP).
    nonisolated static func isBluetoothTransport(deviceUID: String) -> Bool {
        guard let info = transportInfo(deviceUID: deviceUID) else { return false }
        return info.transport == kAudioDeviceTransportTypeBluetooth
            || info.transport == kAudioDeviceTransportTypeBluetoothLE
    }

    /// True apenas para microfones físicos locais com canais de entrada (embutido, USB,
    /// Thunderbolt, PCI, FireWire ou AVB). Exclui Bluetooth, dispositivos virtuais e Continuity.
    nonisolated static func isLocalPhysicalMicrophone(deviceUID: String) -> Bool {
        guard let info = transportInfo(deviceUID: deviceUID) else { return false }
        guard hasInputChannels(deviceID: info.deviceID) else { return false }
        switch info.transport {
        case kAudioDeviceTransportTypeBuiltIn,
             kAudioDeviceTransportTypeUSB,
             kAudioDeviceTransportTypeThunderbolt,
             kAudioDeviceTransportTypePCI,
             kAudioDeviceTransportTypeFireWire,
             kAudioDeviceTransportTypeAVB:
            return true
        default:
            return false
        }
    }

    private nonisolated static func transportInfo(deviceUID: String) -> (deviceID: AudioDeviceID, transport: UInt32)? {
        var devicesAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &devicesAddress, 0, nil, &dataSize
        ) == noErr, dataSize > 0 else { return nil }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &devicesAddress, 0, nil, &dataSize, &devices
        ) == noErr else { return nil }

        for deviceID in devices {
            var uidRef: Unmanaged<CFString>?
            var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var uidAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceUID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let uidStatus = withUnsafeMutablePointer(to: &uidRef) { ptr in
                AudioObjectGetPropertyData(deviceID, &uidAddress, 0, nil, &uidSize, ptr)
            }
            // kAudioDevicePropertyDeviceUID entrega CFString retido (+1); takeRetainedValue evita vazamento.
            guard uidStatus == noErr, let cfUID = uidRef?.takeRetainedValue(),
                  (cfUID as String) == deviceUID else { continue }

            var transport: UInt32 = 0
            var transportSize = UInt32(MemoryLayout<UInt32>.size)
            var transportAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyTransportType,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            guard AudioObjectGetPropertyData(
                deviceID, &transportAddress, 0, nil, &transportSize, &transport
            ) == noErr else { return nil }
            return (deviceID, transport)
        }
        return nil
    }

    private nonisolated static func hasInputChannels(deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize) == noErr,
              dataSize >= UInt32(MemoryLayout<AudioBufferList>.size) else { return false }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, raw) == noErr else {
            return false
        }
        let bufferList = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return bufferList.contains { $0.mNumberChannels > 0 }
    }

    @ObservationIgnored
    private nonisolated(unsafe) var observerTokens: [NSObjectProtocol] = []

    @ObservationIgnored
    private nonisolated(unsafe) var workspaceObserverTokens: [NSObjectProtocol] = []

    @ObservationIgnored
    private nonisolated(unsafe) var halListeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    // Fonte de verdade do nome do microfone mostrado no overlay durante a gravação.
    // Se `activeMicrophoneID` está setado (device específico em uso), resolve pela lista.
    // Caso contrário (toggle "System Default" ligado OU fallback), devolve o nome real do
    // device padrão do sistema via AVCaptureDevice.default. Só cai na string genérica
    // "System Default" se o sistema não expuser nenhum device de áudio.
    var activeMicrophoneName: String {
        if let id = activeMicrophoneID,
           let mic = microphones.first(where: { $0.id == id }) {
            return mic.name
        }
        if let defaultUID = systemDefaultUIDProvider(),
           let microphone = microphones.first(where: { $0.id == defaultUID && $0.isConnected }) {
            return microphone.name
        }
        return AVCaptureDevice.default(for: .audio)?.localizedName ?? "System Default"
    }

    /// Lista de microfones conectados em ordem de prioridade.
    /// - Retorna array vazio quando `useSystemDefault == true` (sinaliza ao chamador
    ///   que deve usar o device padrão do sistema em vez de escolher da lista).
    /// - Caso contrário, devolve somente os `microphones` com `isConnected == true`
    ///   e NÃO bloqueados, na ordem salva em UserDefaults.
    func connectedMicrophones() -> [MicrophoneInfo] {
        guard !useSystemDefault else { return [] }
        return microphones.filter { $0.isConnected && !blockedMicrophoneIDs.contains($0.id) }
    }

    func isBlocked(_ id: String) -> Bool {
        blockedMicrophoneIDs.contains(id)
    }

    func setBlocked(_ id: String, blocked: Bool) {
        if blocked {
            blockedMicrophoneIDs.insert(id)
        } else {
            blockedMicrophoneIDs.remove(id)
        }
    }

    /// Candidatos de captura para a próxima gravação, na ordem de tentativa
    /// (máx. 2 — cada retry custa 100–300 ms de engine.start()). `nil` = device
    /// padrão do sistema. Lista VAZIA = nenhum microfone permitido (todos
    /// bloqueados/desconectados) — o chamador deve falhar com mensagem clara.
    ///
    /// Regras:
    /// - Padrão do sistema em uso e não bloqueado → [default].
    /// - Padrão do sistema em uso mas BLOQUEADO → redireciona para o primeiro
    ///   conectado permitido (explícito, nunca o default).
    /// - Ordem de prioridade: preferido permitido + fallback (default se não
    ///   bloqueado; senão o próximo permitido da lista).
    func recordingCandidateUIDs() -> [String?] {
        let defaultUID = systemDefaultUIDProvider()
        let defaultBlocked = defaultUID.map { blockedMicrophoneIDs.contains($0) } ?? false
        let allowedConnected = microphones.filter {
            $0.isConnected && !blockedMicrophoneIDs.contains($0.id)
        }

        if useSystemDefault {
            if !defaultBlocked {
                let defaultIsBluetooth = defaultUID.map { isBluetoothTransportProvider($0) } ?? false
                if preferLocalMicrophoneOverBluetooth, defaultIsBluetooth,
                   let localMic = firstAllowedLocalMicrophone(in: allowedConnected) {
                    return [localMic.id, nil]
                }
                return [nil]
            }
            return allowedConnected.prefix(1).map { $0.id as String? }
        }

        var candidates: [String?] = []
        if let preferred = allowedConnected.first?.id {
            candidates.append(preferred)
        }
        if !defaultBlocked {
            candidates.append(nil)
        } else if allowedConnected.count > 1 {
            candidates.append(allowedConnected[1].id)
        }
        return candidates
    }

    /// Indica se o início da gravação pode usar diretamente o candidato atual sem
    /// enumerar dispositivos via `AVCaptureDevice` (evita bloquear a Main Thread no hotkey).
    func canStartWithSystemDefaultWithoutRefresh() -> Bool {
        guard useSystemDefault else { return false }
        guard let defaultUID = systemDefaultUIDProvider() else { return true }
        guard !blockedMicrophoneIDs.contains(defaultUID) else { return false }
        if preferLocalMicrophoneOverBluetooth, isBluetoothTransportProvider(defaultUID) {
            let allowedConnected = microphones.filter {
                $0.isConnected && !blockedMicrophoneIDs.contains($0.id)
            }
            return firstAllowedLocalMicrophone(in: allowedConnected) != nil
        }
        return true
    }

    private func firstAllowedLocalMicrophone(in allowedConnected: [MicrophoneInfo]) -> MicrophoneInfo? {
        allowedConnected.first {
            !isBluetoothTransportProvider($0.id) && isLocalMicrophoneProvider($0.id)
        }
    }

    var isPermissionGranted: Bool {
        permissionState.isGranted
    }

    // MARK: - Init

    init(
        skipBundlePermissionCheck: Bool = false,
        defaults: UserDefaults = .standard,
        observeSystemEvents: Bool = true
    ) {
        self.skipBundlePermissionCheck = skipBundlePermissionCheck
        self.defaults = defaults
        let defaultKey = "useSystemDefaultMic"
        if defaults.object(forKey: defaultKey) != nil {
            self.useSystemDefault = defaults.bool(forKey: defaultKey)
        } else {
            self.useSystemDefault = true
        }
        if defaults.object(forKey: Self.preferLocalMicrophoneOverBluetoothKey) != nil {
            self.preferLocalMicrophoneOverBluetooth = defaults.bool(forKey: Self.preferLocalMicrophoneOverBluetoothKey)
        } else {
            self.preferLocalMicrophoneOverBluetooth = true
        }
        self.blockedMicrophoneIDs = Set(
            defaults.stringArray(forKey: Self.blockedIDsKey) ?? []
        )
        self.permissionState = .notDetermined
        refreshPermissionState()
        refreshDevices()
        if observeSystemEvents {
            lastObservedDefaultInputUID = systemDefaultUIDProvider()
            observeDeviceChanges()
            observeSystemWake()
            observeAppActivation()
        }
    }

    deinit {
        routeChangeDebounceTask?.cancel()
        deviceRefreshTask?.cancel()
        // Remove observers registrados por self para evitar callbacks após liberação.
        // Os closures usam [weak self] e o Task { @MainActor in ... } faz hop para a
        // main thread — aqui só invalidamos a subscrição.
        let center = NotificationCenter.default
        for token in observerTokens {
            center.removeObserver(token)
        }
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for token in workspaceObserverTokens {
            workspaceCenter.removeObserver(token)
        }
        for (storedAddress, listener) in halListeners {
            var address = storedAddress
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &address, .main, listener
            )
        }
    }

    // MARK: - Public methods

    func reorder(fromOffsets source: IndexSet, toOffset destination: Int) {
        microphones.move(fromOffsets: source, toOffset: destination)
        savePriorityOrder()
    }

    func refreshDevices() {
        applyConnectedDevices(connectedDevicesProvider())
    }

    /// Atualiza a lista de dispositivos rodando a descoberta `AVCaptureDevice` fora
    /// da `@MainActor` em produção (preserva provider síncrono injetado em testes).
    func refreshDevicesAsync() async {
        if usesCustomConnectedDevicesProvider {
            refreshDevices()
            return
        }
        let discovered = await Task.detached(priority: .userInitiated) {
            MicrophoneManager.discoverConnectedDevices()
        }.value
        applyConnectedDevices(discovered)
    }

    private func applyConnectedDevices(_ rawDevices: [MicrophoneInfo]) {
        // Filtra dispositivos agregados internos do CoreAudio (criados por Teams, Zoom, etc.)
        let connectedDevices = rawDevices.filter { device in
            device.isConnected && !device.id.hasPrefix("CADefaultDeviceAggregate")
        }

        let savedOrder = defaults.stringArray(forKey: "microphonePriorityOrder") ?? []

        // Build ordered list: saved order first, then new devices
        var ordered: [MicrophoneInfo] = []
        var seen = Set<String>()

        // Existing items in saved priority order
        for id in savedOrder {
            seen.insert(id)
            if let device = connectedDevices.first(where: { $0.id == id }) {
                ordered.append(device)
            } else {
                // Keep disconnected devices from saved order
                let existingName = microphones.first(where: { $0.id == id })?.name ?? id
                ordered.append(MicrophoneInfo(id: id, name: existingName, isConnected: false))
            }
        }

        // New devices not in saved order — append at end
        for device in connectedDevices where !seen.contains(device.id) {
            ordered.append(device)
        }

        if microphones != ordered {
            microphones = ordered
        }
        savePriorityOrder()
    }

    func refreshPermissionState() {
        permissionState = MicrophonePermissionState(
            status: authorizationStatusProvider(),
            hasUsageDescription: hasMicrophoneUsageDescription
        )
    }

    func requestPermissionIfNeeded() async -> Bool {
        refreshPermissionState()

        switch permissionState {
        case .authorized:
            return true
        case .unavailable, .denied, .restricted:
            return false
        case .notDetermined:
            let granted = await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
            refreshPermissionState()
            if granted {
                refreshDevices()
            }
            return granted
        }
    }

    func openSystemSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Retorna o primeiro `AVCaptureDevice` na ordem de prioridade, ou `nil` se
    /// `useSystemDefault == true` (caller deve usar o default do sistema).
    ///
    /// Não é mais usado no app real — o pipeline de captura itera `connectedMicrophones()`
    /// diretamente em `AppState.startRecording` e troca o default do HAL via
    /// `AudioCapture.overrideSystemDefaultInput`. Mantido apenas para não quebrar testes
    /// legados em `Tests/MicrophoneManagerTests.swift`.
    @available(*, deprecated, message: "Use connectedMicrophones() + AudioCapture.overrideSystemDefaultInput")
    func getPreferredDevice() -> AVCaptureDevice? {
        guard !useSystemDefault else {
            logger.debug("getPreferredDevice: useSystemDefault=true → usando device padrão do sistema")
            return nil
        }
        for mic in microphones {
            guard mic.isConnected else {
                logger.debug("getPreferredDevice: pulando mic desconectado id=\(mic.id, privacy: .public) nome=\(mic.name, privacy: .public)")
                continue
            }
            if let device = AVCaptureDevice(uniqueID: mic.id) {
                logger.debug("getPreferredDevice: escolhido id=\(mic.id, privacy: .public) nome=\(mic.name, privacy: .public)")
                return device
            } else {
                logger.debug("getPreferredDevice: AVCaptureDevice(uniqueID:) retornou nil para id=\(mic.id, privacy: .public) nome=\(mic.name, privacy: .public)")
            }
        }
        logger.debug("getPreferredDevice: nenhum mic da lista disponível → fallback para system default")
        return nil
    }

    // MARK: - Private

    private func savePriorityOrder() {
        let ids = microphones.map(\.id)
        // Evita disparo espúrio de UserDefaults.didChangeNotification (que aciona CloudSyncManager).
        guard defaults.stringArray(forKey: "microphonePriorityOrder") != ids else { return }
        defaults.set(ids, forKey: "microphonePriorityOrder")
    }

    /// Em builds SwiftPM executáveis, o bundle costuma não carregar o Info.plist do app.
    /// Nesse caso, pedir acesso ao microfone pode encerrar o processo; tratamos como indisponível.
    private var hasMicrophoneUsageDescription: Bool {
        if skipBundlePermissionCheck {
            return true
        }

        guard let usage = Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") as? String else {
            return false
        }
        return !usage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Atualiza a lista de dispositivos e agenda notificação com debounce para
    /// re-aquecer o hot-window após mudanças de rota/configuração/wake.
    /// Quando o microfone padrão muda ou vira Bluetooth, dispara `onImmediateRouteChange`
    /// antes do debounce para desmontar o hot-window imediatamente.
    func notifyRouteOrWakeChange(defaultInputChanged: Bool = false) {
        let currentDefaultUID = systemDefaultUIDProvider()
        let defaultChanged = defaultInputChanged || currentDefaultUID != lastObservedDefaultInputUID
        lastObservedDefaultInputUID = currentDefaultUID
        let isBluetoothDefault = currentDefaultUID.map { isBluetoothTransportProvider($0) } ?? false

        if defaultChanged || isBluetoothDefault {
            onImmediateRouteChange?()
        }

        if usesCustomConnectedDevicesProvider {
            refreshDevices()
        } else {
            deviceRefreshTask?.cancel()
            deviceRefreshTask = Task { @MainActor [weak self] in
                await self?.refreshDevicesAsync()
            }
        }
        guard onRouteOrWakeChange != nil else { return }
        routeChangeDebounceTask?.cancel()
        let debounceNs = routeChangeDebounceNanoseconds
        routeChangeDebounceTask = Task { @MainActor [weak self] in
            if debounceNs > 0 {
                do {
                    try await Task.sleep(nanoseconds: debounceNs)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, let self else { return }
            self.routeChangeDebounceTask = nil
            self.onRouteOrWakeChange?()
        }
    }

    private func observeDeviceChanges() {
        // Trocas de padrão no HAL podem ocorrer sem connect/disconnect do
        // AVCaptureDevice (AirPods auto-switch ou detecção de ouvido).
        for selector in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDevices] {
            var address = AudioObjectPropertyAddress(
                mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let isDefaultInputSelector = selector == kAudioHardwarePropertyDefaultInputDevice
            let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.notifyRouteOrWakeChange(defaultInputChanged: isDefaultInputSelector)
                    }
                } else {
                    Task { @MainActor in
                        self?.notifyRouteOrWakeChange(defaultInputChanged: isDefaultInputSelector)
                    }
                }
            }
            let status = AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &address, .main, listener
            )
            if status == noErr {
                halListeners.append((address, listener))
            } else {
                logger.error("Não foi possível observar troca de microfone no HAL: \(status)")
            }
        }
        let center = NotificationCenter.default

        let connectedToken = center.addObserver(
            forName: .AVCaptureDeviceWasConnected,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.notifyRouteOrWakeChange()
            }
        }
        observerTokens.append(connectedToken)

        let disconnectedToken = center.addObserver(
            forName: .AVCaptureDeviceWasDisconnected,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.notifyRouteOrWakeChange()
            }
        }
        observerTokens.append(disconnectedToken)
    }

    private func observeSystemWake() {
        let token = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.notifyRouteOrWakeChange()
            }
        }
        workspaceObserverTokens.append(token)
    }

    private func observeAppActivation() {
        let token = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshPermissionState()
                self?.refreshDevices()
            }
        }
        observerTokens.append(token)
    }
}
