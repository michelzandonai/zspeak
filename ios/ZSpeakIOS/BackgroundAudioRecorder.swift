@preconcurrency import AVFoundation
import Foundation
import os
import UIKit

enum BackgroundAudioRecorderError: LocalizedError {
    case microphonePermissionDenied
    case invalidInputFormat
    case converterUnavailable

    var errorDescription: String? {
        switch self {
        case .microphonePermissionDenied:
            return "Permissão de microfone negada. Libere em Ajustes > Privacidade > Microfone."
        case .invalidInputFormat:
            return "Hardware de microfone indisponível neste dispositivo."
        case .converterUnavailable:
            return "Não foi possível preparar o conversor de áudio para 16 kHz."
        }
    }
}

/// Acumulador thread-safe de samples em RAM (16 kHz mono Float32) usado pelo tap do `AVAudioEngine`.
final class SampleAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private let capturingFlag = OSAllocatedUnfairLock(initialState: false)
    private var samples: [Float] = []
    private var capturing = false
    private var sampleLimit: Int?
    private var onLimitReached: (@Sendable () -> Void)?
    private var rms: Float = 0
    private var receivedBufferCount: Int = 0

    private let targetFormat: AVAudioFormat
    private let levelChannel: SharedAudioLevelChannel
    private var converter: AVAudioConverter?
    private var converterSourceFormat: AVAudioFormat?
    private var chunkHandler: (@Sendable ([Float]) -> Void)?

    init(levelChannel: SharedAudioLevelChannel = .shared) {
        self.levelChannel = levelChannel
        self.targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: PCM16AudioEncoder.targetSampleRate,
            channels: 1,
            interleaved: false
        )!
    }

    func prepare(inputFormat: AVAudioFormat) {
        lock.lock()
        defer { lock.unlock() }
        if converterSourceFormat != inputFormat {
            converter = AVAudioConverter(from: inputFormat, to: targetFormat)
            converterSourceFormat = inputFormat
        }
    }

    func setChunkHandler(_ handler: (@Sendable ([Float]) -> Void)?) {
        lock.lock()
        chunkHandler = handler
        lock.unlock()
    }

    func beginCapture(sampleLimit: Int? = nil, onLimitReached: (@Sendable () -> Void)? = nil) {
        lock.lock()
        self.sampleLimit = sampleLimit
        self.onLimitReached = onLimitReached
        samples.removeAll(keepingCapacity: true)
        samples.reserveCapacity(16_000 * 15)
        rms = 0
        receivedBufferCount = 0
        converter?.reset()
        capturing = true
        capturingFlag.withLock { $0 = true }
        lock.unlock()
    }

    func finishCapture() -> [Float] {
        capturingFlag.withLock { $0 = false }
        lock.lock()
        capturing = false
        rms = 0
        chunkHandler = nil
        onLimitReached = nil
        let captured = samples
        samples.removeAll(keepingCapacity: false)
        lock.unlock()
        levelChannel.reset()
        return captured
    }

    func cancelCapture() {
        capturingFlag.withLock { $0 = false }
        lock.lock()
        capturing = false
        rms = 0
        chunkHandler = nil
        onLimitReached = nil
        samples.removeAll(keepingCapacity: false)
        lock.unlock()
        levelChannel.reset()
    }

    func snapshotForPreview(maxDurationSeconds: Double = 12) -> (samples: [Float], totalSamples: Int, truncated: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard capturing else {
            return ([], 0, false)
        }
        let total = samples.count
        let maxSamples = max(1, Int(PCM16AudioEncoder.targetSampleRate * maxDurationSeconds))
        if total <= maxSamples {
            return (samples, total, false)
        }
        let start = total - maxSamples
        return (Array(samples[start..<total]), total, true)
    }

    func currentRMS() -> Float {
        lock.lock()
        let value = capturing ? rms : 0
        lock.unlock()
        return value
    }

    func hasReceivedBuffers() -> Bool {
        lock.lock()
        let received = capturing && receivedBufferCount > 0
        lock.unlock()
        return received
    }

    func append(buffer: AVAudioPCMBuffer) {
        // Fast path em standby: retorna em nanosegundos sem alocações nem conversão de áudio.
        guard capturingFlag.withLock({ $0 }), buffer.frameLength > 0 else { return }

        lock.lock()
        let isActive = capturing
        let activeConverter = converter
        let target = targetFormat
        lock.unlock()

        guard isActive else { return }

        let formatMatches: Bool = {
            lock.lock()
            let matches = (converterSourceFormat == buffer.format)
            lock.unlock()
            return matches
        }()

        var mono16k: [Float]
        if formatMatches, let activeConverter, buffer.format.sampleRate > 0 {
            mono16k = Self.convert(buffer: buffer, converter: activeConverter, targetFormat: target)
            if mono16k.isEmpty, let channel = buffer.floatChannelData?[0] {
                let raw = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
                mono16k = PCM16AudioEncoder.resampleTo16kMono(raw, sourceSampleRate: buffer.format.sampleRate)
            }
        } else if let channel = buffer.floatChannelData?[0] {
            prepare(inputFormat: buffer.format)
            let raw = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            mono16k = PCM16AudioEncoder.resampleTo16kMono(raw, sourceSampleRate: buffer.format.sampleRate)
        } else {
            return
        }

        guard !mono16k.isEmpty else { return }
        let level = PCM16AudioEncoder.normalizedRMS(mono16k)

        var shouldPublish = false
        var activeChunkHandler: (@Sendable ([Float]) -> Void)?
        var reachedLimit: (@Sendable () -> Void)?
        lock.lock()
        if capturing {
            if let sampleLimit {
                let remaining = max(0, sampleLimit - samples.count)
                if mono16k.count >= remaining {
                    mono16k = Array(mono16k.prefix(remaining))
                    reachedLimit = onLimitReached
                    onLimitReached = nil
                    capturingFlag.withLock { $0 = false }
                }
            }
            samples.append(contentsOf: mono16k)
            rms = level
            receivedBufferCount += 1
            shouldPublish = true
            activeChunkHandler = chunkHandler
        }
        lock.unlock()
        if shouldPublish {
            levelChannel.publish(level: level)
            activeChunkHandler?(mono16k)
            reachedLimit?()
        }
    }

    private static func convert(
        buffer: AVAudioPCMBuffer,
        converter: AVAudioConverter,
        targetFormat: AVAudioFormat
    ) -> [Float] {
        let ratio = targetFormat.sampleRate / max(1, buffer.format.sampleRate)
        let capacity = max(1, AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 32)
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
            return []
        }

        var error: NSError?
        var consumed = false
        converter.convert(to: outputBuffer, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }

        guard error == nil,
              outputBuffer.frameLength > 0,
              let floatData = outputBuffer.floatChannelData?[0]
        else {
            return []
        }

        return Array(UnsafeBufferPointer(start: floatData, count: Int(outputBuffer.frameLength)))
    }
}

/// Geradores de callbacks de áudio isolados de `@MainActor` para evitar assertion do Swift 6
/// quando executados na thread real-time `AURemoteIO::IOThread`.
enum BackgroundAudioDSP {
    static func makeInputTapBlock(accumulator: SampleAccumulator) -> AVAudioNodeTapBlock {
        { buffer, _ in
            accumulator.append(buffer: buffer)
        }
    }

    /// Amplitude do sinal inaudível contínuo em standby (~ -82 dBFS, ±2–3 LSB em PCM16).
    /// Usa padrão em banda `Fs/4` (`+a, +a, -a, -a`, DC offset zero) para não ser zerado por filtros
    /// passa-baixa em Nyquist (`Fs/2`) nem classificado como silêncio pelo `audiomxd`.
    static let standbyKeepAliveAmplitude: Float = 8e-5

    static func makeSilentRenderBlock() -> AVAudioSourceNodeRenderBlock {
        let amplitude = standbyKeepAliveAmplitude
        return { isSilence, _, frameCount, audioBufferList in
            isSilence.pointee = false
            let frames = Int(frameCount)
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            for buffer in abl {
                guard let ptr = buffer.mData else { continue }
                let byteCount = Int(buffer.mDataByteSize)
                let floatCount = byteCount / MemoryLayout<Float>.size
                guard frames > 0, byteCount == floatCount * MemoryLayout<Float>.size, floatCount >= frames else {
                    memset(ptr, 0, byteCount)
                    continue
                }
                let samples = ptr.assumingMemoryBound(to: Float.self)
                let quadCount = floatCount / 4
                for quad in 0..<quadCount {
                    let base = quad * 4
                    samples[base] = amplitude
                    samples[base + 1] = amplitude
                    samples[base + 2] = -amplitude
                    samples[base + 3] = -amplitude
                }
                let remStart = quadCount * 4
                let rem = floatCount - remStart
                if rem >= 2 {
                    samples[remStart] = amplitude
                    samples[remStart + 1] = -amplitude
                    if rem == 3 {
                        samples[remStart + 2] = 0
                    }
                } else if rem == 1 {
                    samples[remStart] = 0
                }
            }
            return noErr
        }
    }

    static func requestSystemRecordPermission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }
}

/// Gerencia `AVAudioEngine` com sessão persistente em background (silent keep-alive)
/// para iniciar e encerrar gravações em milissegundos a partir do teclado customizado.
@MainActor
final class BackgroundAudioRecorder {
    private var engine: AVAudioEngine?
    private var keepAliveNode: AVAudioSourceNode?
    private let levelChannel: SharedAudioLevelChannel
    private let accumulator: SampleAccumulator
    private var needsReconfigure = false
    private var isAudioSessionConfigured = false
    private var shouldKeepRunning = false
    private var isTransitioningAudioMode = false
    private var didInterruptExternalAudio = false
    private var recoveryTask: Task<Void, Never>?
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    var onEngineRecovered: (@MainActor () -> Void)?
    var onSessionDeactivatedBySystem: (@MainActor () -> Void)?
    var onCapturedSamples: (@Sendable ([Float]) -> Void)?
    var onRemoteLimitReached: (@Sendable () -> Void)?
    nonisolated static let remoteSampleLimit = 16_000 * 60 * 10
    nonisolated static let localSampleLimit = 16_000 * 60 * 10

    nonisolated static func effectiveSampleLimit(hasLimitHandler: Bool) -> Int {
        hasLimitHandler ? remoteSampleLimit : localSampleLimit
    }
    private(set) var isEngineRunning = false
    private(set) var isCapturing = false
    private(set) var isInputTapInstalled = false
    private var installedTapFormat: AVAudioFormat?
    nonisolated static let standbyIOBufferDurationSeconds: TimeInterval = 0.15
    nonisolated static let recordingIOBufferDurationSeconds: TimeInterval = 0.04
    nonisolated static var preferredIOBufferDurationSeconds: TimeInterval { standbyIOBufferDurationSeconds }
    nonisolated static let recoveryBackoffDelaysMs: [UInt64] = [150, 500, 1200, 2500, 5000]
    var isLiveAudioRunning: Bool {
        isEngineRunning && engine?.isRunning == true
    }
    var hasReceivedAudioBuffers: Bool {
        accumulator.hasReceivedBuffers()
    }

    init(levelChannel: SharedAudioLevelChannel = .shared) {
        self.levelChannel = levelChannel
        self.accumulator = SampleAccumulator(levelChannel: levelChannel)
        registerAudioNotifications()
    }

    deinit {
        let center = NotificationCenter.default
        for observer in observers {
            center.removeObserver(observer)
        }
    }

    nonisolated static var standbyCategoryOptions: AVAudioSession.CategoryOptions {
        [.defaultToSpeaker, .allowBluetoothA2DP, .mixWithOthers]
    }

    nonisolated static var recordingCategoryOptions: AVAudioSession.CategoryOptions {
        // Mantém `.mixWithOthers` + Bluetooth (HFP/A2DP) para não pausar música/podcasts de fundo ao ditar.
        [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP, .mixWithOthers]
    }

    nonisolated static var activeCategoryOptions: AVAudioSession.CategoryOptions {
        standbyCategoryOptions
    }

    nonisolated static func shouldReconfigure(forRouteChangeReason reason: AVAudioSession.RouteChangeReason?) -> Bool {
        reason == .newDeviceAvailable || reason == .oldDeviceUnavailable
    }

    private func registerAudioNotifications() {
        let center = NotificationCenter.default
        let interruptObs = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let interruptionType = rawType.flatMap { AVAudioSession.InterruptionType(rawValue: $0) }
            let rawReason = note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt
            let interruptionReason = rawReason.flatMap { AVAudioSession.InterruptionReason(rawValue: $0) }
            Task { @MainActor [weak self] in
                guard let self, !self.isTransitioningAudioMode else { return }
                if interruptionType == .began {
                    // Em standby sem tap de entrada, ignorar mute do microfone evita pausar o keep-alive à toa.
                    if interruptionReason == .builtInMicMuted && !self.isCapturing {
                        return
                    }
                    self.needsReconfigure = true
                    self.engine?.pause()
                } else if interruptionType == .ended, self.shouldKeepRunning {
                    self.recoverEngineWithBackoff(delaysMs: Self.recoveryBackoffDelaysMs)
                }
            }
        }
        let routeObs = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let rawReason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let reason = rawReason.flatMap { AVAudioSession.RouteChangeReason(rawValue: $0) }
            guard Self.shouldReconfigure(forRouteChangeReason: reason) else {
                return
            }
            Task { @MainActor [weak self] in
                guard let self, !self.isTransitioningAudioMode else { return }
                self.scheduleEngineRecoveryIfIdle()
            }
        }
        let configObs = center.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isTransitioningAudioMode else { return }
                self.scheduleEngineRecoveryIfIdle()
            }
        }
        let resetObs = center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isAudioSessionConfigured = false
                if !self.isTransitioningAudioMode {
                    self.scheduleEngineRecoveryIfIdle()
                }
            }
        }
        observers = [interruptObs, routeObs, configObs, resetObs]
    }

    private func scheduleEngineRecoveryIfIdle() {
        needsReconfigure = true
        guard shouldKeepRunning, !isCapturing, engine?.isRunning != true, recoveryTask == nil else { return }
        recoverEngineWithBackoff(delaysMs: Self.recoveryBackoffDelaysMs)
    }

    private func recoverEngineWithBackoff(delaysMs: [UInt64]) {
        recoveryTask?.cancel()
        recoveryTask = Task { @MainActor [weak self] in
            final class BackgroundTaskBox: @unchecked Sendable {
                var id: UIBackgroundTaskIdentifier = .invalid
            }
            let bgBox = BackgroundTaskBox()
            bgBox.id = UIApplication.shared.beginBackgroundTask(withName: "zspeak.recoverAudio") {
                Task { @MainActor in
                    if bgBox.id != .invalid {
                        UIApplication.shared.endBackgroundTask(bgBox.id)
                        bgBox.id = .invalid
                    }
                }
            }
            defer {
                self?.recoveryTask = nil
                if bgBox.id != .invalid {
                    UIApplication.shared.endBackgroundTask(bgBox.id)
                    bgBox.id = .invalid
                }
            }

            for delay in delaysMs {
                try? await Task.sleep(for: .milliseconds(delay))
                guard let self, !Task.isCancelled, self.shouldKeepRunning, !self.isCapturing else { return }
                if self.engine?.isRunning == true {
                    self.isEngineRunning = true
                    self.needsReconfigure = false
                    self.onEngineRecovered?()
                    return
                }
                self.isTransitioningAudioMode = true
                let session = AVAudioSession.sharedInstance()
                try? session.setCategory(
                    .playAndRecord,
                    mode: .default,
                    options: Self.standbyCategoryOptions
                )
                try? session.setPreferredIOBufferDuration(Self.standbyIOBufferDurationSeconds)
                try? session.setActive(true)
                try? self.engine?.start()
                self.isTransitioningAudioMode = false
                if self.engine?.isRunning != true {
                    try? await self.warmUp(keepSessionActive: true)
                }
                if self.engine?.isRunning == true {
                    self.isEngineRunning = true
                    self.needsReconfigure = false
                    self.onEngineRecovered?()
                    return
                }
            }
            if let self, !Task.isCancelled, self.engine?.isRunning != true {
                self.isEngineRunning = false
            }
        }
    }

    func hasMicrophonePermission() -> Bool {
        AVAudioApplication.shared.recordPermission == .granted
    }

    func requestMicrophonePermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return true
        case .denied:
            return false
        case .undetermined:
            return await BackgroundAudioDSP.requestSystemRecordPermission()
        @unknown default:
            return false
        }
    }

    /// Sobe o engine e mantém o modo áudio em background ativo com saída silenciosa.
    func warmUp(keepSessionActive: Bool = false) async throws {
        let granted = await requestMicrophonePermission()
        guard granted else {
            throw BackgroundAudioRecorderError.microphonePermissionDenied
        }

        shouldKeepRunning = true

        if isEngineRunning, engine?.isRunning == true, !needsReconfigure {
            return
        }

        isTransitioningAudioMode = true
        defer { isTransitioningAudioMode = false }

        let session = AVAudioSession.sharedInstance()
        if !keepSessionActive || !isAudioSessionConfigured {
            try session.setCategory(
                .playAndRecord,
                mode: .default,
                options: Self.standbyCategoryOptions
            )
            // Mantém taxa nativa (~48 kHz) no standby para o sinal de keep-alive ficar em Nyquist ultrassônico (24 kHz).
            try? session.setPreferredIOBufferDuration(Self.standbyIOBufferDurationSeconds)
            try session.setActive(true)
            isAudioSessionConfigured = true
        } else {
            try? session.setCategory(
                .playAndRecord,
                mode: .default,
                options: Self.standbyCategoryOptions
            )
            try? session.setPreferredIOBufferDuration(Self.standbyIOBufferDurationSeconds)
            try? session.setActive(true)
        }

        try buildAndStartEngine()
    }

    private func buildAndStartEngine() throws {
        tearDownEngineOnly()
        levelChannel.prepare()

        let audioEngine = AVAudioEngine()
        let inputNode = audioEngine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw BackgroundAudioRecorderError.invalidInputFormat
        }

        accumulator.prepare(inputFormat: inputFormat)
        // Mantém o input tap removido em standby (instala apenas na captura ativa) para poupar bateria
        // e evitar microfone aberto ocioso; o keepAliveNode preserva o background mode quando ativo.
        inputNode.removeTap(onBus: 0)
        isInputTapInstalled = false
        installedTapFormat = nil

        // Nó de saída contínuo em -82 dBFS (em banda Fs/4) reforça o keep-alive do background mode "audio".
        let mixerFormat = audioEngine.mainMixerNode.outputFormat(forBus: 0)
        let silentFormat: AVAudioFormat
        if mixerFormat.sampleRate > 0 && mixerFormat.channelCount > 0 {
            silentFormat = mixerFormat
        } else {
            silentFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        }
        let sourceNode = AVAudioSourceNode(
            format: silentFormat,
            renderBlock: BackgroundAudioDSP.makeSilentRenderBlock()
        )
        audioEngine.attach(sourceNode)
        audioEngine.connect(sourceNode, to: audioEngine.mainMixerNode, format: silentFormat)
        // Mantém ganho 1.0 no mixer enquanto a fonte gera sinal inaudível em -82 dBFS, evitando suspensão pelo HAL/audiomxd.
        audioEngine.mainMixerNode.outputVolume = 1.0

        audioEngine.prepare()
        try audioEngine.start()

        self.keepAliveNode = sourceNode
        self.engine = audioEngine
        self.isEngineRunning = true
        self.needsReconfigure = false
    }

    private func installInputTapIfNeeded(forceReinstall: Bool = false) throws {
        guard let engine, engine.isRunning else {
            throw BackgroundAudioRecorderError.invalidInputFormat
        }
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw BackgroundAudioRecorderError.invalidInputFormat
        }
        if isInputTapInstalled && !forceReinstall && installedTapFormat == inputFormat {
            return
        }
        inputNode.removeTap(onBus: 0)
        accumulator.prepare(inputFormat: inputFormat)
        inputNode.installTap(
            onBus: 0,
            bufferSize: 2048,
            format: inputFormat,
            block: BackgroundAudioDSP.makeInputTapBlock(accumulator: accumulator)
        )
        isInputTapInstalled = true
        installedTapFormat = inputFormat
    }

    private func removeInputTapIfNeeded() {
        engine?.inputNode.removeTap(onBus: 0)
        isInputTapInstalled = false
        installedTapFormat = nil
    }

    func startCapture() async throws {
        let granted = await requestMicrophonePermission()
        guard granted else {
            throw BackgroundAudioRecorderError.microphonePermissionDenied
        }

        isTransitioningAudioMode = true
        defer { isTransitioningAudioMode = false }

        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playAndRecord,
                mode: .default,
                options: Self.recordingCategoryOptions
            )
            try? session.setPreferredIOBufferDuration(Self.recordingIOBufferDurationSeconds)
            try session.setActive(true)
            isAudioSessionConfigured = true
        } catch {
            // Fallback seguro se o iOS recusar a configuração principal em background: nunca impede gravar.
            try? session.setCategory(
                .playAndRecord,
                mode: .default,
                options: Self.standbyCategoryOptions.union(.allowBluetoothHFP)
            )
            try? session.setPreferredIOBufferDuration(Self.recordingIOBufferDurationSeconds)
            try? session.setActive(true)
        }
        didInterruptExternalAudio = false

        if isEngineRunning, engine?.isRunning == true {
            needsReconfigure = false
        } else {
            do {
                if let engine {
                    try engine.start()
                    isEngineRunning = true
                    needsReconfigure = false
                } else {
                    try buildAndStartEngine()
                }
            } catch {
                try buildAndStartEngine()
            }
        }

        levelChannel.prepare()
        accumulator.setChunkHandler(onCapturedSamples)
        let limit = Self.effectiveSampleLimit(hasLimitHandler: onRemoteLimitReached != nil)
        accumulator.beginCapture(sampleLimit: limit, onLimitReached: onRemoteLimitReached)
        do {
            try installInputTapIfNeeded()
        } catch {
            try buildAndStartEngine()
            accumulator.beginCapture(sampleLimit: limit, onLimitReached: onRemoteLimitReached)
            try installInputTapIfNeeded()
        }
        isCapturing = true
    }

    func stopCaptureSamples() -> [Float] {
        isCapturing = false
        let captured = accumulator.finishCapture()
        // Remove o tap do microfone imediatamente ao encerrar a captura para evitar consumo em standby.
        removeInputTapIfNeeded()
        restoreStandbyAfterCapture()
        return captured
    }

    func stopCapturePCM16() -> Data {
        let samples = stopCaptureSamples()
        let normalized = PCM16AudioEncoder.normalizeForSpeech(samples)
        return PCM16AudioEncoder.encodePCM16LE(normalized)
    }

    func snapshotPCM16ForPreview(maxDurationSeconds: Double = 12) -> (data: Data, totalSamples: Int, truncated: Bool) {
        let snapshot = accumulator.snapshotForPreview(maxDurationSeconds: maxDurationSeconds)
        guard !snapshot.samples.isEmpty else {
            return (Data(), 0, false)
        }
        let normalized = PCM16AudioEncoder.normalizeForSpeech(snapshot.samples)
        return (PCM16AudioEncoder.encodePCM16LE(normalized), snapshot.totalSamples, snapshot.truncated)
    }

    func cancelCapture() {
        isCapturing = false
        accumulator.cancelCapture()
        removeInputTapIfNeeded()
        restoreStandbyAfterCapture()
    }

    private func restoreStandbyAfterCapture() {
        didInterruptExternalAudio = false

        guard shouldKeepRunning else {
            // Desativação rápida imediata ao concluir fora do standby, devolvendo áudio externo e poupando bateria.
            tearDownEngineOnly()
            isAudioSessionConfigured = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            return
        }

        isTransitioningAudioMode = true
        defer { isTransitioningAudioMode = false }

        final class BackgroundTaskBox: @unchecked Sendable {
            var id: UIBackgroundTaskIdentifier = .invalid
        }
        let bgBox = BackgroundTaskBox()
        bgBox.id = UIApplication.shared.beginBackgroundTask(withName: "zspeak.restoreStandby") {
            Task { @MainActor in
                if bgBox.id != .invalid {
                    UIApplication.shared.endBackgroundTask(bgBox.id)
                    bgBox.id = .invalid
                }
            }
        }
        defer {
            if bgBox.id != .invalid {
                UIApplication.shared.endBackgroundTask(bgBox.id)
                bgBox.id = .invalid
            }
        }

        // Restaura categoria standby com `.mixWithOthers` e buffer longo (economia de bateria) sem input tap ativo.
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(
            .playAndRecord,
            mode: .default,
            options: Self.standbyCategoryOptions
        )
        try? session.setPreferredIOBufferDuration(Self.standbyIOBufferDurationSeconds)
        try? session.setActive(true)

        if engine?.isRunning != true {
            do {
                if let engine {
                    try engine.start()
                    isEngineRunning = true
                    needsReconfigure = false
                } else {
                    try buildAndStartEngine()
                }
            } catch {
                try? buildAndStartEngine()
            }
        }
    }

    func currentLevel() -> Float {
        accumulator.currentRMS()
    }

    private func tearDownEngineOnly() {
        isCapturing = false
        removeInputTapIfNeeded()
        accumulator.cancelCapture()
        levelChannel.reset()
        if let engine {
            engine.stop()
            engine.reset()
        }
        keepAliveNode = nil
        engine = nil
        isEngineRunning = false
    }

    func stopEngine() {
        shouldKeepRunning = false
        didInterruptExternalAudio = false
        recoveryTask?.cancel()
        recoveryTask = nil
        tearDownEngineOnly()
        isAudioSessionConfigured = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
