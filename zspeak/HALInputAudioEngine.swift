import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
import os.log

private let logger = Logger(subsystem: "com.zspeak", category: "HALInputAudioEngine")

/// Caixa thread-safe para o callback do tap (lida na render thread sem adquirir locks de ciclo de vida).
private final class HALTapBox: @unchecked Sendable {
    private var lock = os_unfair_lock()
    private var block: AVAudioNodeTapBlock?

    func set(_ newBlock: AVAudioNodeTapBlock?) {
        os_unfair_lock_lock(&lock)
        block = newBlock
        os_unfair_lock_unlock(&lock)
    }

    func current() -> AVAudioNodeTapBlock? {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return block
    }
}

/// Contexto retido pelo engine durante toda a vida útil do `AudioUnit`.
/// Só é liberado depois de `AudioOutputUnitStop` + `AudioUnitUninitialize` +
/// `AudioComponentInstanceDispose` via `withExtendedLifetime`.
private final class HALRenderContext: @unchecked Sendable {
    let unit: AudioUnit
    let format: AVAudioFormat
    let tapBox: HALTapBox
    private var scratchBuffer: AVAudioPCMBuffer

    init(unit: AudioUnit, format: AVAudioFormat, maxFrames: UInt32, tapBox: HALTapBox) throws {
        self.unit = unit
        self.format = format
        self.tapBox = tapBox
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: maxFrames) else {
            throw AudioCaptureError.invalidFormat
        }
        self.scratchBuffer = buffer
    }

    func render(
        ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        inTimeStamp: UnsafePointer<AudioTimeStamp>,
        inBusNumber: UInt32,
        inNumberFrames: UInt32
    ) -> OSStatus {
        guard inNumberFrames > 0 else { return noErr }
        // Evita alocação na render thread caso um driver ignore MaximumFramesPerSlice.
        guard inNumberFrames <= scratchBuffer.frameCapacity else {
            return kAudioUnitErr_TooManyFramesToProcess
        }
        scratchBuffer.frameLength = inNumberFrames
        let byteSize = inNumberFrames * UInt32(MemoryLayout<Float>.size)
        let buffers = UnsafeMutableAudioBufferListPointer(scratchBuffer.mutableAudioBufferList)
        for index in buffers.indices {
            buffers[index].mDataByteSize = byteSize
        }

        let status = AudioUnitRender(
            unit,
            ioActionFlags,
            inTimeStamp,
            inBusNumber,
            inNumberFrames,
            scratchBuffer.mutableAudioBufferList
        )
        guard status == noErr else { return status }

        guard let tapBlock = tapBox.current() else { return noErr }
        let timestamp = inTimeStamp.pointee
        let flags = timestamp.mFlags
        let sampleTimeIsSafe = flags.contains(.sampleTimeValid)
            && timestamp.mSampleTime.isFinite
            && timestamp.mSampleTime >= Double(Int64.min)
            && timestamp.mSampleTime < Double(Int64.max)
        let audioTime: AVAudioTime
        if flags.contains(.hostTimeValid) && sampleTimeIsSafe {
            audioTime = AVAudioTime(
                hostTime: timestamp.mHostTime,
                sampleTime: AVAudioFramePosition(timestamp.mSampleTime),
                atRate: format.sampleRate
            )
        } else if flags.contains(.hostTimeValid) {
            audioTime = AVAudioTime(hostTime: timestamp.mHostTime)
        } else if sampleTimeIsSafe {
            audioTime = AVAudioTime(
                sampleTime: AVAudioFramePosition(timestamp.mSampleTime),
                atRate: format.sampleRate
            )
        } else {
            audioTime = AVAudioTime(hostTime: mach_absolute_time())
        }
        tapBlock(scratchBuffer, audioTime)
        return noErr
    }
}

private func halInputRenderCallback(
    inRefCon: UnsafeMutableRawPointer,
    ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    inTimeStamp: UnsafePointer<AudioTimeStamp>,
    inBusNumber: UInt32,
    inNumberFrames: UInt32,
    ioData: UnsafeMutablePointer<AudioBufferList>?
) -> OSStatus {
    let context = Unmanaged<HALRenderContext>.fromOpaque(inRefCon).takeUnretainedValue()
    return context.render(
        ioActionFlags: ioActionFlags,
        inTimeStamp: inTimeStamp,
        inBusNumber: inBusNumber,
        inNumberFrames: inNumberFrames
    )
}

/// Engine de captura CoreAudio `AUHAL` **somente entrada** (saída desabilitada).
///
/// Vantagens sobre `AVAudioEngine`:
/// - Não cria `CADefaultDeviceAggregate` acoplando entrada e saída (não puxa os AirPods).
/// - Vincula diretamente o `AudioDeviceID` escolhido sem alterar o `DefaultInputDevice`
///   global do macOS.
/// - Permite manter o microfone local em hot-window (~0 ms) enquanto a saída continua
///   nos AirPods Pro em A2DP 48 kHz estéreo, sem queda de qualidade nem glitch.
final class HALInputAudioEngine: NSObject, AudioCaptureEngine, @unchecked Sendable {
    private static let inputBus: AudioUnitElement = 1
    private static let outputBus: AudioUnitElement = 0
    private static let preferredBufferFrameSize: UInt32 = 512
    private static let minimumScratchFrames: UInt32 = 8192

    /// Serializa `bindInputDevice`, `prepare`, `start` e `stop` (impede dispose
    /// concorrente do `AudioUnit`). Listeners usam apenas `stateLock` (nunca `lifecycleLock`).
    private let lifecycleLock = NSLock()
    private let stateLock = NSLock()
    private let listenerQueue = DispatchQueue(label: "com.zspeak.hal-input-listener", qos: .userInitiated)
    private let tapBox = HALTapBox()

    private var audioUnit: AudioUnit?
    private var renderContext: HALRenderContext?
    private var boundFormat: AVAudioFormat?
    private var boundDeviceID: AudioDeviceID?
    private var boundSampleRate: Double = 0
    private var boundChannelCount: Int = 0
    private var originalBufferFrameSize: UInt32?
    private var appliedBufferFrameSize: UInt32?
    private var isInitialized = false
    private var running = false
    private var isBound = false
    private var boundExplicitUID: String?
    private var bindToken: UInt64 = 0
    private var didNotifyConfigChange = false
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    var supportsDirectDeviceBinding: Bool { true }
    var configurationChangeSource: AnyObject { self }

    var isRunning: Bool {
        stateLock.withLock { running }
    }

    var inputFormat: AVAudioFormat {
        if let format = stateLock.withLock({ boundFormat }) {
            return format
        }
        return AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    }

    deinit {
        stop()
    }

    func setVoiceProcessingEnabled(_ enabled: Bool) throws {
        if enabled {
            throw AudioCaptureError.audioUnitUnavailable
        }
    }

    func installInputTap(_ block: @escaping AVAudioNodeTapBlock) {
        tapBox.set(block)
    }

    func removeInputTap() {
        tapBox.set(nil)
    }

    func bindInputDevice(uniqueID: String?) throws {
        try lifecycleLock.withLock {
            stopLocked()

            let resolvedDeviceID: AudioDeviceID
            if let uniqueID, !uniqueID.isEmpty {
                resolvedDeviceID = try AudioCapture.findCoreAudioDeviceID(for: uniqueID)
            } else {
                guard let defaultID = AudioCapture.currentCoreAudioDefaultInputDeviceID(),
                      defaultID != kAudioObjectUnknown else {
                    throw AudioCaptureError.audioUnitUnavailable
                }
                resolvedDeviceID = defaultID
            }

            let inputChannels = Self.inputChannelCount(deviceID: resolvedDeviceID)
            guard inputChannels > 0 else {
                throw AudioCaptureError.invalidFormat
            }

            var description = AudioComponentDescription(
                componentType: kAudioUnitType_Output,
                componentSubType: kAudioUnitSubType_HALOutput,
                componentManufacturer: kAudioUnitManufacturer_Apple,
                componentFlags: 0,
                componentFlagsMask: 0
            )
            guard let component = AudioComponentFindNext(nil, &description) else {
                throw AudioCaptureError.audioUnitUnavailable
            }

            var unitInstance: AudioUnit?
            let createStatus = AudioComponentInstanceNew(component, &unitInstance)
            guard createStatus == noErr, let unit = unitInstance else {
                throw AudioCaptureError.audioUnitUnavailable
            }

            let uidLabel = uniqueID ?? "system-default"
            var savedOriginalBufferSize: UInt32?
            var setBufferSize: UInt32?
            do {
                // 1. Habilita entrada e DESABILITA saída antes de vincular o device
                //    (garante zero aggregate device com a saída do macOS).
                var enableInput: UInt32 = 1
                var status = AudioUnitSetProperty(
                    unit,
                    kAudioOutputUnitProperty_EnableIO,
                    kAudioUnitScope_Input,
                    Self.inputBus,
                    &enableInput,
                    UInt32(MemoryLayout<UInt32>.size)
                )
                guard status == noErr else {
                    throw AudioCaptureError.audioUnitSetPropertyFailed(status: status, uid: uidLabel, deviceID: resolvedDeviceID)
                }

                var enableOutput: UInt32 = 0
                status = AudioUnitSetProperty(
                    unit,
                    kAudioOutputUnitProperty_EnableIO,
                    kAudioUnitScope_Output,
                    Self.outputBus,
                    &enableOutput,
                    UInt32(MemoryLayout<UInt32>.size)
                )
                guard status == noErr else {
                    throw AudioCaptureError.audioUnitSetPropertyFailed(status: status, uid: uidLabel, deviceID: resolvedDeviceID)
                }

                // 2. Vincula diretamente o dispositivo sem alterar DefaultInputDevice global.
                var targetDevice = resolvedDeviceID
                status = AudioUnitSetProperty(
                    unit,
                    kAudioOutputUnitProperty_CurrentDevice,
                    kAudioUnitScope_Global,
                    Self.outputBus,
                    &targetDevice,
                    UInt32(MemoryLayout<AudioDeviceID>.size)
                )
                guard status == noErr else {
                    throw AudioCaptureError.audioUnitSetPropertyFailed(status: status, uid: uidLabel, deviceID: resolvedDeviceID)
                }

                // 3. Buffer baixo (~10,7 ms @ 48 kHz) em best-effort; salva valor anterior para restaurar no stop().
                let previousBufferSize = Self.currentBufferFrameSize(deviceID: resolvedDeviceID)
                if let previousBufferSize, previousBufferSize != Self.preferredBufferFrameSize {
                    var desiredBufferFrames = Self.preferredBufferFrameSize
                    var bufferSizeAddress = AudioObjectPropertyAddress(
                        mSelector: kAudioDevicePropertyBufferFrameSize,
                        mScope: kAudioDevicePropertyScopeInput,
                        mElement: kAudioObjectPropertyElementMain
                    )
                    if AudioObjectSetPropertyData(
                        resolvedDeviceID,
                        &bufferSizeAddress,
                        0,
                        nil,
                        UInt32(MemoryLayout<UInt32>.size),
                        &desiredBufferFrames
                    ) == noErr {
                        savedOriginalBufferSize = previousBufferSize
                        setBufferSize = Self.preferredBufferFrameSize
                    }
                }

                var desiredMaxFrames = Self.minimumScratchFrames
                _ = AudioUnitSetProperty(
                    unit,
                    kAudioUnitProperty_MaximumFramesPerSlice,
                    kAudioUnitScope_Global,
                    Self.outputBus,
                    &desiredMaxFrames,
                    UInt32(MemoryLayout<UInt32>.size)
                )

                var maxFrames: UInt32 = Self.minimumScratchFrames
                var maxFramesSize = UInt32(MemoryLayout<UInt32>.size)
                let maxStatus = AudioUnitGetProperty(
                    unit,
                    kAudioUnitProperty_MaximumFramesPerSlice,
                    kAudioUnitScope_Global,
                    Self.outputBus,
                    &maxFrames,
                    &maxFramesSize
                )
                let scratchCapacity = max(maxStatus == noErr ? maxFrames : Self.minimumScratchFrames, Self.minimumScratchFrames)

                // 4. Lê o formato nativo do hardware e pede Float32 não-intercalado na saída do bus 1.
                var hwASBD = AudioStreamBasicDescription()
                var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                status = AudioUnitGetProperty(
                    unit,
                    kAudioUnitProperty_StreamFormat,
                    kAudioUnitScope_Input,
                    Self.inputBus,
                    &hwASBD,
                    &asbdSize
                )
                guard status == noErr, hwASBD.mSampleRate > 0, hwASBD.mChannelsPerFrame > 0 else {
                    throw AudioCaptureError.invalidFormat
                }

                guard let clientFormat = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: hwASBD.mSampleRate,
                    channels: AVAudioChannelCount(hwASBD.mChannelsPerFrame),
                    interleaved: false
                ) else {
                    throw AudioCaptureError.invalidFormat
                }

                var clientASBD = clientFormat.streamDescription.pointee
                status = AudioUnitSetProperty(
                    unit,
                    kAudioUnitProperty_StreamFormat,
                    kAudioUnitScope_Output,
                    Self.inputBus,
                    &clientASBD,
                    UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                )
                guard status == noErr else {
                    throw AudioCaptureError.audioUnitSetPropertyFailed(status: status, uid: uidLabel, deviceID: resolvedDeviceID)
                }

                let context = try HALRenderContext(
                    unit: unit,
                    format: clientFormat,
                    maxFrames: scratchCapacity,
                    tapBox: tapBox
                )
                var callbackStruct = AURenderCallbackStruct(
                    inputProc: halInputRenderCallback,
                    inputProcRefCon: Unmanaged.passUnretained(context).toOpaque()
                )
                status = AudioUnitSetProperty(
                    unit,
                    kAudioOutputUnitProperty_SetInputCallback,
                    kAudioUnitScope_Global,
                    Self.outputBus,
                    &callbackStruct,
                    UInt32(MemoryLayout<AURenderCallbackStruct>.size)
                )
                guard status == noErr else {
                    throw AudioCaptureError.audioUnitSetPropertyFailed(status: status, uid: uidLabel, deviceID: resolvedDeviceID)
                }

                let token: UInt64 = stateLock.withLock {
                    bindToken &+= 1
                    didNotifyConfigChange = false
                    audioUnit = unit
                    renderContext = context
                    boundFormat = clientFormat
                    boundDeviceID = resolvedDeviceID
                    boundSampleRate = hwASBD.mSampleRate
                    boundChannelCount = inputChannels
                    originalBufferFrameSize = savedOriginalBufferSize
                    appliedBufferFrameSize = setBufferSize
                    boundExplicitUID = (uniqueID?.isEmpty == false) ? uniqueID : nil
                    isInitialized = false
                    running = false
                    isBound = true
                    return bindToken
                }

                registerListeners(
                    deviceID: resolvedDeviceID,
                    followSystemDefault: (uniqueID?.isEmpty != false),
                    token: token
                )
                logger.debug("bindInputDevice: AUHAL input-only pronto (uid=\(uidLabel, privacy: .private), id=\(resolvedDeviceID), \(hwASBD.mSampleRate, privacy: .public)Hz, \(inputChannels, privacy: .public)ch)")
            } catch {
                if let savedOriginalBufferSize, let setBufferSize {
                    Self.restoreBufferFrameSize(
                        deviceID: resolvedDeviceID,
                        original: savedOriginalBufferSize,
                        applied: setBufferSize
                    )
                }
                AudioComponentInstanceDispose(unit)
                throw error
            }
        }
    }

    func prepare() {
        lifecycleLock.withLock {
            let unitToInit: AudioUnit? = stateLock.withLock {
                guard isBound, !isInitialized, let audioUnit else { return nil }
                return audioUnit
            }
            guard let unitToInit else { return }
            let status = AudioUnitInitialize(unitToInit)
            if status == noErr {
                stateLock.withLock {
                    if audioUnit == unitToInit {
                        isInitialized = true
                    }
                }
            } else {
                logger.error("prepare: AudioUnitInitialize falhou (status=\(status))")
            }
        }
    }

    func start() throws {
        try lifecycleLock.withLock {
            // Não faz re-bind silencioso quando `!isBound`: um `stop()` concorrente
            // já limpou o tap; propagar erro faz o AudioCapture recriar o engine com tap.
            let snapshot: (unit: AudioUnit, initialized: Bool, deviceID: AudioDeviceID, uid: String)? = stateLock.withLock {
                guard isBound, let audioUnit, let boundDeviceID else { return nil }
                return (audioUnit, isInitialized, boundDeviceID, boundExplicitUID ?? "system-default")
            }
            guard let snapshot else {
                throw AudioCaptureError.audioUnitUnavailable
            }

            if !snapshot.initialized {
                let initStatus = AudioUnitInitialize(snapshot.unit)
                guard initStatus == noErr else {
                    throw AudioCaptureError.audioUnitSetPropertyFailed(status: initStatus, uid: snapshot.uid, deviceID: snapshot.deviceID)
                }
                stateLock.withLock {
                    if audioUnit == snapshot.unit {
                        isInitialized = true
                    }
                }
            }

            let startStatus = AudioOutputUnitStart(snapshot.unit)
            guard startStatus == noErr else {
                throw AudioCaptureError.audioUnitSetPropertyFailed(status: startStatus, uid: snapshot.uid, deviceID: snapshot.deviceID)
            }

            stateLock.withLock {
                if audioUnit == snapshot.unit {
                    running = true
                }
            }
        }
    }

    func stop() {
        lifecycleLock.withLock {
            stopLocked()
        }
    }

    /// Requer `lifecycleLock` adquirido pelo chamador.
    private func stopLocked() {
        let extracted: (
            unit: AudioUnit?,
            initialized: Bool,
            context: HALRenderContext?,
            deviceID: AudioDeviceID?,
            originalBufferSize: UInt32?,
            appliedBufferSize: UInt32?,
            listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)]
        ) = stateLock.withLock {
            bindToken &+= 1
            let result = (
                audioUnit,
                isInitialized,
                renderContext,
                boundDeviceID,
                originalBufferFrameSize,
                appliedBufferFrameSize,
                listeners
            )
            audioUnit = nil
            renderContext = nil
            listeners = []
            boundFormat = nil
            boundDeviceID = nil
            boundSampleRate = 0
            boundChannelCount = 0
            originalBufferFrameSize = nil
            appliedBufferFrameSize = nil
            isInitialized = false
            running = false
            isBound = false
            didNotifyConfigChange = false
            return result
        }

        tapBox.set(nil)
        for (objectID, storedAddress, block) in extracted.listeners {
            var address = storedAddress
            AudioObjectRemovePropertyListenerBlock(objectID, &address, listenerQueue, block)
        }

        if let unit = extracted.unit {
            withExtendedLifetime(extracted.context) {
                _ = AudioOutputUnitStop(unit)
                if extracted.initialized {
                    _ = AudioUnitUninitialize(unit)
                }
                _ = AudioComponentInstanceDispose(unit)
            }
        }

        if let deviceID = extracted.deviceID,
           let original = extracted.originalBufferSize,
           let applied = extracted.appliedBufferSize {
            Self.restoreBufferFrameSize(deviceID: deviceID, original: original, applied: applied)
        }
    }

    // MARK: - Listeners HAL

    private func registerListeners(deviceID: AudioDeviceID, followSystemDefault: Bool, token: UInt64) {
        var installed: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

        func install(
            objectID: AudioObjectID,
            selector: AudioObjectPropertySelector,
            scope: AudioObjectPropertyScope,
            handler: @escaping @Sendable () -> Bool
        ) {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: scope,
                mElement: kAudioObjectPropertyElementMain
            )
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self, handler() else { return }
                self.notifyConfigurationChangeIfNeeded(token: token)
            }
            let status = AudioObjectAddPropertyListenerBlock(objectID, &address, listenerQueue, block)
            if status == noErr {
                installed.append((objectID, address, block))
            }
        }

        install(objectID: deviceID, selector: kAudioDevicePropertyDeviceIsAlive, scope: kAudioObjectPropertyScopeGlobal) {
            !Self.isDeviceAlive(deviceID: deviceID)
        }

        install(objectID: deviceID, selector: kAudioDevicePropertyNominalSampleRate, scope: kAudioObjectPropertyScopeGlobal) { [weak self] in
            guard let self else { return false }
            let expected = self.stateLock.withLock { self.bindToken == token ? self.boundSampleRate : -1 }
            guard expected > 0 else { return false }
            guard let current = Self.nominalSampleRate(deviceID: deviceID) else { return true }
            return abs(current - expected) > 1.0
        }

        install(objectID: deviceID, selector: kAudioDevicePropertyStreamConfiguration, scope: kAudioDevicePropertyScopeInput) { [weak self] in
            guard let self else { return false }
            let expected = self.stateLock.withLock { self.bindToken == token ? self.boundChannelCount : -1 }
            guard expected > 0 else { return false }
            return Self.inputChannelCount(deviceID: deviceID) != expected
        }

        if followSystemDefault {
            install(objectID: AudioObjectID(kAudioObjectSystemObject), selector: kAudioHardwarePropertyDefaultInputDevice, scope: kAudioObjectPropertyScopeGlobal) { [weak self] in
                guard let self else { return false }
                let expectedID = self.stateLock.withLock { self.bindToken == token ? self.boundDeviceID : nil }
                guard let expectedID else { return false }
                return AudioCapture.currentCoreAudioDefaultInputDeviceID() != expectedID
            }
        }

        let keepInstalled = stateLock.withLock { () -> Bool in
            guard bindToken == token, audioUnit != nil else { return false }
            listeners = installed
            return true
        }
        if !keepInstalled {
            for (objectID, storedAddress, block) in installed {
                var address = storedAddress
                AudioObjectRemovePropertyListenerBlock(objectID, &address, listenerQueue, block)
            }
        }
    }

    private func notifyConfigurationChangeIfNeeded(token: UInt64) {
        let shouldDispatch = stateLock.withLock { () -> Bool in
            guard bindToken == token, !didNotifyConfigChange, audioUnit != nil else { return false }
            didNotifyConfigChange = true
            return true
        }
        guard shouldDispatch else { return }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            guard self.stopIfMatching(token: token) else { return }
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: self)
        }
    }

    private func stopIfMatching(token: UInt64) -> Bool {
        lifecycleLock.withLock {
            let matches = stateLock.withLock { bindToken == token && audioUnit != nil }
            guard matches else { return false }
            stopLocked()
            return true
        }
    }

    // MARK: - Consultas CoreAudio

    private static func isDeviceAlive(deviceID: AudioDeviceID) -> Bool {
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &alive)
        return status == noErr && alive != 0
    }

    private static func nominalSampleRate(deviceID: AudioDeviceID) -> Double? {
        var rate: Double = 0
        var size = UInt32(MemoryLayout<Double>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &rate)
        return status == noErr ? rate : nil
    }

    private static func currentBufferFrameSize(deviceID: AudioDeviceID) -> UInt32? {
        var frames: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &frames)
        return status == noErr ? frames : nil
    }

    private static func restoreBufferFrameSize(deviceID: AudioDeviceID, original: UInt32, applied: UInt32) {
        guard isDeviceAlive(deviceID: deviceID),
              currentBufferFrameSize(deviceID: deviceID) == applied else { return }
        var target = original
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectSetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<UInt32>.size),
            &target
        )
    }

    private static func inputChannelCount(deviceID: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize) == noErr,
              dataSize >= UInt32(MemoryLayout<AudioBufferList>.size) else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, raw) == noErr else {
            return 0
        }
        let bufferList = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return bufferList.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}
