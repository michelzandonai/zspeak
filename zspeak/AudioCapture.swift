import Accelerate
import AVFoundation
import CoreAudio
import FluidAudio
import os.log

private let logger = Logger(subsystem: "com.zspeak", category: "AudioCapture")

enum AudioCaptureError: LocalizedError {
    case audioUnitUnavailable
    case coreAudioDeviceNotFound(uid: String)
    case audioUnitSetPropertyFailed(status: OSStatus, uid: String, deviceID: AudioDeviceID)
    case invalidFormat

    var errorDescription: String? {
        switch self {
        case .audioUnitUnavailable:
            return "AudioUnit de entrada não está disponível"
        case .coreAudioDeviceNotFound(let uid):
            return "Device com uniqueID '\(uid)' não encontrado na enumeração do Core Audio"
        case .audioUnitSetPropertyFailed(let status, let uid, let deviceID):
            return "AudioUnitSetProperty falhou (status=\(status)) para uid '\(uid)', deviceID=\(deviceID)"
        case .invalidFormat:
            return "Formato de áudio inválido"
        }
    }
}

/// Contador atômico usado pelo tap (audio render thread) sem lock no hotpath.
/// Substitui `nonisolated(unsafe) var resampleErrors` — que era uma corrida de dados
/// em Swift 6 strict concurrency. OSAtomicIncrement32 foi deprecado; usamos
/// `os_unfair_lock` no wrapper, que é wait-free na prática e safe em qualquer
/// thread (incluindo render thread).
final class AtomicInt: @unchecked Sendable {
    private var value: Int = 0
    private var lock = os_unfair_lock()

    func increment() {
        os_unfair_lock_lock(&lock)
        value &+= 1
        os_unfair_lock_unlock(&lock)
    }

    func reset() {
        os_unfair_lock_lock(&lock)
        value = 0
        os_unfair_lock_unlock(&lock)
    }

    /// Tenta transicionar de 0 → 1 atômico. Retorna `true` se foi quem setou;
    /// `false` se já estava em 1 (ou qualquer outro valor). Usado como latch
    /// "rode isso apenas uma vez" no hotpath do tap, evitando enfileirar
    /// Tasks repetidas no actor a cada buffer (~94 Hz).
    func setIfZero() -> Bool {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        guard value == 0 else { return false }
        value = 1
        return true
    }

    var current: Int {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return value
    }
}

/// Publica o nível de áudio da gravação de forma thread-safe e reativa.
///
/// Antes, o tap (render thread, ~94 Hz) enfileirava `Task { @MainActor }` a cada
/// buffer só para atualizar uma propriedade no actor `AudioCapture`; a `WaveformView`
/// rodava um `Timer.scheduledTimer(withTimeInterval: 0.033)` que disparava outra
/// `Task { @MainActor }` para `await` o valor. Pipeline de 124+ Tasks/s só para
/// passar um `Float`.
///
/// Agora: tap atualiza `level` sob `os_unfair_lock` (wait-free em caminho sem
/// contenção), e a view lê `currentLevel()` direto, sem hop e sem actor.
/// Opcionalmente expõe como `@Observable` para quem quiser usar observação
/// reativa do SwiftUI — mas `WaveformView` usa `TimelineView(.periodic)` e
/// pull, o que é mais barato que tracking.
final class AudioLevelMonitor: @unchecked Sendable {
    /// Pico (|amostra|) a partir do qual o buffer conta como clipado.
    static let clipPeakThreshold: Float = 0.985
    /// Buffers que o aviso de clipping permanece aceso após o último pico
    /// (~1,5 s com callbacks de 512 frames a 48 kHz).
    static let clipHoldBufferCount = 140

    private var _level: Float = 0
    private var _clipHold: Int = 0
    private var lock = os_unfair_lock()

    /// Atualizado pelo tap (render thread). Não aloca, não faz hop.
    func update(_ newLevel: Float) {
        update(newLevel, peak: 0)
    }

    /// Variante com pico do buffer — alimenta a detecção de clipping.
    func update(_ newLevel: Float, peak: Float) {
        os_unfair_lock_lock(&lock)
        _level = newLevel
        if peak >= Self.clipPeakThreshold {
            _clipHold = Self.clipHoldBufferCount
        } else if _clipHold > 0 {
            _clipHold -= 1
        }
        os_unfair_lock_unlock(&lock)
    }

    /// Leitura thread-safe. Usada pela UI (MainActor) e por testes.
    func currentLevel() -> Float {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return _level
    }

    /// Houve clipping nos últimos instantes? (aviso "mic muito alto" na UI)
    func isClippingRecently() -> Bool {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return _clipHold > 0
    }

    func reset() {
        os_unfair_lock_lock(&lock)
        _level = 0
        _clipHold = 0
        os_unfair_lock_unlock(&lock)
    }
}

/// Flag atômica de 1 bit. Lida pelo tap (render thread) e escrita pelo actor.
/// Usada para decidir, sem hop, se o tap deve alimentar o buffer principal da
/// gravação ou apenas o pre-roll.
final class AtomicBool: @unchecked Sendable {
    private var value: Int = 0
    private var lock = os_unfair_lock()

    var current: Bool {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return value == 1
    }

    func set(_ newValue: Bool) {
        os_unfair_lock_lock(&lock)
        value = newValue ? 1 : 0
        os_unfair_lock_unlock(&lock)
    }
}

/// Ring buffer circular thread-safe para pre-roll de áudio (amostras já no
/// sample rate alvo, 16 kHz mono float32). Enquanto o engine está aberto em
/// modo "hot window", o tap alimenta este buffer continuamente. Quando o
/// usuário dispara uma gravação, as amostras acumuladas são prefixadas ao
/// início da captura — cobrindo o delay entre o atalho e o primeiro sample
/// real. Capacidade fixa: amostras mais antigas são sobrescritas.
final class PreRollBuffer: @unchecked Sendable {
    private let capacity: Int
    private var storage: [Float]
    private var writeIndex: Int = 0
    private var hasWrapped: Bool = false
    private var lastSampleTime: CFAbsoluteTime?
    private var lock = os_unfair_lock()

    init(capacity: Int) {
        self.capacity = max(0, capacity)
        self.storage = [Float](repeating: 0, count: self.capacity)
    }

    func append(_ newSamples: [Float], at timestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) {
        guard capacity > 0, !newSamples.isEmpty else { return }
        newSamples.withUnsafeBufferPointer { span in
            append(span, at: timestamp)
        }
    }

    /// Variante sem alocação intermediária para consumo direto do buffer do resampler.
    func append(_ newSamples: UnsafeBufferPointer<Float>, at timestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) {
        let count = newSamples.count
        guard capacity > 0, count > 0, let srcBase = newSamples.baseAddress else { return }
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        lastSampleTime = timestamp
        if count >= capacity {
            let startOffset = count - capacity
            storage.withUnsafeMutableBufferPointer { dst in
                guard let dstBase = dst.baseAddress else { return }
                dstBase.update(from: srcBase.advanced(by: startOffset), count: capacity)
            }
            writeIndex = 0
            hasWrapped = true
            return
        }
        let firstPart = min(count, capacity - writeIndex)
        let secondPart = count - firstPart
        storage.withUnsafeMutableBufferPointer { dst in
            guard let dstBase = dst.baseAddress else { return }
            dstBase.advanced(by: writeIndex).update(from: srcBase, count: firstPart)
            if secondPart > 0 {
                dstBase.update(from: srcBase.advanced(by: firstPart), count: secondPart)
            }
        }
        writeIndex += count
        if writeIndex >= capacity {
            writeIndex -= capacity
            hasWrapped = true
        }
    }

    /// Um engine pode continuar marcado como ativo após o Bluetooth parar de
    /// entregar áudio. Só reutilizamos o pre-roll se houve samples recentes.
    func hasRecentSamples(now: CFAbsoluteTime, maxAge: TimeInterval) -> Bool {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return hasRecentActivityLocked(now: now, maxAge: maxAge) && (hasWrapped || writeIndex > 0)
    }

    /// Drenar o pre-roll não significa que o hardware parou de enviar áudio.
    func hasRecentActivity(now: CFAbsoluteTime, maxAge: TimeInterval) -> Bool {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return hasRecentActivityLocked(now: now, maxAge: maxAge)
    }

    private func hasRecentActivityLocked(now: CFAbsoluteTime, maxAge: TimeInterval) -> Bool {
        guard let lastSampleTime else { return false }
        let age = now - lastSampleTime
        return age >= 0 && age <= maxAge
    }

    /// Retorna as amostras em ordem cronológica (mais antiga primeiro).
    func snapshot() -> [Float] {
        guard capacity > 0 else { return [] }
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return orderedSamplesLocked()
    }

    /// Snapshot + clear em UMA aquisição de lock. Usado na promoção
    /// hot window → gravação: garante que nenhum callback do tap consiga
    /// gravar no ring entre a leitura e a limpeza (janela que perdia até
    /// ~11 ms do primeiro fonema).
    func drainOrdered() -> [Float] {
        guard capacity > 0 else { return [] }
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        let result = orderedSamplesLocked()
        writeIndex = 0
        hasWrapped = false
        return result
    }

    private func orderedSamplesLocked() -> [Float] {
        if !hasWrapped {
            return Array(storage[0..<writeIndex])
        }
        var result = [Float]()
        result.reserveCapacity(capacity)
        result.append(contentsOf: storage[writeIndex..<capacity])
        result.append(contentsOf: storage[0..<writeIndex])
        return result
    }

    func clear() {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        writeIndex = 0
        hasWrapped = false
        lastSampleTime = nil
    }
}

/// Buffer thread-safe para acumular amostras de áudio do tap callback
/// Necessário porque o tap roda na audio render thread, fora do actor
final class SynchronizedBuffer: @unchecked Sendable {
    private var samples: [Float] = []
    private var lock = os_unfair_lock()

    func append(_ newSamples: [Float]) {
        guard !newSamples.isEmpty else { return }
        newSamples.withUnsafeBufferPointer { span in
            append(span)
        }
    }

    func append(_ newSamples: UnsafeBufferPointer<Float>) {
        guard !newSamples.isEmpty else { return }
        os_unfair_lock_lock(&lock)
        samples.append(contentsOf: newSamples)
        os_unfair_lock_unlock(&lock)
    }

    func drain() -> [Float] {
        os_unfair_lock_lock(&lock)
        let result = samples
        samples.removeAll()
        os_unfair_lock_unlock(&lock)
        return result
    }

    func clear() {
        os_unfair_lock_lock(&lock)
        samples.removeAll()
        os_unfair_lock_unlock(&lock)
    }

    /// Pré-aloca capacidade antes de começar a gravar. Evita realocações do
    /// array durante a captura (a 16 kHz, 60 s = 960k Floats = ~3.7 MB). Chamado
    /// uma vez por `start()` — o reset para [] em drain() libera e re-aloca no
    /// próximo start, então este reserveCapacity precisa vir depois de clear()/drain().
    func reserveCapacity(_ capacity: Int) {
        os_unfair_lock_lock(&lock)
        samples.reserveCapacity(capacity)
        os_unfair_lock_unlock(&lock)
    }

    var count: Int {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return samples.count
    }
}

/// Captura de audio do microfone via AVAudioEngine
/// Converte para 16kHz mono float32 (formato esperado pelo Parakeet TDT)
actor AudioCapture {

    /// Upper bound para `reserveCapacity` do buffer de samples: 60 s × 16 kHz.
    /// Gravações maiores seguem funcionando (o array cresce), mas evita realocs
    /// nas gravações normais do usuário (quase sempre < 1 min).
    private static let expectedMaxCaptureDurationSeconds = 60
    private static let targetSampleRate = 16_000

    /// Duração do pre-roll em segundos. 500 ms a 16 kHz = 8 000 samples (~32 KB).
    /// Cobre toda a latência observada entre atalho e primeiro sample real.
    private static let preRollSeconds: Double = 0.5
    /// Tempo para drenar buffers em voo após o stop.
    /// No `HALInputAudioEngine` (vínculo direto, callbacks de 512 frames ≈ 10,7 ms
    /// em 48 kHz), 25 ms cobre >2 callbacks completos sem adicionar pós-roll perceptível.
    /// No fallback `AVAudioEngine`, mantém 50 ms pela maior variação de entrega do tap.
    private static let stopDrainNanoseconds: UInt64 = 50_000_000
    private static let directBindingStopDrainNanoseconds: UInt64 = 25_000_000
    /// Capacidade do ring buffer de pre-roll em samples (16 kHz × 500 ms).
    /// Computado em escopo de tipo para poder ser usado em stored property
    /// initializer — `Self.xxx` é proibido ali em Swift 6.
    private static let preRollCapacity: Int = Int(Double(targetSampleRate) * preRollSeconds)
    /// 125 ms em 16 kHz: entrega fala mais cedo ao preview ao vivo sem gerar pressão
    /// no Core ML (o `CumulativeLiveTranscriptionSession` ainda controla o stride).
    private static let liveChunkSampleCount = targetSampleRate / 8

    /// Chave em UserDefaults para cool-down automático do hot-window por inatividade
    /// (em segundos). Quando ausente, usa `defaultNonBluetoothIdleCooldownSeconds` (`0` =
    /// sempre pronto em microfones com fio/embutidos). Dispositivos Bluetooth nunca
    /// mantêm hot-window (proteção A2DP sempre ativa).
    static let hotWindowIdleCooldownSecondsKey = "hotWindowIdleCooldownSeconds"
    /// Valor padrão para microfones não-Bluetooth (embutidos/USB): sempre pronto (~0 ms).
    static let defaultNonBluetoothIdleCooldownSeconds: TimeInterval = 0
    /// Valor recomendado para presets de UI quando o usuário quer liberar o microfone após inatividade.
    static let recommendedBluetoothIdleCooldownSeconds: TimeInterval = 60
    /// Teto automático de cool-down quando um `warmUp` direto sobrescreveu o
    /// microfone padrão global do macOS e o usuário deixou o cool-down em `0`.
    static let defaultOverriddenInputCooldownSeconds: TimeInterval = 30
    /// Janela do circuit breaker para invalidações consecutivas do hot-window pelo HAL.
    static let hotWindowCircuitBreakerWindowSeconds: TimeInterval = 10
    /// Limite de invalidações dentro da janela para suspender o rewarm automático.
    static let hotWindowCircuitBreakerThreshold = 2

    /// Costura injetável para leitura/escrita do default input no Core Audio.
    struct SystemDefaultInputAccessor: Sendable {
        let findDeviceID: @Sendable (String) throws -> AudioDeviceID
        let currentID: @Sendable () -> AudioDeviceID?
        let setID: @Sendable (AudioDeviceID) throws -> Void

        static let live = SystemDefaultInputAccessor(
            findDeviceID: { try AudioCapture.findCoreAudioDeviceID(for: $0) },
            currentID: { AudioCapture.currentCoreAudioDefaultInputDeviceID() },
            setID: { try AudioCapture.setCoreAudioDefaultInputDeviceID($0) }
        )
    }

    static func idleCooldownSeconds(defaults: UserDefaults = .standard) -> TimeInterval {
        guard defaults.object(forKey: hotWindowIdleCooldownSecondsKey) != nil else {
            return defaultNonBluetoothIdleCooldownSeconds
        }
        let raw = defaults.double(forKey: hotWindowIdleCooldownSecondsKey)
        guard raw.isFinite, raw > 0 else { return 0 }
        return min(raw, 3600)
    }

    private var engine: (any AudioCaptureEngine)?
    private let engineFactory: @Sendable () -> any AudioCaptureEngine
    /// True quando o engine inicial suporta vínculo direto ao dispositivo sem
    /// alterar o DefaultInputDevice global nem criar aggregate device com a saída.
    nonisolated let supportsDirectDeviceBinding: Bool
    private let systemDefaultUIDProvider: @Sendable () -> String?
    private let isBluetoothTransportProvider: @Sendable (String) -> Bool
    private let now: @Sendable () -> CFAbsoluteTime
    private let idleCooldownProvider: @Sendable () -> TimeInterval
    private let rewarmDebounce: Duration
    private let defaultInputAccessor: SystemDefaultInputAccessor
    private var onHotWindowInvalidated: (@Sendable () -> Void)?
    private var idleCooldownTask: Task<Void, Never>?
    private var rewarmTask: Task<Void, Never>?
    private var hotWindowInvalidationTask: Task<Void, Never>?
    private var idleCooldownGeneration: UInt64 = 0
    private var rewarmGeneration: UInt64 = 0
    private var hotWindowInvalidationGeneration: UInt64 = 0
    private var defaultInputOverrideGeneration: UInt64 = 0
    /// Timestamps recentes de invalidação do hot-window pelo HAL (circuit breaker contra loop).
    private var hotWindowInvalidationTimestamps: [CFAbsoluteTime] = []
    /// Enquanto `now() < autoRewarmBlockedUntil`, rewarms automáticos ficam bloqueados.
    private var autoRewarmBlockedUntil: CFAbsoluteTime?
    private var engineGeneration = UUID()
    /// Religamentos feitos na sessão atual (pré ou pós-primeiro-sample em Bluetooth).
    private var startupRecoveryAttempts = 0
    private static let maxStartupRecoveryAttempts = 3
    /// Mantém o engine anterior vivo enquanto o novo abre o AUHAL (ou durante o
    /// retry de 250 ms), evitando teardown imediato de eSCO no coreaudiod.
    private var retainedEngineDuringRecovery: (any AudioCaptureEngine)?
    private var recoveryRetryTask: Task<Void, Never>?
    private var lastRecoveryTimestamp: CFAbsoluteTime?
    private let samplesBuffer = SynchronizedBuffer()
    /// Ring buffer alimentado pelo tap enquanto o engine está aberto em hot window.
    /// Seu conteúdo é prefixado ao início de cada gravação para eliminar perda do
    /// primeiro fonema.
    private let preRollBuffer = PreRollBuffer(capacity: AudioCapture.preRollCapacity)
    private let liveSampleEmitter = LiveSampleEmitter(chunkSampleCount: AudioCapture.liveChunkSampleCount)
    private var isRunning = false
    /// Flag lida pelo tap (render thread) para decidir se alimenta o buffer
    /// principal da gravação. Quando false, o tap apenas alimenta o pre-roll
    /// e NÃO publica nível de áudio — estado "hot window" sem UI de gravação.
    private let isRecordingToMain = AtomicBool()
    /// Resampler streaming persistente (48/44,1 kHz → 16 kHz) chamado direto no
    /// tap (render thread). Mantém o estado do filtro entre callbacks — ver
    /// doc de `StreamingResampler` para o porquê de não usar o `AudioConverter`
    /// stateless do FluidAudio aqui.
    private let streamResampler = StreamingResampler()
    /// Contador atômico de erros de resample — incrementado no tap.
    private let resampleErrors = AtomicInt()
    /// Latch atômico usado pelo tap para agendar UMA única `Task` no actor
    /// quando o primeiro sample chega. Sem isso, o tap (~94 Hz) enfileirava
    /// uma Task a cada callback durante toda a gravação. Resetado em `start()`.
    private let firstSampleScheduled = AtomicInt()
    /// Monitor thread-safe de nível de áudio. Compartilhado entre actor (start/stop)
    /// e tap (render thread). Exposto para leitura sincrona via `currentAudioLevel()`.
    nonisolated let audioLevelMonitor = AudioLevelMonitor()
    private var configObserver: NSObjectProtocol?
    private var currentDeviceUID: String?
    private var currentResolvedDeviceUID: String?
    private var currentResolvedDeviceIsBluetooth = false
    /// Default input device original do HAL, salvo quando trocamos temporariamente.
    /// Restaurado em `stop()` ou em caso de erro durante `start()`.
    private var originalDefaultInputDeviceID: AudioDeviceID?
    private var overriddenDefaultInputDeviceID: AudioDeviceID?
    /// Timestamp (CFAbsoluteTime) do momento em que `start()` foi invocada.
    /// Marca a intenção do usuário — usado para medir latência total até o
    /// primeiro sample chegar (critério que o usuário percebe).
    private(set) var startCalledTimestamp: CFAbsoluteTime?
    /// Timestamp (CFAbsoluteTime) do momento em que `engine.start()` retornou.
    /// Usado para medir a latência até o primeiro buffer de áudio chegar.
    private(set) var engineStartTimestamp: CFAbsoluteTime?
    /// Timestamp do primeiro sample recebido no tap após `engine.start()`.
    /// Permanece nil até o primeiro callback.
    private(set) var firstSampleTimestamp: CFAbsoluteTime?
    /// Indica se há engine em hot window para reuso. O HAL fica aberto, mas o
    /// tap alimenta apenas o pre-roll até o usuário iniciar uma gravação real.
    private var isHotWindowActive = false
    /// uniqueID do device ativo no hot window — se divergir do que `start()`
    /// recebe, descartamos o hot e reconfiguramos.
    private var hotWindowDeviceUID: String?
    /// Identidade concreta do input: `nil` como preferência não identifica o
    /// hardware, pois o padrão pode passar de MacBook para AirPods e vice-versa.
    private var hotWindowResolvedDeviceUID: String?
    /// Timestamp do último `warmUp` concluído com sucesso. Usado pelo
    /// `PerfSignposter` para reportar a idade do prepare (`warmup_age_ms`)
    /// no momento do start — útil para correlacionar fast-path frio vs morno.
    private var lastWarmUpTimestamp: CFAbsoluteTime?
    /// Latch atômico do tap para medir o tempo do PRIMEIRO `resampleBuffer`.
    /// Garante uma única `mark(.firstResample)` por sessão.
    private let firstResampleLogged = AtomicInt()
    /// Interval macro `start_called → first_sample`: aberto em `start()` e
    /// fechado quando o primeiro sample real chega no tap. Reportado pelo
    /// `PerfSignposter` como evento `.startToFirstSample` no log estruturado
    /// (e como signpost no Instruments para visualização gráfica).
    private var startToFirstSampleInterval: PerfSignposter.Interval?
    /// Callback invocado uma única vez quando o primeiro sample da sessão atual
    /// chega no tap. Usado pelo AppState para transicionar do estado `.preparing`
    /// (overlay com spinner) para `.recording` (overlay com waveform) apenas
    /// quando o engine está de fato capturando áudio.
    private var onFirstSampleCallback: (@Sendable () -> Void)?
    private var timedSamplesHandler: (@Sendable (TimestampedAudioChunk) -> Void)?

    init(
        engineFactory: (@Sendable () -> any AudioCaptureEngine)? = nil,
        systemDefaultUIDProvider: @escaping @Sendable () -> String? = { MicrophoneManager.halDefaultInputUID() },
        isBluetoothTransportProvider: @escaping @Sendable (String) -> Bool = { MicrophoneManager.isBluetoothTransport(deviceUID: $0) },
        now: @escaping @Sendable () -> CFAbsoluteTime = { CFAbsoluteTimeGetCurrent() },
        idleCooldownProvider: @escaping @Sendable () -> TimeInterval = { AudioCapture.idleCooldownSeconds() },
        rewarmDebounce: Duration = .milliseconds(500),
        defaultInputAccessor: SystemDefaultInputAccessor = .live,
        onHotWindowInvalidated: (@Sendable () -> Void)? = nil
    ) {
        // Congela a escolha de engine na criação da instância para manter
        // `supportsDirectDeviceBinding` invariante mesmo se o UserDefaults mudar em runtime.
        let useVoiceProcessingAtInit = AudioCapture.isVoiceProcessingRequested()
        let resolvedFactory: @Sendable () -> any AudioCaptureEngine = engineFactory ?? {
            if useVoiceProcessingAtInit {
                return AVAudioEngine()
            }
            return HALInputAudioEngine()
        }
        self.engineFactory = resolvedFactory
        self.systemDefaultUIDProvider = systemDefaultUIDProvider
        self.isBluetoothTransportProvider = isBluetoothTransportProvider
        self.now = now
        self.idleCooldownProvider = idleCooldownProvider
        self.rewarmDebounce = rewarmDebounce
        self.defaultInputAccessor = defaultInputAccessor
        self.onHotWindowInvalidated = onHotWindowInvalidated
        let initialEngine = resolvedFactory()
        self.engine = initialEngine
        self.supportsDirectDeviceBinding = initialEngine.supportsDirectDeviceBinding
    }

    func setOnHotWindowInvalidated(_ handler: (@Sendable () -> Void)?) {
        onHotWindowInvalidated = handler
    }

    private func isBluetoothDevice(uid: String?) -> Bool {
        guard let resolvedUID = uid ?? systemDefaultUIDProvider(), !resolvedUID.isEmpty else {
            return false
        }
        return isBluetoothTransportProvider(resolvedUID)
    }

    private func isAutoRewarmCircuitBreakerOpen(at currentTime: CFAbsoluteTime) -> Bool {
        guard let blockedUntil = autoRewarmBlockedUntil else { return false }
        if currentTime < blockedUntil {
            return true
        }
        // Janela expirou — limpa o bloqueio para voltar a aceitar rewarm automático.
        autoRewarmBlockedUntil = nil
        hotWindowInvalidationTimestamps.removeAll {
            currentTime - $0 >= Self.hotWindowCircuitBreakerWindowSeconds || currentTime < $0
        }
        return false
    }

    private func resetAutoRewarmCircuitBreaker() {
        autoRewarmBlockedUntil = nil
        hotWindowInvalidationTimestamps.removeAll()
    }

    /// Agenda re-aquecimento do hot-window com debounce (coalesce eventos de rota/wake).
    /// Cancelado automaticamente se `start()`, `warmUp()` ou `coolDown()` rodarem antes.
    func scheduleDebouncedWarmUp(deviceUID: String?, delay: Duration? = nil) async {
        rewarmTask?.cancel()
        rewarmGeneration &+= 1
        // Nunca agenda hot-window em dispositivo Bluetooth — desmonta qualquer hot anterior.
        if isBluetoothDevice(uid: deviceUID) {
            rewarmTask = nil
            if isHotWindowActive && !isRecordingToMain.current {
                tearDownHotWindow()
            }
            logger.info("scheduleDebouncedWarmUp: ignorado para microfone Bluetooth — mantendo A2DP")
            return
        }
        if isAutoRewarmCircuitBreakerOpen(at: now()) {
            rewarmTask = nil
            logger.info("scheduleDebouncedWarmUp: bloqueado pelo circuit breaker de invalidações")
            return
        }
        let generation = rewarmGeneration
        let waitDuration = delay ?? rewarmDebounce
        rewarmTask = Task { [weak self] in
            do {
                try await Task.sleep(for: waitDuration)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            await self.performDebouncedWarmUpIfIdle(deviceUID: deviceUID, generation: generation)
        }
    }

    private func performDebouncedWarmUpIfIdle(deviceUID: String?, generation: UInt64) async {
        // Revalida geração e cancelamento DENTRO do ator: uma Task cancelada após o sleep
        // não pode zerar o handle de uma nova `rewarmTask` nem reaquecer fora de hora.
        guard generation == rewarmGeneration, !Task.isCancelled else { return }
        rewarmTask = nil
        guard !isRunning || isHotWindowActive else { return }
        guard !isAutoRewarmCircuitBreakerOpen(at: now()) else { return }
        do {
            try await warmUp(deviceUID: deviceUID)
        } catch {
            logger.debug("scheduleDebouncedWarmUp: warmUp falhou (\(error.localizedDescription, privacy: .private))")
        }
    }

    private func cancelBackgroundHotWindowTasks() {
        idleCooldownGeneration &+= 1
        idleCooldownTask?.cancel()
        idleCooldownTask = nil
        rewarmGeneration &+= 1
        rewarmTask?.cancel()
        rewarmTask = nil
        hotWindowInvalidationGeneration &+= 1
        hotWindowInvalidationTask?.cancel()
        hotWindowInvalidationTask = nil
    }

    private func armIdleCooldownIfNeeded() {
        idleCooldownGeneration &+= 1
        idleCooldownTask?.cancel()
        idleCooldownTask = nil
        let configured = idleCooldownProvider()
        let seconds: TimeInterval
        if configured > 0 {
            seconds = configured
        } else if overriddenDefaultInputDeviceID != nil {
            seconds = Self.defaultOverriddenInputCooldownSeconds
        } else {
            seconds = 0
        }
        guard seconds > 0, isHotWindowActive, !isRecordingToMain.current else { return }
        let generation = idleCooldownGeneration
        idleCooldownTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(seconds))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            await self.coolDownFromIdleTimer(generation: generation)
        }
    }

    private func coolDownFromIdleTimer(generation: UInt64) {
        guard generation == idleCooldownGeneration, !Task.isCancelled else { return }
        idleCooldownTask = nil
        guard isHotWindowActive, !isRecordingToMain.current else { return }
        tearDownHotWindow()
        logger.info("coolDown: hot window encerrado por inatividade configurada (A2DP)")
    }

    private func scheduleHotWindowInvalidatedCallback() {
        hotWindowInvalidationGeneration &+= 1
        hotWindowInvalidationTask?.cancel()
        hotWindowInvalidationTask = nil
        guard onHotWindowInvalidated != nil else { return }
        let generation = hotWindowInvalidationGeneration
        let waitDuration = rewarmDebounce
        hotWindowInvalidationTask = Task { [weak self] in
            do {
                try await Task.sleep(for: waitDuration)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            await self.fireHotWindowInvalidatedIfStillIdle(generation: generation)
        }
    }

    private func fireHotWindowInvalidatedIfStillIdle(generation: UInt64) {
        guard generation == hotWindowInvalidationGeneration, !Task.isCancelled else { return }
        hotWindowInvalidationTask = nil
        guard !isRunning, !isHotWindowActive else { return }
        guard !isBluetoothDevice(uid: nil), !isAutoRewarmCircuitBreakerOpen(at: now()) else { return }
        onHotWindowInvalidated?()
    }

    private func cancelRecoveryState(releaseRetainedEngine: Bool = true) {
        recoveryRetryTask?.cancel()
        recoveryRetryTask = nil
        lastRecoveryTimestamp = nil
        if releaseRetainedEngine {
            retainedEngineDuringRecovery = nil
        }
    }

    private func matchesHotWindow(deviceUID: String?) -> Bool {
        guard isRunning, engine?.isRunning == true, isHotWindowActive,
              hotWindowDeviceUID == deviceUID,
              let resolvedUID = deviceUID ?? systemDefaultUIDProvider() else { return false }
        return hotWindowResolvedDeviceUID == resolvedUID
    }

    private func replaceEngine(keepPreviousEngineForRecovery: Bool = false) {
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        recoveryRetryTask?.cancel()
        recoveryRetryTask = nil
        if keepPreviousEngineForRecovery {
            if retainedEngineDuringRecovery == nil {
                retainedEngineDuringRecovery = engine
            }
        } else {
            retainedEngineDuringRecovery = nil
        }
        engineGeneration = UUID()
        engine = engineFactory()
    }

    var isCapturing: Bool { isRunning }
    /// Exposto para testes/diagnóstico — indica se há engine em hot window.
    var isHot: Bool { isHotWindowActive }
    /// Exposto para testes/diagnóstico — indica se o circuit breaker de rewarm automático está ativo.
    var isAutoRewarmCircuitOpen: Bool { isAutoRewarmCircuitBreakerOpen(at: now()) }
    /// Exposto para testes/diagnóstico — contagem de resets do resampler.
    var resamplerResetCount: Int { streamResampler.resetCount }

    /// Saúde da captura real, inclusive quando o Bluetooth mantém o engine
    /// aparentemente ativo sem entregar buffers ou para momentaneamente antes
    /// da notificação `.AVAudioEngineConfigurationChange`.
    func isReceivingAudio() -> Bool {
        guard isRunning else { return false }
        let currentTime = now()
        let maxAge = RecordingController.firstSampleTimeoutSeconds
        let hasRecentSample = preRollBuffer.hasRecentActivity(now: currentTime, maxAge: maxAge)
        let withinRecoveryGrace: Bool = {
            guard let recoveryAt = lastRecoveryTimestamp else { return false }
            let elapsed = currentTime - recoveryAt
            return elapsed >= 0 && elapsed <= maxAge
        }()
        if engine?.isRunning == true {
            return hasRecentSample || withinRecoveryGrace
        }
        // Em Bluetooth, o AVAudioEngine para ~240 ms antes de postar
        // AVAudioEngineConfigurationChange (troca A2DP 48 kHz -> HFP 24 kHz)
        // e também fica parado durante o retry de 250 ms.
        guard isRecordingToMain.current, !isHotWindowActive, currentResolvedDeviceIsBluetooth else {
            return false
        }
        return hasRecentSample || withinRecoveryGrace
    }

    /// Leitura não-isolated do nível de áudio. Evita hop para o actor no hotpath
    /// da UI (o `WaveformView` faz pull 30 vezes por segundo).
    nonisolated func currentAudioLevel() -> Float {
        audioLevelMonitor.currentLevel()
    }

    /// Mantido para retrocompatibilidade de testes — snapshot sync do nível atual.
    var audioLevel: Float {
        audioLevelMonitor.currentLevel()
    }

    /// Inicia captura do microfone, opcionalmente usando um device específico pelo uniqueID.
    ///
    /// Fast path (modo quente): se o engine já está aberto em hot window para o mesmo
    /// device, `start()` não reabre HAL, não reinstala tap e não chama `engine.start()` —
    /// apenas prefixa o pre-roll acumulado ao buffer principal e liga a flag de
    /// gravação. Latência efetiva: ~0 ms e o primeiro fonema é preservado mesmo se o
    /// usuário falar no mesmo instante em que pressiona o atalho.
    ///
    /// Cold path: engine desligado (ou em device diferente) — sobe o fluxo tradicional.
    ///
    /// - Parameter onFirstSample: callback invocado uma única vez quando a gravação
    ///   começa a persistir samples. No fast path é disparado síncrono (pre-roll já
    ///   existe); no cold path é disparado pelo tap na chegada do primeiro buffer.
    func start(
        deviceUID: String? = nil,
        onFirstSample: (@Sendable () -> Void)? = nil,
        onSamples: (@Sendable ([Float]) -> Void)? = nil
    ) async throws {
        try await startSession(deviceUID: deviceUID, onFirstSample: onFirstSample, onSamples: onSamples, timedHandler: nil)
    }

    func startTimestamped(
        deviceUID: String?, onFirstSample: (@Sendable () -> Void)?,
        onChunk: @escaping @Sendable (TimestampedAudioChunk) -> Void
    ) async throws {
        try await startSession(deviceUID: deviceUID, onFirstSample: onFirstSample, onSamples: nil, timedHandler: onChunk)
    }

    private func startSession(
        deviceUID: String?, onFirstSample: (@Sendable () -> Void)?,
        onSamples: (@Sendable ([Float]) -> Void)?,
        timedHandler: (@Sendable (TimestampedAudioChunk) -> Void)?
    ) async throws {
        cancelBackgroundHotWindowTasks()
        cancelRecoveryState()
        resetAutoRewarmCircuitBreaker()
        let callTime = now()

        if isRunning && !isHotWindowActive {
            engine?.removeInputTap()
            engine?.stop()
            streamResampler.reset()
            isRunning = false
        }

        let canReusePrewarm = timedHandler == nil && timedSamplesHandler == nil && matchesHotWindow(deviceUID: deviceUID)
            && preRollBuffer.hasRecentSamples(now: callTime, maxAge: Self.preRollSeconds)
        let pathLabel = canReusePrewarm ? "fast" : "cold"
        let deviceChanged = isHotWindowActive && !canReusePrewarm
        let warmupAgeMs = lastWarmUpTimestamp.map { (callTime - $0) * 1000 } ?? -1

        // Metadados base para todos os signposts desta sessão de start().
        let baseMeta: [String: String] = [
            "path": pathLabel,
            "device_changed": String(deviceChanged),
            "warmup_age_ms": warmupAgeMs >= 0 ? String(format: "%.1f", warmupAgeMs) : "n/a"
        ]
        PerfSignposter.mark(.startCalled, metadata: baseMeta)
        // Interval macro: cobre todo o caminho start_called → primeiro sample.
        // Fechado em `markFirstSampleIfNeeded` (acionado pelo tap callback).
        startToFirstSampleInterval = PerfSignposter.begin(.startToFirstSample, metadata: baseMeta)

        if deviceChanged {
            // Device mudou — descarta o prepare em cache.
            tearDownHotWindow()
        }

        samplesBuffer.clear()
        samplesBuffer.reserveCapacity(Self.expectedMaxCaptureDurationSeconds * Self.targetSampleRate)
        resampleErrors.reset()
        firstSampleScheduled.reset()
        firstResampleLogged.reset()
        if !canReusePrewarm {
            preRollBuffer.clear()
            streamResampler.reset()
        }
        currentDeviceUID = deviceUID
        audioLevelMonitor.reset()
        liveSampleEmitter.reset(onSamples: onSamples)
        startCalledTimestamp = callTime
        engineStartTimestamp = nil
        firstSampleTimestamp = nil
        onFirstSampleCallback = onFirstSample
        timedSamplesHandler = timedHandler
        isRunning = true

        do {
            if canReusePrewarm {
                currentResolvedDeviceUID = hotWindowResolvedDeviceUID
                currentResolvedDeviceIsBluetooth = currentResolvedDeviceUID.map { isBluetoothTransportProvider($0) } ?? false
                // Fast path real: HAL já está aberto desde o warmUp. O clique só
                // promove o hot window para gravação ativa.
                //
                // Ordem importa: drena o pre-roll (snapshot+clear atômico) e o
                // insere no buffer principal ANTES de ligar a flag de gravação.
                // Com a flag ainda desligada, o tap não escreve no buffer
                // principal — garantindo que o pre-roll (mais antigo) preceda
                // os samples ao vivo. A ordem antiga (flag primeiro, append
                // depois) permitia samples novos entrarem antes do pre-roll,
                // embaralhando o início da fala.
                //
                // Trade-off consciente: um callback do tap que rode ENTRE o
                // drain e o set(true) escreve só no ring e se perde (~11 ms,
                // um bloco). Drenar de novo depois da flag reintroduziria o
                // risco de ordem embaralhada — perda de 1 bloco no limiar do
                // clique é preferível a corromper o início da fala.
                let hotPreRoll = preRollBuffer.drainOrdered()
                if !hotPreRoll.isEmpty {
                    samplesBuffer.append(hotPreRoll)
                    liveSampleEmitter.append(hotPreRoll)
                }
                isRecordingToMain.set(true)
                _ = firstSampleScheduled.setIfZero()
                engineStartTimestamp = callTime
                isHotWindowActive = false
                hotWindowDeviceUID = nil
                hotWindowResolvedDeviceUID = nil
                markFirstSampleIfNeeded(at: callTime)
                logger.info("start: fast path hot window \(String(format: "%.1f", (CFAbsoluteTimeGetCurrent() - callTime) * 1000), privacy: .public)ms preRollSamples=\(hotPreRoll.count, privacy: .public)")
            } else {
                isRecordingToMain.set(true)
                startupRecoveryAttempts = 0
                replaceEngine()
                // Antes do start: a troca de perfil Bluetooth pode derrubar o
                // engine enquanto `engine.start()` ainda está abrindo o HAL.
                observeConfigurationChanges()
                do {
                    try await startEngine(deviceUID: deviceUID, baseMeta: baseMeta)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // -10868 intermitente: logo após trocar o default do HAL o
                    // device ainda está reconfigurando e o AUGraph inicializa
                    // com formato inconsistente. Um único retry com engine
                    // NOVO depois do HAL assentar resolve os casos reais
                    // ("mic específico às vezes não capta"); persistindo, o
                    // erro propaga e a orquestração cai para o próximo mic.
                    logger.error("start: engine falhou (\(String(describing: error), privacy: .private)) — retry único após 250ms")
                    engine?.stop()
                    engine?.removeInputTap()
                    streamResampler.reset()
                    try await Task.sleep(nanoseconds: 250_000_000)
                    replaceEngine()
                    observeConfigurationChanges()
                    try await startEngine(deviceUID: deviceUID, baseMeta: baseMeta)
                }
                let tEngineStart = engineStartTimestamp ?? CFAbsoluteTimeGetCurrent()
                logger.info("start: cold path \(String(format: "%.1f", (tEngineStart - callTime) * 1000), privacy: .public)ms")
            }
        } catch {
            cancelRecoveryState()
            if let observer = configObserver {
                NotificationCenter.default.removeObserver(observer)
                configObserver = nil
            }
            engine?.stop()
            engine?.removeInputTap()
            engine = nil
            engineGeneration = UUID()
            streamResampler.reset()
            isRecordingToMain.set(false)
            isRunning = false
            currentResolvedDeviceIsBluetooth = false
            liveSampleEmitter.deactivate()
            restoreSystemDefaultInput()
            throw error
        }

        isRunning = true
    }

    /// Pré-aquece o engine mantendo o HAL aberto em modo hot window.
    ///
    /// Ganho: o próximo `start()` no mesmo device não reabre I/O. O tap já está
    /// rodando e alimentando o pre-roll; iniciar gravação só liga a flag que passa
    /// a escrever no buffer principal.
    ///
    /// Idempotente: já preparado para o device certo = no-op.
    /// Device diferente = descarta o prepare anterior e refaz.
    /// Gravação em andamento = ignora (prepare é destrutivo durante captura).
    func warmUp(deviceUID: String? = nil) async throws {
        guard !isRunning || isHotWindowActive else { return }
        rewarmGeneration &+= 1
        rewarmTask?.cancel()
        rewarmTask = nil
        hotWindowInvalidationGeneration &+= 1
        hotWindowInvalidationTask?.cancel()
        hotWindowInvalidationTask = nil

        // Nunca abrir hot window em microfone Bluetooth: manter o input BT ativo
        // em idle derruba A2DP para HFP/eSCO e provoca oscilações de saída.
        // Ditado em Bluetooth usa o cold path ao acionar o atalho (timeout de 2 s).
        let resolvedUID = deviceUID ?? systemDefaultUIDProvider()
        if let targetUID = resolvedUID, isBluetoothTransportProvider(targetUID) {
            cancelBackgroundHotWindowTasks()
            if isHotWindowActive {
                tearDownHotWindow()
            }
            logger.info("warmUp: ignorado para microfone Bluetooth (\(targetUID, privacy: .private)) — preservando A2DP")
            return
        }

        if timedSamplesHandler == nil && matchesHotWindow(deviceUID: deviceUID) {
            armIdleCooldownIfNeeded()
            return
        }

        if isHotWindowActive {
            tearDownHotWindow()
        }

        let warmMeta: [String: String] = ["scope": "warmup"]

        if let uid = deviceUID, !supportsDirectDeviceBinding {
            logger.debug("warmUp: trocando default input do HAL para \(uid, privacy: .private)")
            do {
                try await overrideSystemDefaultInput(uniqueID: uid, scope: "warmup")
            } catch {
                streamResampler.reset()
                throw error
            }
        }

        cancelRecoveryState()
        replaceEngine()
        guard let engine else { throw AudioCaptureError.audioUnitUnavailable }
        if engine.supportsDirectDeviceBinding {
            do {
                // Usa o UID já verificado como não-Bluetooth (evita TOCTOU em warmUp(nil)).
                try engine.bindInputDevice(uniqueID: deviceUID ?? resolvedUID)
            } catch {
                streamResampler.reset()
                self.engine = nil
                engineGeneration = UUID()
                currentResolvedDeviceIsBluetooth = false
                throw error
            }
        }
        engine.removeInputTap()
        applyVoiceProcessingIfRequested()

        let hwFormat = engine.inputFormat
        guard hwFormat.channelCount > 0, hwFormat.sampleRate > 0 else {
            streamResampler.reset()
            self.engine = nil
            engineGeneration = UUID()
            currentResolvedDeviceIsBluetooth = false
            restoreSystemDefaultInput()
            throw AudioCaptureError.invalidFormat
        }

        preRollBuffer.clear()
        streamResampler.reset()
        isRecordingToMain.set(false)
        timedSamplesHandler = nil
        firstSampleScheduled.reset()
        firstResampleLogged.reset()
        let iTap = PerfSignposter.begin(.installTap, metadata: warmMeta)
        installTap()
        PerfSignposter.end(iTap, metadata: warmMeta)
        let iPrep = PerfSignposter.begin(.enginePrepare, metadata: warmMeta)
        engine.prepare()
        PerfSignposter.end(iPrep, metadata: warmMeta)

        let iStart = PerfSignposter.begin(.engineStart, metadata: warmMeta)
        let finalResolvedUID = deviceUID ?? resolvedUID ?? systemDefaultUIDProvider()
        currentResolvedDeviceUID = finalResolvedUID
        currentResolvedDeviceIsBluetooth = finalResolvedUID.map { isBluetoothTransportProvider($0) } ?? false
        if currentResolvedDeviceIsBluetooth {
            tearDownHotWindow()
            logger.info("warmUp: padrão virou Bluetooth durante preparo — preservando A2DP")
            return
        }
        do {
            try engine.start()
            PerfSignposter.end(iStart, metadata: warmMeta)
            engineStartTimestamp = now()
        } catch {
            PerfSignposter.end(iStart, metadata: warmMeta)
            engine.removeInputTap()
            engine.stop()
            self.engine = nil
            engineGeneration = UUID()
            streamResampler.reset()
            restoreSystemDefaultInput()
            isRunning = false
            isHotWindowActive = false
            hotWindowDeviceUID = nil
            hotWindowResolvedDeviceUID = nil
            currentResolvedDeviceIsBluetooth = false
            isRecordingToMain.set(false)
            throw error
        }

        if deviceUID == nil,
           let latestDefault = systemDefaultUIDProvider(),
           isBluetoothTransportProvider(latestDefault) {
            tearDownHotWindow()
            logger.info("warmUp: padrão virou Bluetooth durante abertura — desmontando hot window")
            return
        }

        observeConfigurationChanges()

        isRunning = true
        isHotWindowActive = true
        hotWindowDeviceUID = deviceUID
        hotWindowResolvedDeviceUID = currentResolvedDeviceUID
        lastWarmUpTimestamp = now()
        armIdleCooldownIfNeeded()
        logger.info("warmUp: hot window ativo para deviceUID=\(deviceUID ?? "system-default", privacy: .private)")
    }

    /// Descarta o engine pré-preparado e restaura o default do sistema.
    /// No-op se não havia prepare ativo ou se há gravação em andamento.
    func coolDown() {
        cancelBackgroundHotWindowTasks()
        guard isHotWindowActive, !isRecordingToMain.current else { return }
        tearDownHotWindow()
        logger.info("coolDown: prewarm descartado")
    }

    /// Desmontagem efetiva do prepare — compartilhada por `coolDown`, troca
    /// de device em `start()` e `warmUp()`.
    private func tearDownHotWindow() {
        idleCooldownGeneration &+= 1
        idleCooldownTask?.cancel()
        idleCooldownTask = nil
        rewarmGeneration &+= 1
        rewarmTask?.cancel()
        rewarmTask = nil
        cancelRecoveryState()
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        engine?.removeInputTap()
        engine?.stop()
        engine = nil
        engineGeneration = UUID()
        restoreSystemDefaultInput()
        preRollBuffer.clear()
        liveSampleEmitter.deactivate()
        streamResampler.reset()
        isHotWindowActive = false
        hotWindowDeviceUID = nil
        hotWindowResolvedDeviceUID = nil
        currentResolvedDeviceIsBluetooth = false
        isRunning = false
        isRecordingToMain.set(false)
        audioLevelMonitor.reset()
        timedSamplesHandler = nil
    }

    /// Configura e inicia o engine (usado no start e na reconexão)
    /// Sem fallback silencioso: qualquer erro propaga para o chamador decidir.
    /// A camada de orquestração (AppState) é responsável por tentar system default.
    private func startEngine(deviceUID: String?, baseMeta: [String: String] = [:]) async throws {
        try await configureAndStartEngine(deviceUID: deviceUID, baseMeta: baseMeta)
    }

    /// Configura device, instala tap e inicia engine — pode lançar erro
    private func configureAndStartEngine(deviceUID: String?, baseMeta: [String: String] = [:]) async throws {
        if engine?.supportsDirectDeviceBinding == true {
            logger.debug("configureAndStartEngine: vinculando HAL input direto para \(deviceUID ?? "system-default", privacy: .private)")
            try engine?.bindInputDevice(uniqueID: deviceUID)
        } else if let uid = deviceUID {
            logger.debug("configureAndStartEngine: trocando default input do HAL para \(uid, privacy: .private)")
            try await overrideSystemDefaultInput(uniqueID: uid, scope: "start")
        } else {
            logger.debug("configureAndStartEngine: usando system default (deviceUID=nil)")
        }

        // NB: engine já foi recriado pelo chamador (`start()`), garantindo que
        // nasça alinhado com o device escolhido.
        currentResolvedDeviceUID = deviceUID ?? systemDefaultUIDProvider()
        currentResolvedDeviceIsBluetooth = currentResolvedDeviceUID.map { isBluetoothTransportProvider($0) } ?? false
        try openEngine(baseMeta: baseMeta)
    }

    /// Instala o tap e abre o engine no default atual do HAL. Síncrono: sem
    /// suspensão, um `stop()` concorrente não pode deixar o microfone aberto.
    private func openEngine(baseMeta: [String: String]) throws {
        guard let engine else { throw AudioCaptureError.audioUnitUnavailable }
        engine.removeInputTap()
        applyVoiceProcessingIfRequested()

        let hwFormat = engine.inputFormat

        guard hwFormat.channelCount > 0, hwFormat.sampleRate > 0 else {
            logger.error("configureAndStartEngine: formato inválido (channels=\(hwFormat.channelCount), sampleRate=\(hwFormat.sampleRate))")
            throw AudioCaptureError.invalidFormat
        }

        let iTap = PerfSignposter.begin(.installTap, metadata: baseMeta)
        installTap()
        PerfSignposter.end(iTap, metadata: baseMeta)

        let iPrep = PerfSignposter.begin(.enginePrepare, metadata: baseMeta)
        engine.prepare()
        PerfSignposter.end(iPrep, metadata: baseMeta)

        let iStart = PerfSignposter.begin(.engineStart, metadata: baseMeta)
        try engine.start()
        PerfSignposter.end(iStart, metadata: baseMeta)
        engineStartTimestamp = now()
    }

    /// Chave em UserDefaults para ligar o Voice Processing nativo da Apple
    /// (AEC + supressão de ruído + AGC) no input. Default DESLIGADO: em
    /// ambiente silencioso o processamento pode "lavar" a voz e piorar o ASR —
    /// ligue e meça com o benchmark antes de adotar:
    /// `defaults write com.zspeak.app voiceProcessingEnabled -bool YES`.
    static let voiceProcessingDefaultsKey = "voiceProcessingEnabled"

    static func isVoiceProcessingRequested(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: voiceProcessingDefaultsKey)
    }

    /// Aplica o Voice Processing quando solicitado. Precisa rodar ANTES de ler
    /// o formato do input (o processamento muda o formato do node). Erro não é
    /// fatal — a captura segue crua, como sempre foi.
    private func applyVoiceProcessingIfRequested() {
        guard Self.isVoiceProcessingRequested(), let engine, !engine.supportsDirectDeviceBinding else { return }
        do {
            try engine.setVoiceProcessingEnabled(true)
            logger.info("Voice Processing habilitado no input")
        } catch {
            logger.error("Voice Processing indisponível: \(error.localizedDescription, privacy: .private)")
        }
    }

    /// Houve clipping na captação nos últimos instantes? (UI: "mic muito alto")
    nonisolated func isInputClipping() -> Bool {
        audioLevelMonitor.isClippingRecently()
    }

    /// Instala o tap que alimenta `samplesBuffer` e atualiza `audioLevelMonitor`.
    /// Extraído para ser reutilizado por `configureAndStartEngine` e `warmUp`.
    ///
    /// bufferSize=512 (em vez do default 4096): a 48 kHz, o HAL acumula ~11 ms
    /// de áudio antes do primeiro callback, contra ~85 ms com 4096. Corte direto
    /// de ~74 ms na latência percebida até o primeiro sample chegar. Custo: mais
    /// callbacks/s (~94 vs ~12), cada um ainda é barato (RMS via vDSP + resample).
    private func installTap() {
        guard let engine else { return }
        // Capturas nonisolated dos helpers usados pelo tap — evitam cruzar o actor
        // no hotpath (o tap roda na render thread, não no actor).
        let mainBuffer = samplesBuffer
        let ringBuffer = preRollBuffer
        let recordingFlag = isRecordingToMain
        let levelMonitor = audioLevelMonitor
        let resampler = streamResampler
        let errors = resampleErrors
        let firstSampleLatch = firstSampleScheduled
        let firstResampleLatch = firstResampleLogged
        let liveEmitter = liveSampleEmitter
        let generation = engineGeneration
        let timestampProvider = now
        let timedHandler = timedSamplesHandler

        engine.installInputTap { [weak self] avBuffer, audioTime in
            let tapTime = timestampProvider()
            let recording = recordingFlag.current

            // Nível de áudio só é publicado durante gravação ativa — evita
            // que a UI (ou qualquer consumidor) veja atividade enquanto o
            // engine está apenas em hot window alimentando o pre-roll.
            if recording, let channelData = avBuffer.floatChannelData?[0] {
                let frameLength = Int(avBuffer.frameLength)
                if frameLength > 0 {
                    var sumOfSquares: Float = 0
                    vDSP_svesq(channelData, 1, &sumOfSquares, vDSP_Length(frameLength))
                    let rms = sqrt(sumOfSquares / Float(frameLength))
                    // Pico do buffer alimenta o aviso de clipping ("mic muito
                    // alto") — distorção na captação não tem conserto depois.
                    var peak: Float = 0
                    vDSP_maxmgv(channelData, 1, &peak, vDSP_Length(frameLength))
                    levelMonitor.update(AudioLevelNormalizer.normalizedRMS(rms), peak: peak)
                }
            }

            // Mede custo do PRIMEIRO resample (1× por sessão).
            let measureFirstResample = recording && firstResampleLatch.setIfZero()
            do {
                var sampleCount = 0
                var timedCopy: [Float]?
                var emittedLive: LiveSampleEmitter.PendingEmission?
                let consume: (UnsafeBufferPointer<Float>) -> Void = { span in
                    guard !span.isEmpty else { return }
                    sampleCount = span.count
                    // Ring de pre-roll é alimentado SEMPRE que o tap roda — serve
                    // tanto para cobrir o gap de abertura quanto para o gap entre
                    // gravações consecutivas dentro da mesma hot window.
                    ringBuffer.append(span, at: tapTime)
                    if recording {
                        // No modo combinado, a mistura é o único buffer completo:
                        // não duplica gravações longas em memória no microfone.
                        if timedHandler != nil {
                            timedCopy = Array(span)
                        } else {
                            mainBuffer.append(span)
                        }
                        emittedLive = liveEmitter.ingest(span)
                    }
                }
                if measureFirstResample {
                    let i = PerfSignposter.begin(.firstResample)
                    try resampler.process(avBuffer, consuming: consume)
                    PerfSignposter.end(i)
                } else {
                    try resampler.process(avBuffer, consuming: consume)
                }
                guard sampleCount > 0 else { return }
                // Callbacks externos rodam fora do lock do resampler/emitter.
                if let timedHandler, let timedCopy {
                    let hostStart = audioTime.isHostTimeValid
                        ? AVAudioTime.seconds(forHostTime: audioTime.hostTime)
                        : audioHostTime() - Double(sampleCount) / 16_000
                    timedHandler(TimestampedAudioChunk(startTime: hostStart, samples: timedCopy))
                }
                if let emittedLive {
                    liveEmitter.emit(emittedLive)
                }
                // Só confirma gravação após converter samples reais. Um tap
                // vazio/erro de formato não deve desarmar o watchdog.
                if recording && firstSampleLatch.setIfZero() {
                    PerfSignposter.mark(.firstTapCallback)
                    Task { [weak self] in
                        await self?.markFirstSampleIfNeeded(at: tapTime, generation: generation)
                    }
                }
            } catch {
                errors.increment()
            }
        }
    }

    /// Registra o timestamp do primeiro sample recebido após `engine.start()` e
    /// loga a latência. No-op depois do primeiro sample de cada sessão.
    /// Invoca `onFirstSampleCallback` (fora do actor) para notificar o chamador.
    private func markFirstSampleIfNeeded(at timestamp: CFAbsoluteTime, generation: UUID? = nil) {
        guard generation == nil || generation == engineGeneration,
              isRecordingToMain.current,
              let startedAt = startCalledTimestamp, timestamp >= startedAt,
              firstSampleTimestamp == nil else { return }
        firstSampleTimestamp = timestamp
        if let start = engineStartTimestamp {
            let delayMs = (timestamp - start) * 1000
            logger.info("markFirstSampleIfNeeded: primeiro sample após \(String(format: "%.1f", delayMs), privacy: .public)ms do engine.start()")
        }
        if let interval = startToFirstSampleInterval {
            PerfSignposter.end(interval)
            startToFirstSampleInterval = nil
        }
        let callback = onFirstSampleCallback
        onFirstSampleCallback = nil
        callback?()
    }

    /// Mantém a escrita no buffer principal ativa durante o drain curto.
    /// O tap pode entregar callbacks logo após a hotkey de stop; capturamos esses
    /// buffers em voo, mas não fazemos pós-roll baseado em silêncio para não
    /// atrasar o início da transcrição.
    @discardableResult
    private func drainPendingStopBuffers(
        metadata: [String: String] = [:],
        sleep: (UInt64) async -> Void = { nanoseconds in
            try? await Task.sleep(nanoseconds: nanoseconds)
        }
    ) async -> UInt64 {
        let drainNanoseconds = supportsDirectDeviceBinding
            ? Self.directBindingStopDrainNanoseconds
            : Self.stopDrainNanoseconds
        let interval = PerfSignposter.begin(.stopDrain, metadata: metadata)
        await sleep(drainNanoseconds)
        var endMetadata = metadata
        endMetadata["reason"] = "fixed_drain"
        endMetadata["waited_ms"] = String(format: "%.0f", Double(drainNanoseconds) / 1_000_000)
        PerfSignposter.end(interval, metadata: endMetadata)
        isRecordingToMain.set(false)
        return drainNanoseconds
    }

    /// Para a gravação, drena buffers em voo e volta para hot window.
    func stop() async -> [Float] {
        guard isRunning else {
            cancelRecoveryState()
            if let observer = configObserver {
                NotificationCenter.default.removeObserver(observer)
                configObserver = nil
            }
            engine?.removeInputTap()
            engine?.stop()
            engine = nil
            engineGeneration = UUID()
            currentResolvedDeviceIsBluetooth = false
            restoreSystemDefaultInput()
            streamResampler.reset()
            liveSampleEmitter.flush()
            liveSampleEmitter.deactivate()
            audioLevelMonitor.reset()
            // O engine pode ter sido derrubado no meio da gravação (config
            // change: AirPods auto-switch, device desconectado). O que já foi
            // capturado permanece no buffer principal — devolve em vez de
            // descartar a fala do usuário silenciosamente.
            let orphaned = samplesBuffer.drain()
            if !orphaned.isEmpty {
                logger.info("stop: engine caiu durante a gravação; recuperando \(orphaned.count, privacy: .public) samples do buffer")
            }
            return orphaned
        }

        guard isRecordingToMain.current else {
            liveSampleEmitter.deactivate()
            tearDownHotWindow()
            return []
        }

        await drainPendingStopBuffers(metadata: ["scope": "recording"])

        audioLevelMonitor.reset()

        let errorCount = resampleErrors.current
        if errorCount > 0 {
            logger.error("stop: \(errorCount, privacy: .public) buffers descartados por erro de resample nesta sessão")
        }

        let result = samplesBuffer.drain()
        liveSampleEmitter.flush()
        liveSampleEmitter.deactivate()
        preRollBuffer.clear()
        cancelRecoveryState()
        let resolvedIsBluetooth = currentResolvedDeviceIsBluetooth
            || (currentResolvedDeviceUID.map { isBluetoothTransportProvider($0) } ?? false)
        // Quando não houve override, o AVAudioEngine acompanha o default input do
        // sistema — se o default virou Bluetooth durante a gravação (mesmo com
        // deviceUID explícito igual ao default anterior), desmontamos o hot window.
        let currentDefaultIsBluetooth = isBluetoothDevice(uid: nil)
        let keepDirectBoundHotWindow = (engine?.supportsDirectDeviceBinding == true) && (currentDeviceUID != nil)
        if !isRunning || engine == nil || timedSamplesHandler != nil || overriddenDefaultInputDeviceID != nil || resolvedIsBluetooth || (!keepDirectBoundHotWindow && currentDefaultIsBluetooth) {
            // Desmonta o hot window imediatamente em modo combinado, quando
            // sobrescrevemos o default input global, ou em entrada Bluetooth
            // (devolve AirPods/headset para A2DP assim que a fala termina).
            tearDownHotWindow()
        } else {
            isHotWindowActive = true
            hotWindowDeviceUID = currentDeviceUID
            hotWindowResolvedDeviceUID = currentResolvedDeviceUID
            lastWarmUpTimestamp = now()
            armIdleCooldownIfNeeded()
        }
        return result
    }

    /// Benchmark determinístico para a regressão do stop sem tocar no HAL.
    /// Simula o tap entregando chunks finais durante o drain curto; todos devem
    /// sobreviver no buffer principal antes de desligarmos a escrita.
    func benchmarkStopDrainPreservesTrailingSamples(iterations: Int) async -> (preservedIterations: Int, elapsedMilliseconds: [Double]) {
        guard iterations > 0 else { return (0, []) }

        let leadingSamples = [Float](repeating: -0.25, count: 160) // 10 ms a 16 kHz.
        let trailingChunk = [Float](repeating: 0.75, count: 80) // 5 ms a 16 kHz.
        let callbacksDuringDrain = 4
        let expectedTrailingSampleCount = trailingChunk.count * callbacksDuringDrain
        let mainBuffer = samplesBuffer
        let recordingFlag = isRecordingToMain
        var preservedIterations = 0
        var elapsedMilliseconds: [Double] = []
        elapsedMilliseconds.reserveCapacity(iterations)

        for _ in 0..<iterations {
            mainBuffer.clear()
            recordingFlag.set(true)
            mainBuffer.append(leadingSamples)

            let startedAt = CFAbsoluteTimeGetCurrent()
            await drainPendingStopBuffers(metadata: ["scope": "benchmark"]) { _ in
                for _ in 0..<callbacksDuringDrain where recordingFlag.current {
                    mainBuffer.append(trailingChunk)
                    await Task.yield()
                }
            }
            elapsedMilliseconds.append((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)

            let samples = mainBuffer.drain()
            if samples.count == leadingSamples.count + expectedTrailingSampleCount,
               samples.suffix(expectedTrailingSampleCount).allSatisfy({ $0 == 0.75 }) {
                preservedIterations += 1
            }
        }

        return (preservedIterations, elapsedMilliseconds)
    }

    // MARK: - Observação de configuração do engine

    /// Observa mudanças de configuração do AVAudioEngine (device desconectado, route change, etc.)
    /// Invalida o engine para recriá-lo com o hardware e formato atuais no próximo start.
    ///
    /// IMPORTANTE: o observer é vinculado ao `engine` via `object:`, então precisa
    /// ser reinstalado sempre que recriamos o engine (em `start()` cold path e
    /// em `warmUp()`), senão ficaria pendurado no engine antigo e nunca dispararia.
    private func observeConfigurationChanges() {
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        guard let engine else { return }

        let generation = engineGeneration
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine.configurationChangeSource,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Task {
                await self.handleConfigurationChange(generation: generation)
            }
        }
    }

    /// Para captura graciosamente após mudança de configuração do engine
    /// Não tenta reinstalar tap — installTap lança NSException (não capturável em Swift)
    /// se o formato for incompatível após config change. O fluxo do AppState trata
    /// amostras vazias como "áudio curto" e volta para idle.
    private func handleConfigurationChange(generation: UUID? = nil) {
        guard generation == nil || generation == engineGeneration else { return }
        // Se o engine foi derrubado pelo sistema durante hot window (sem
        // gravação ativa), desmonta o hot — a próxima gravação cai no cold
        // path. É mais seguro que tentar reinstalar tap com formato antigo.
        if isHotWindowActive && !isRecordingToMain.current {
            let previousResolvedUID = hotWindowResolvedDeviceUID ?? hotWindowDeviceUID
            tearDownHotWindow()

            let currentDefaultUID = systemDefaultUIDProvider()
            let isBluetoothRoute = (previousResolvedUID.map { isBluetoothTransportProvider($0) } ?? false)
                || (currentDefaultUID.map { isBluetoothTransportProvider($0) } ?? false)
            if isBluetoothRoute {
                logger.info("handleConfigurationChange: hot window desmontado em rota Bluetooth — rewarm automático suprimido")
                return
            }

            let currentTime = now()
            hotWindowInvalidationTimestamps.removeAll {
                currentTime - $0 >= Self.hotWindowCircuitBreakerWindowSeconds || currentTime < $0
            }
            hotWindowInvalidationTimestamps.append(currentTime)

            if hotWindowInvalidationTimestamps.count >= Self.hotWindowCircuitBreakerThreshold {
                autoRewarmBlockedUntil = currentTime + Self.hotWindowCircuitBreakerWindowSeconds
                logger.warning("handleConfigurationChange: circuit breaker acionado (\(self.hotWindowInvalidationTimestamps.count) invalidações em <\(Int(Self.hotWindowCircuitBreakerWindowSeconds))s) — rewarm automático suspenso")
                return
            }

            scheduleHotWindowInvalidatedCallback()
            logger.debug("handleConfigurationChange: hot window derrubado pelo HAL, desmontando e agendando notificação")
            return
        }

        guard isRunning else { return }

        // `start()` ainda está abrindo o engine (troca de default ou retry).
        guard engineStartTimestamp != nil else { return }

        // Ignorar mudanças ocorridas durante estabilização do engine (antes do
        // primeiro sample chegar no tap). Nesse intervalo o HAL ainda está
        // negociando formato com o device recém-selecionado e dispara
        // `AVAudioEngineConfigurationChange` como parte do setup normal.
        // Parar o engine aqui deixa o app preso em "Preparando microfone..."
        // porque o tap nunca chega a receber o primeiro buffer. Regressão
        // intermitente introduzida na Onda 1 (reinstalação do observer em
        // warmUp expôs mais esses callbacks benignos).
        guard firstSampleTimestamp != nil || !(engine?.isRunning ?? false) else {
            logger.debug("handleConfigurationChange: ignorado (pré-primeiro-sample, HAL estabilizando)")
            return
        }

        // Engine derrubado antes do primeiro sample — ou logo após em Bluetooth
        // (AirPods alternando A2DP 48 kHz <-> HFP 24 kHz derrubam o engine mesmo
        // depois dos primeiros buffers). Sem religar, o usuário perde a gravação.
        if (firstSampleTimestamp == nil || currentResolvedDeviceIsBluetooth), recoverCapture() { return }

        endInterruptedCapture()
    }

    private func endInterruptedCapture() {
        cancelRecoveryState()
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        engine?.stop()
        engine?.removeInputTap()
        engine = nil
        engineGeneration = UUID()
        isRunning = false
        isRecordingToMain.set(false)
        currentResolvedDeviceIsBluetooth = false
        audioLevelMonitor.reset()
        streamResampler.reset()
        if isHotWindowActive {
            isHotWindowActive = false
            hotWindowDeviceUID = nil
            hotWindowResolvedDeviceUID = nil
            preRollBuffer.clear()
        }
    }

    /// Reabre a captura com engine novo, no formato atual do HAL. Limitado por
    /// sessão para não entrar em loop com um device instável; esgotado o limite,
    /// o watchdog do controller segue para o próximo microfone ou encerra a fala.
    /// Só religa no mesmo microfone: se o padrão mudou (AirPods desconectados),
    /// quem escolhe o próximo é o controller, que respeita os bloqueados.
    private func recoverCapture() -> Bool {
        let canRecoverSameDevice: Bool
        if let explicitUID = currentDeviceUID, supportsDirectDeviceBinding {
            canRecoverSameDevice = (try? defaultInputAccessor.findDeviceID(explicitUID)) != nil
        } else {
            canRecoverSameDevice = systemDefaultUIDProvider() == currentResolvedDeviceUID
        }
        guard startupRecoveryAttempts < Self.maxStartupRecoveryAttempts,
              canRecoverSameDevice else { return false }
        startupRecoveryAttempts += 1
        lastRecoveryTimestamp = now()
        let isPostFirstSample = firstSampleTimestamp != nil
        engine?.stop()
        engine?.removeInputTap()
        streamResampler.reset()
        if !isPostFirstSample {
            firstSampleScheduled.reset()
            firstResampleLogged.reset()
        }
        // No AVAudioEngine, reter a instância anterior durante a abertura do novo
        // engine evita queda de refcount (teardown imediato de eSCO). No HALInputAudioEngine,
        // stop() já libera o AudioUnit diretamente.
        let keepPreviousEngine = currentResolvedDeviceIsBluetooth && !(engine?.supportsDirectDeviceBinding == true)
        replaceEngine(keepPreviousEngineForRecovery: keepPreviousEngine)
        observeConfigurationChanges()
        do {
            if engine?.supportsDirectDeviceBinding == true {
                try engine?.bindInputDevice(uniqueID: currentDeviceUID)
            }
            try openEngine(baseMeta: ["path": isPostFirstSample ? "bluetooth_recovery" : "startup_recovery"])
            // Mantém o engine anterior vivo até o novo abrir o AUHAL para evitar
            // teardown imediato de eSCO (ping-pong tsco -> tacl -> tsco).
            retainedEngineDuringRecovery = nil
            logger.notice("recoverCapture: microfone religado (tentativa \(self.startupRecoveryAttempts, privacy: .public), posPrimeiroSample=\(isPostFirstSample, privacy: .public))")
            return true
        } catch {
            logger.error("recoverCapture: falhou (\(String(describing: error), privacy: .private))")
            guard startupRecoveryAttempts < Self.maxStartupRecoveryAttempts else { return false }
            // O HAL ainda está renegociando o formato: mesma espera do `start()`.
            let generation = engineGeneration
            recoveryRetryTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    return
                }
                await self?.retryStartupRecovery(generation: generation)
            }
            return true
        }
    }

    private func retryStartupRecovery(generation: UUID) {
        guard generation == engineGeneration, !Task.isCancelled, isRunning, isRecordingToMain.current,
              !isHotWindowActive, (firstSampleTimestamp == nil || currentResolvedDeviceIsBluetooth),
              !(engine?.isRunning ?? false) else { return }
        recoveryRetryTask = nil
        if !recoverCapture() { endInterruptedCapture() }
    }

    /// Exposto para testes — simula uma mudança de configuração do engine
    func simulateConfigurationChange() {
        handleConfigurationChange()
    }

    // MARK: - Seleção de device

    /// Troca temporariamente o default input device do HAL para o device desejado.
    /// Salva o default original em `originalDefaultInputDeviceID` para que `stop()`
    /// restaure o estado do sistema.
    ///
    /// Histórico: o caminho anterior manipulava `kAudioOutputUnitProperty_CurrentDevice`
    /// diretamente no `audioUnit` do `engine.inputNode`. Esse padrão sofre do bug
    /// -10868 (`kAudioUnitErr_FormatNotSupported`) no `engine.start()` — o `AUGraphParser`
    /// detecta mismatch entre o formato cacheado do node (lazy-init com o device
    /// anterior) e o HAL recém-trocado, mesmo com `AudioUnitUninitialize`/`Initialize`.
    /// Trocar o default do sistema e deixar o `AVAudioEngine` nascer já com o device
    /// correto evita o mismatch.
    private func overrideSystemDefaultInput(uniqueID: String, scope: String) async throws {
        let meta: [String: String] = ["scope": scope]
        let interval = PerfSignposter.begin(.overrideDefaultInput, metadata: meta)
        defer {
            PerfSignposter.end(interval, metadata: meta)
        }

        let deviceID = try defaultInputAccessor.findDeviceID(uniqueID)
        let current = defaultInputAccessor.currentID()
        logger.debug("overrideSystemDefaultInput: default atual=\(String(describing: current)) alvo=\(deviceID) uid=\(uniqueID, privacy: .private)")

        if let current, current == deviceID {
            // Já é o default — nada a trocar. NÃO limpa `originalDefaultInputDeviceID`:
            // no retry pós -10868 a troca já aconteceu na 1ª tentativa e limpar
            // aqui perderia o default original do usuário (stop nunca restauraria).
            return
        }

        try defaultInputAccessor.setID(deviceID)
        defaultInputOverrideGeneration &+= 1
        let generation = defaultInputOverrideGeneration
        if originalDefaultInputDeviceID == nil || current != overriddenDefaultInputDeviceID {
            originalDefaultInputDeviceID = current
        }
        overriddenDefaultInputDeviceID = deviceID

        // A troca do default propaga ASSÍNCRONO no HAL. Criar o AVAudioEngine
        // antes dela assentar liga o inputNode no device ANTIGO — a gravação
        // "funciona" mas capta o mic errado (ou silêncio). Espera cooperativa curta
        // até o HAL refletir o novo default (tipicamente < 30 ms; teto de 300 ms).
        let deadline = CFAbsoluteTimeGetCurrent() + 0.3
        while defaultInputAccessor.currentID() != deviceID,
              CFAbsoluteTimeGetCurrent() < deadline,
              generation == defaultInputOverrideGeneration,
              !Task.isCancelled {
            do {
                try await Task.sleep(for: .milliseconds(10))
            } catch {
                break
            }
        }
        if Task.isCancelled {
            if generation == defaultInputOverrideGeneration {
                restoreSystemDefaultInput()
            }
            throw CancellationError()
        }
        guard generation == defaultInputOverrideGeneration else { return }
        if defaultInputAccessor.currentID() != deviceID {
            logger.error("overrideSystemDefaultInput: HAL não refletiu o novo default em 300ms (uid=\(uniqueID, privacy: .private)) — engine pode nascer no device antigo")
        }

        logger.debug("overrideSystemDefaultInput: default trocado para deviceID=\(deviceID); original=\(String(describing: current)) salvo para restauração")
    }

    /// Restaura o default input device ao valor salvo em `originalDefaultInputDeviceID`.
    /// Idempotente — no-op se nada foi salvo.
    private func restoreSystemDefaultInput() {
        defaultInputOverrideGeneration &+= 1
        defer {
            originalDefaultInputDeviceID = nil
            overriddenDefaultInputDeviceID = nil
        }
        // Não desfaz uma escolha feita pelo usuário/macOS após a nossa troca
        // temporária (por exemplo, conectar ou retirar os AirPods).
        guard let original = Self.restorationDeviceID(
            original: originalDefaultInputDeviceID,
            overridden: overriddenDefaultInputDeviceID,
            current: defaultInputAccessor.currentID()
        ) else { return }
        do {
            try defaultInputAccessor.setID(original)
            logger.debug("restoreSystemDefaultInput: restaurado para deviceID=\(original)")
        } catch {
            logger.error("restoreSystemDefaultInput: falhou restaurar para deviceID=\(original) erro=\(String(describing: error), privacy: .private)")
        }
    }

    nonisolated static func restorationDeviceID(
        original: AudioDeviceID?, overridden: AudioDeviceID?, current: AudioDeviceID?
    ) -> AudioDeviceID? {
        guard let original, original != kAudioObjectUnknown,
              let overridden, overridden != kAudioObjectUnknown,
              current == overridden else { return nil }
        return original
    }

    nonisolated static func currentCoreAudioDefaultInputDeviceID() -> AudioDeviceID? {
        var deviceID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address, 0, nil, &size, &deviceID
        )
        return status == noErr ? deviceID : nil
    }

    private nonisolated static func setCoreAudioDefaultInputDeviceID(_ deviceID: AudioDeviceID) throws {
        var target = deviceID
        let size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address, 0, nil, size, &target
        )
        guard status == noErr else {
            logger.error("setDefaultInputDeviceID: falhou status=\(status) deviceID=\(deviceID)")
            throw AudioCaptureError.audioUnitSetPropertyFailed(status: status, uid: "DefaultInputDevice", deviceID: deviceID)
        }
    }

    /// Busca o AudioDeviceID do CoreAudio pelo uniqueID do AVCaptureDevice
    nonisolated static func findCoreAudioDeviceID(for uniqueID: String) throws -> AudioDeviceID {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress, 0, nil, &dataSize
        )
        let deviceCount = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: 0, count: deviceCount)
        AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress, 0, nil, &dataSize, &devices
        )

        // Coleta todos os uids encontrados para diagnóstico em caso de miss
        var allFoundUIDs: [String] = []

        for deviceID in devices {
            var uidRef: Unmanaged<CFString>?
            var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var uidAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceUID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let status = withUnsafeMutablePointer(to: &uidRef) { ptr in
                AudioObjectGetPropertyData(deviceID, &uidAddress, 0, nil, &uidSize, ptr)
            }
            // kAudioDevicePropertyDeviceUID entrega CFString retido (+1); takeRetainedValue evita vazamento.
            guard status == noErr, let uid = uidRef?.takeRetainedValue() else { continue }
            let uidString = uid as String
            allFoundUIDs.append(uidString)
            if uidString == uniqueID {
                return deviceID
            }
        }

        // Miss: loga o uid alvo + todos os uids disponíveis no Core Audio
        // para identificar instantaneamente mismatch entre AVFoundation e Core Audio
        logger.error("findAudioDeviceID: uid alvo '\(uniqueID, privacy: .private)' NÃO encontrado. UIDs do Core Audio: \(allFoundUIDs.joined(separator: ", "), privacy: .private)")
        throw AudioCaptureError.coreAudioDeviceNotFound(uid: uniqueID)
    }
}
