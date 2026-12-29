import AppKit
import Foundation
import os.log

private let logger = Logger(subsystem: "com.zspeak", category: "RecordingController")

/// Orquestra o ciclo de gravação: start → preparing → recording → processing → idle.
///
/// Responsabilidades:
/// - State machine (`RecordingState`)
/// - Priorização de microfone: itera candidatos → fallback pro system default
/// - Warm-up (cold path vs fast path)
/// - Transcrição da sessão (invoca `Transcribing`)
/// - Pós-processamento (vocabulário opcional + clipboard/insert)
/// - Persistência no histórico (callback fornecido pelo façade)
///
/// NÃO conhece:
/// - LLM / prompts de correção (em `LLMCoordinator`)
/// - Transcrição de arquivo / diarização (em `FileTranscriptionCoordinator`)
///
/// Exposto via @Observable para que a View leia `state`, `errorMessage`,
/// `lastTranscription` etc. diretamente quando quiser; o façade `AppState`
/// mantém propriedades espelhadas que delegam para aqui.
@MainActor
@Observable
final class RecordingController {

    // MARK: - Estado público

    enum RecordingState: Equatable {
        case idle          // Pronto para usar
        case preparing     // Hotkey acionado; engine subindo, aguardando 1º sample
        case recording     // Engine capturando áudio (1º sample já chegou)
        case processing    // Transcrevendo
    }

    var state: RecordingState = .idle
    /// Instante do 1º sample capturado na sessão atual. Âncora do timer do
    /// chip de gravação no overlay — vive aqui (e não na view) para o timer
    /// não zerar quando o overlay é fechado/reaberto no meio da gravação.
    var recordingStartedAt: Date?
    private(set) var recordingIncludesSystemAudio = false
    private(set) var recordingIncludesMicrophone = true
    private(set) var isSwitchingAudioSource = false
    private var sourceSelectionRevision = 0
    var requiresMicrophone: Bool {
        _ = sourceSelectionRevision
        return isRecordingOrPreparing ? recordingIncludesMicrophone : (!includesSystemAudio() || includesMicrophone())
    }
    var recordingSourceLabel: String {
        _ = sourceSelectionRevision
        if isSwitchingAudioSource { return "Trocando fonte…" }
        let system = isRecordingOrPreparing ? recordingIncludesSystemAudio : includesSystemAudio()
        let microphone = isRecordingOrPreparing ? recordingIncludesMicrophone : (!system || includesMicrophone())
        return system ? (microphone ? "Computador + microfone" : "Computador") : "Microfone"
    }
    var isModelReady: Bool = false
    private(set) var modelLoadError: String?
    var lastTranscription: String = ""
    var liveTranscriptionPreview: String = ""
    var lastTranscriptionRecordID: UUID?
    /// Latência medida entre o press do atalho e o 1º sample da captura (ms).
    private(set) var lastCaptureStartLatencyMs: Int?
    /// Latência medida da transcrição ASR no último ditado (ms).
    private(set) var lastTranscriptionLatencyMs: Int?
    /// Mede o retorno da operação local. O aplicativo de destino não confirma o ⌘V.
    enum DeliveryPath: String {
        case pasteEvent = "paste_event"
        case clipboard
        case clipboardFallback = "clipboard_fallback"
    }
    private(set) var lastDeliveryLatencyMs: Int?
    private(set) var lastDeliveryPath: DeliveryPath?
    /// Exposto para leitura direta pelo façade — o setter é compartilhado via
    /// `reportError` (`AppState` observa e espelha no `errorMessage` público).
    var errorMessage: String? {
        didSet { onErrorMessageChange?(errorMessage) }
    }
    /// Setado externamente pelo `AppState` a partir do `AccessibilityManager`.
    var accessibilityGranted: Bool = false

    /// Callback do façade para sincronizar `AppState.errorMessage`. Permite que
    /// o façade mantenha uma única fonte de verdade compartilhada entre
    /// `RecordingController` e `LLMCoordinator`.
    var onErrorMessageChange: (@MainActor (String?) -> Void)?

    /// True enquanto o pipeline está ativo (cobre `.preparing` e `.recording`).
    var isRecordingOrPreparing: Bool {
        state == .preparing || state == .recording
    }

    /// Duração decorrida (em segundos) desde o primeiro sample da gravação atual.
    var currentRecordingDuration: TimeInterval {
        guard state == .recording, let startedAt = recordingStartedAt else { return 0 }
        return max(0, Date().timeIntervalSince(startedAt))
    }

    // MARK: - Dependências injetadas

    let microphoneManager: MicrophoneManager
    private let audioCapture: any AudioCapturing
    private let transcriber: any Transcribing
    private let textInserter: any TextInserting
    @ObservationIgnored
    private let userDefaults: UserDefaults
    private let includesSystemAudio: @MainActor () -> Bool
    private let includesMicrophone: @MainActor () -> Bool
    private let setRecordingSource: @MainActor (Bool) -> Void

    /// Hooks sem acoplamento direto aos stores (injetados pelo `AppState`):
    /// - `applyVocabularyReplacements`: pós-transcrição, aplica substituições alias→term.
    /// - `shouldDeferInsertionAfterTranscription`: quando true, não cola/copia a
    ///   transcrição bruta; deixa o Modo Prompt inserir apenas o resultado da LLM.
    /// - `shouldRunLivePreview`: decide se o preview ao vivo deve rodar durante a sessão.
    /// - `autoPolishTranscription`: polimento automático opcional via LLM em ditados longos.
    /// - `persistTranscription`: persiste o record no histórico e retorna o UUID gerado.
    var applyVocabularyReplacements: (@MainActor (String) -> String)?
    /// Trim de fala pré-ASR. `nil` (default) usa o gate RMS (`SpeechSampleTrimmer`);
    /// o AppState injeta o caminho VAD Silero, que internamente já cai para RMS
    /// quando o modelo está indisponível ou não encontra fala confiável.
    var trimSpeechForASR: (@Sendable ([Float]) async -> SpeechTrimResult)?
    var shouldDeferInsertionAfterTranscription: (@MainActor () -> Bool)?
    var shouldRunLivePreview: (@MainActor () -> Bool)?
    var autoPolishTranscription: (@MainActor (_ text: String, _ duration: TimeInterval, _ recordID: UUID?, _ targetAppName: String?) async -> String?)?
    var persistTranscription: (@MainActor (_ text: String, _ modelName: String, _ duration: Double, _ targetAppName: String?, _ samples: [Float]?) -> UUID?)?
    /// Guarda opcional (ex.: bloqueia iniciar nova gravação durante troca de modelo ASR).
    var canStartRecording: (@MainActor () -> Bool)?
    /// Chamado no início de cada gravação. O `AppState` usa para cancelar uma
    /// correção LLM em andamento — o replace tardio dela apagaria o texto da
    /// gravação nova (o alvo do backspace mudou).
    var onRecordingWillStart: (@MainActor () -> Void)?
    /// Notifica o façade quando a gravação encerra (stop ou cancel) para limpar
    /// estados transitórios como confirmação pendente de duplo ESC.
    var onRecordingEnded: (@MainActor () -> Void)?
    /// Notifica o façade quando o usuário troca a fonte de gravação (ex.: `⌃⌥A`).
    var onRecordingSourceChanged: (@MainActor (_ label: String) -> Void)?

    // MARK: - Tasks internas

    private var recordingTask: Task<Void, Never>?
    private var captureMonitoringTask: Task<Void, Never>?
    private var recordingSessionID: UUID?
    private var isRequestingMicrophonePermission = false
    private var liveTranscriptionSession: (any LiveTranscriptionSession)?
    private var liveTranscriptionSessionID: UUID?
    private var liveAudioPipe: LiveAudioChunkPipe?
    private var liveTranscriptionStartTask: Task<Void, Never>?
    private var liveAudioPumpTask: Task<Void, Never>?
    private var lastLiveText: String = ""
    /// True somente quando o stream de prévia ao vivo espelha 1:1 o buffer de
    /// captura do microfone (sem troca de fonte nem retry de candidato).
    private var canReuseLiveCommittedPrefix = false
    private var liveSessionVocabularyScope: VocabularyEntryContext = .global

    private enum SettingsKey {
        static let playRecordingSounds = "playRecordingSounds"
    }

    /// Mínimo de fala real (pós-trim) para valer uma transcrição: 0,15 s a
    /// 16 kHz. Abaixo disso é ruído/clique — o padding tornaria o áudio válido
    /// para o ASR, mas o resultado seria alucinação sobre quase-silêncio.
    private nonisolated static let minimumSpeechSampleCount = 2_400

    /// Sons de feedback emitidos no início e fim da captura. Compensam o cold
    /// path: o usuário ouve o chime e sabe que pode falar — não precisa esperar
    /// nem olhar a UI. Pré-carregados no init para não adicionar latência no
    /// primeiro uso.
    private let startChime: NSSound? = NSSound(named: "Tink")
    private let stopChime: NSSound? = NSSound(named: "Pop")

    // MARK: - Init

    init(
        audioCapture: any AudioCapturing,
        transcriber: any Transcribing,
        textInserter: any TextInserting,
        microphoneManager: MicrophoneManager,
        userDefaults: UserDefaults = .standard,
        includesSystemAudio: @escaping @MainActor () -> Bool = { false },
        includesMicrophone: @escaping @MainActor () -> Bool = { true },
        setRecordingSource: @escaping @MainActor (Bool) -> Void = { _ in }
    ) {
        self.audioCapture = audioCapture
        self.transcriber = transcriber
        self.textInserter = textInserter
        self.microphoneManager = microphoneManager
        self.userDefaults = userDefaults
        self.includesSystemAudio = includesSystemAudio
        self.includesMicrophone = includesMicrophone
        self.setRecordingSource = setRecordingSource
    }

    // MARK: - Inicialização do modelo ASR

    /// Carrega modelo ASR e deixa o engine em hot window antes de liberar a UI.
    func initialize() async {
        if let previousError = modelLoadError, errorMessage == previousError {
            errorMessage = nil
        }
        modelLoadError = nil
        do {
            try await transcriber.initialize()
            await warmUpAudioCapture()
            isModelReady = true
        } catch {
            isModelReady = false
            let message = "Não foi possível preparar o reconhecimento de voz. \(ErrorMapper.friendlyMessage(for: error))"
            modelLoadError = message
            errorMessage = message
        }
    }

    /// Resultado da avaliação única de elegibilidade para manter o hot-window em idle.
    enum HotWindowEligibility: Equatable {
        /// Microfone elegível para pré-aquecimento (`nil` = padrão do sistema).
        case warmUp(deviceUID: String?)
        /// Inelegível (sem mic, bloqueado, fora do padrão ou Bluetooth) — desmontar hot-window.
        case coolDown
        /// Ignora sem alterar estado (gravação/processamento ativo ou modelo ainda não pronto).
        case ignore
    }

    /// Fonte única de verdade para elegibilidade do hot-window, compartilhada por
    /// `warmUpAudioCapture()` e `scheduleDebouncedWarmUpAudioCapture()`.
    func resolveHotWindowEligibility(requireModelReady: Bool = false) -> HotWindowEligibility {
        guard state == .idle else { return .ignore }
        if requireModelReady {
            guard isModelReady else { return .ignore }
        }
        guard !includesSystemAudio() || includesMicrophone() else {
            return .coolDown
        }
        guard microphoneManager.isPermissionGranted else {
            return .coolDown
        }
        if !microphoneManager.canStartWithSystemDefaultWithoutRefresh() || microphoneManager.microphones.isEmpty {
            microphoneManager.refreshDevices()
        }
        // Mesmo candidato da próxima gravação (respeita bloqueados); lista vazia =
        // nenhum microfone permitido — desmonta qualquer hot-window ativo.
        guard let firstCandidate = microphoneManager.recordingCandidateUIDs().first else {
            return .coolDown
        }
        let systemDefault = microphoneManager.systemDefaultUIDProvider()
        // Sem vínculo direto (AVAudioEngine), evita sequestrar o microfone padrão
        // global do macOS em idle. Com vínculo direto (AUHAL input-only), pode
        // manter hot-window no microfone local sem tocar nos AirPods.
        if let firstCandidate, !audioCapture.supportsDirectDeviceBinding {
            guard let systemDefault, firstCandidate == systemDefault else {
                return .coolDown
            }
        }
        // Nunca manter hot-window em entrada Bluetooth (preserva A2DP em idle).
        let resolvedUID = firstCandidate ?? systemDefault
        if let resolvedUID, microphoneManager.isBluetoothTransportProvider(resolvedUID) {
            return .coolDown
        }
        return .warmUp(deviceUID: firstCandidate)
    }

    /// Reprepara o engine após inicialização/stop mantendo o hot window ativo quando elegível.
    func warmUpAudioCapture() async {
        sourceSelectionRevision += 1
        switch resolveHotWindowEligibility(requireModelReady: false) {
        case .ignore:
            return
        case .coolDown:
            await audioCapture.coolDown()
        case .warmUp(let deviceUID):
            do {
                try await audioCapture.warmUp(deviceUID: deviceUID)
            } catch {
                logger.info("warmUpAudioCapture: falhou (\(error.localizedDescription)) — start() usará cold path")
            }
        }
    }

    /// Agenda re-aquecimento com debounce após eventos de rota/wake usando a mesma
    /// regra de elegibilidade do `warmUpAudioCapture()`.
    func scheduleDebouncedWarmUpAudioCapture(delay: Duration? = nil) {
        switch resolveHotWindowEligibility(requireModelReady: true) {
        case .ignore:
            return
        case .coolDown:
            Task { await audioCapture.coolDown() }
        case .warmUp(let deviceUID):
            Task { await audioCapture.scheduleDebouncedWarmUp(deviceUID: deviceUID, delay: delay) }
        }
    }

    /// Desmonta o hot-window imediatamente (antes do debounce de rota) quando o
    /// microfone padrão muda ou vira Bluetooth. Com vínculo direto (AUHAL input-only),
    /// preserva/promove o microfone físico local para não derrubar o áudio A2DP.
    func handleImmediateRouteChange() {
        guard !isRecordingOrPreparing else { return }
        guard audioCapture.supportsDirectDeviceBinding else {
            Task { await audioCapture.coolDown() }
            return
        }
        guard isModelReady else {
            Task { await audioCapture.coolDown() }
            return
        }
        switch resolveHotWindowEligibility(requireModelReady: true) {
        case .ignore:
            return
        case .warmUp(let deviceUID) where deviceUID != nil:
            Task { try? await audioCapture.warmUp(deviceUID: deviceUID) }
        case .coolDown, .warmUp:
            Task { await audioCapture.coolDown() }
        }
    }

    func coolDownAudioCapture() async {
        await audioCapture.coolDown()
    }

    /// Leitura direta e síncrona do nível de áudio (WaveformView, pull a 45 ms).
    nonisolated func currentAudioLevel() -> Float {
        audioCapture.currentAudioLevel()
    }

    /// Clipping recente na captação (aviso "mic muito alto" no overlay).
    nonisolated func isInputClipping() -> Bool {
        audioCapture.isInputClipping()
    }

    /// Exposto para benchmarks e pipelines externos (ex: `AudioFileTranscriber`).
    func transcribe(_ samples: [Float]) async throws -> String {
        try await transcriber.transcribe(samples)
    }

    // MARK: - Toggle de gravação

    func toggleRecording() {
        logger.debug("toggleRecording: estado atual = \(String(describing: self.state))")
        switch state {
        case .idle:
            startRecording()
        case .preparing, .recording:
            stopRecording()
        case .processing:
            logger.debug("toggleRecording: ignorado durante processing")
        }
    }

    /// Mantém o timer, o preview e o destino do texto; só troca a entrada de áudio.
    func toggleRecordingSource() {
        guard !isSwitchingAudioSource else { return }
        guard state != .preparing else {
            errorMessage = "Aguarde a gravação começar para trocar a fonte."
            return
        }
        let targetSystem = !(state == .recording ? recordingIncludesSystemAudio : includesSystemAudio())
        guard state == .recording else {
            setRecordingSource(targetSystem)
            sourceSelectionRevision += 1
            onRecordingSourceChanged?(recordingSourceLabel)
            Task { await warmUpAudioCapture() }
            return
        }
        if !targetSystem {
            microphoneManager.refreshPermissionState()
            microphoneManager.refreshDevices()
            guard microphoneManager.isPermissionGranted else {
                errorMessage = "Autorize o microfone em Configurações → Permissões para trocar para sua voz. A captura atual continua."
                return
            }
        }
        let candidates: [String?] = targetSystem ? [nil] : microphoneManager.recordingCandidateUIDs()
        guard let device = candidates.first else {
            errorMessage = "Nenhum microfone disponível para a troca. A captura atual continua."
            return
        }
        isSwitchingAudioSource = true
        canReuseLiveCommittedPrefix = false
        captureMonitoringTask?.cancel()
        captureMonitoringTask = nil
        let previousTask = recordingTask
        let sessionID = recordingSessionID
        recordingTask = Task {
            await previousTask?.value
            defer { isSwitchingAudioSource = false }
            guard !Task.isCancelled, state == .recording, recordingSessionID == sessionID else { return }
            do {
                try await audioCapture.switchSource(deviceUID: device, includesSystemAudio: targetSystem)
                guard !Task.isCancelled, recordingSessionID == sessionID else { return }
                recordingIncludesSystemAudio = targetSystem
                recordingIncludesMicrophone = !targetSystem
                microphoneManager.activeMicrophoneID = targetSystem ? nil : device
                setRecordingSource(targetSystem)
                sourceSelectionRevision += 1
                errorMessage = nil
                onRecordingSourceChanged?(recordingSourceLabel)
            } catch {
                guard !Task.isCancelled, recordingSessionID == sessionID else { return }
                errorMessage = "Não foi possível trocar a fonte: \(ErrorMapper.friendlyMessage(for: error))"
            }
            if state == .recording, let sessionID, recordingSessionID == sessionID {
                monitorCapture(sessionID: sessionID, startupGrace: .seconds(Self.firstSampleTimeoutSeconds))
            }
        }
    }

    func startRecordingIfIdle() {
        guard state == .idle else { return }
        startRecording()
    }

    func stopRecordingIfActive() {
        guard isRecordingOrPreparing else { return }
        stopRecording()
    }

    /// Cancela gravação em andamento (ESC). Aceita `.preparing` e `.recording`.
    func cancelRecording() {
        guard isRecordingOrPreparing else { return }
        captureMonitoringTask?.cancel()
        captureMonitoringTask = nil
        let taskToCancel = recordingTask
        let sessionID = recordingSessionID
        state = .idle
        recordingTask = nil
        taskToCancel?.cancel()
        onRecordingEnded?()
        Task {
            await taskToCancel?.value
            guard recordingSessionID == sessionID else { return }
            _ = await audioCapture.stop()
            await cancelLiveTranscriptionImmediately()
            recordingSessionID = nil
            // Repreparar engine para economizar cold start na próxima gravação.
            await warmUpAudioCapture()
        }
    }

    // MARK: - Fluxo interno

    private func startRecording() {
        guard isModelReady else {
            logger.error("startRecording: modelo não pronto")
            errorMessage = ErrorMapper.friendlyMessage(for: ZSpeakUserError.asrModelNotReady)
            return
        }

        if let canStartRecording, !canStartRecording() {
            logger.info("startRecording: troca de modelo ASR em andamento")
            errorMessage = "Aguarde a troca de modelo terminar para iniciar a gravação."
            return
        }

        let sessionIncludesSystemAudio = includesSystemAudio()
        let sessionIncludesMicrophone = !sessionIncludesSystemAudio || includesMicrophone()
        if sessionIncludesMicrophone {
            microphoneManager.refreshPermissionState()
            guard microphoneManager.isPermissionGranted else {
                resolveMicrophonePermission()
                return
            }
        }

        onRecordingWillStart?()

        state = .preparing
        recordingIncludesSystemAudio = sessionIncludesSystemAudio
        recordingIncludesMicrophone = sessionIncludesMicrophone
        recordingStartedAt = nil
        lastCaptureStartLatencyMs = nil
        errorMessage = nil
        let tStartRec = CFAbsoluteTimeGetCurrent()
        PerfSignposter.mark(.hotkey, metadata: ["state": "idle_to_preparing"])
        TextInserter.captureRecordingTarget()
        let initialVocabularyScope = resolvedVocabularyScopeForCurrentTarget()
        liveTranscriptionPreview = ""
        lastLiveText = ""
        let sessionID = UUID()
        recordingSessionID = sessionID
        logger.info("t=0ms startRecording: estado → preparing")

        // Callback @Sendable que faz hop para MainActor e promove preparing → recording.
        // Também toca o chime "pronto pra falar" quando habilitado.
        let onFirstSample: @Sendable () -> Void = { [weak self] in
            // Marca pontual: callback chegou ao controller (t3). Mede o gap
            // entre o tap callback (`first_tap_callback`) e a primeira reação
            // observável pelo usuário (chime + estado .recording).
            PerfSignposter.mark(.firstSampleCallback)
            Task { @MainActor in
                guard let self else { return }
                guard self.state == .preparing else { return }
                guard self.recordingSessionID == sessionID else { return }
                self.recordingStartedAt = Date()
                let elapsed = (CFAbsoluteTimeGetCurrent() - tStartRec) * 1000
                self.lastCaptureStartLatencyMs = max(0, Int(elapsed.rounded()))
                self.state = .recording
                if self.playRecordingSounds {
                    self.startChime?.play()
                }
                logger.info("t=\(String(format: "%.0f", elapsed), privacy: .public)ms 1º sample → .recording + chime")
            }
        }

        // Fluxo otimizado: no máximo 2 candidatos (cada retry custa 100–300 ms
        // de engine.start()), resolvidos pelo MicrophoneManager respeitando os
        // BLOQUEADOS (um mic bloqueado nunca é usado — nem como default do
        // sistema). Cada tentativa tem watchdog de primeiro sample: engine que
        // "inicia" mas não entrega áudio (device zumbi, race do HAL) cai para
        // o próximo candidato em vez de prender o app em "Preparando...".
        recordingTask = Task {
            guard !Task.isCancelled, recordingSessionID == sessionID else { return }
            let onSamples = prepareLiveTranscriptionIfNeeded(
                sessionID: sessionID,
                vocabularyScope: initialVocabularyScope
            )
            let supportsIncrementalCommit = await transcriber.supportsIncrementalLiveCommit
            canReuseLiveCommittedPrefix = supportsIncrementalCommit
                && !sessionIncludesSystemAudio
                && sessionIncludesMicrophone
                && onSamples != nil
            liveSessionVocabularyScope = initialVocabularyScope
            let skippedInitialRefresh = sessionIncludesMicrophone
                && microphoneManager.canStartWithSystemDefaultWithoutRefresh()
            if sessionIncludesMicrophone && !skippedInitialRefresh {
                await microphoneManager.refreshDevicesAsync()
                guard !Task.isCancelled, recordingSessionID == sessionID else { return }
            }
            var candidates: [String?] = sessionIncludesMicrophone ? microphoneManager.recordingCandidateUIDs() : [nil]

            guard !candidates.isEmpty else {
                logger.error("startRecording: nenhum microfone permitido (todos bloqueados/desconectados)")
                await cancelLiveTranscription()
                guard recordingSessionID == sessionID else { return }
                state = .idle
                recordingSessionID = nil
                errorMessage = "Nenhum microfone disponível — todos os conectados estão bloqueados"
                return
            }

            var didRefreshAfterFailure = !skippedInitialRefresh
            var attemptedUIDs: Set<String?> = []
            var index = 0
            while index < candidates.count {
                if index > 0 {
                    // Retry em novo candidato reinicia o buffer de captura; desativa
                    // reaproveitamento incremental para evitar desalinhamento.
                    canReuseLiveCommittedPrefix = false
                }
                let uid = candidates[index]
                attemptedUIDs.insert(uid)
                let hasRemaining = index + 1 < candidates.count
                let isLast = !hasRemaining && didRefreshAfterFailure
                let label = uid ?? "system-default"
                microphoneManager.activeMicrophoneID = uid

                do {
                    try await audioCapture.start(
                        deviceUID: uid,
                        onFirstSample: onFirstSample,
                        onSamples: onSamples,
                        includesSystemAudio: sessionIncludesSystemAudio,
                        includesMicrophone: sessionIncludesMicrophone
                    )
                } catch {
                    logger.error("startRecording: \(label, privacy: .private) falhou (\(String(describing: error), privacy: .private))\(isLast ? "" : " — tentando próximo candidato", privacy: .public)")
                    if recordingSessionID == sessionID {
                        _ = await audioCapture.stop()
                    }
                    if Task.isCancelled { return }
                    // Permissão/erro da saída do computador não se resolve
                    // trocando o microfone; mostra a ação necessária sem repetir prompts.
                    if let systemError = error as? SystemAudioCaptureError {
                        await cancelLiveTranscription()
                        guard recordingSessionID == sessionID else { return }
                        microphoneManager.activeMicrophoneID = nil
                        state = .idle
                        recordingSessionID = nil
                        errorMessage = systemError.localizedDescription
                        return
                    }
                    if !hasRemaining && !didRefreshAfterFailure {
                        didRefreshAfterFailure = true
                        await microphoneManager.refreshDevicesAsync()
                        guard !Task.isCancelled, recordingSessionID == sessionID else { return }
                        let refreshed = microphoneManager.recordingCandidateUIDs().filter { !attemptedUIDs.contains($0) }
                        candidates.append(contentsOf: refreshed)
                    }
                    index += 1
                    continue
                }

                let elapsed = (CFAbsoluteTimeGetCurrent() - tStartRec) * 1000
                logger.info("t=\(String(format: "%.0f", elapsed), privacy: .public)ms audioCapture.start OK (\(label, privacy: .private))")

                // Watchdog: engine subiu, mas o áudio chegou? `onFirstSample`
                // move .preparing → .recording; sem samples até o prazo, o
                // device é zumbi — derruba e tenta o próximo.
                if await waitForFirstSample(sessionID: sessionID) {
                    if recordingSessionID == sessionID, state == .recording, !isSwitchingAudioSource {
                        monitorCapture(sessionID: sessionID)
                    }
                    return
                }
                guard recordingSessionID == sessionID, !Task.isCancelled else { return }
                logger.error("startRecording: \(label, privacy: .private) iniciou mas não entregou samples em \(Int(Self.firstSampleTimeoutSeconds * 1000), privacy: .public)ms\(isLast ? "" : " — tentando próximo candidato", privacy: .public)")
                _ = await audioCapture.stop()
                await audioCapture.coolDown()
                if !hasRemaining && !didRefreshAfterFailure {
                    didRefreshAfterFailure = true
                    await microphoneManager.refreshDevicesAsync()
                    guard !Task.isCancelled, recordingSessionID == sessionID else { return }
                    let refreshed = microphoneManager.recordingCandidateUIDs().filter { !attemptedUIDs.contains($0) }
                    candidates.append(contentsOf: refreshed)
                }
                index += 1
            }

            // Todos os candidatos falharam
            microphoneManager.activeMicrophoneID = nil
            await cancelLiveTranscription()
            guard recordingSessionID == sessionID else { return }
            state = .idle
            recordingSessionID = nil
            errorMessage = sessionIncludesMicrophone
                ? "Não foi possível iniciar gravação em nenhum microfone disponível"
                : "Não foi possível iniciar a captura do áudio do computador"
        }
    }

    /// Prazo para o primeiro sample chegar após `start()` OK (cold path real
    /// fica em ~100–400 ms; folga para devices Bluetooth acordando).
    nonisolated static let firstSampleTimeoutSeconds: TimeInterval = 2.0

    /// Espera o primeiro sample (state sai de .preparing) até o timeout.
    /// Retorna true se a gravação engatou (ou a sessão mudou/foi parada pelo
    /// usuário — nada mais a fazer aqui); false = timeout de device mudo.
    private func waitForFirstSample(sessionID: UUID) async -> Bool {
        let deadline = CFAbsoluteTimeGetCurrent() + Self.firstSampleTimeoutSeconds
        while CFAbsoluteTimeGetCurrent() < deadline {
            if Task.isCancelled { return true }
            guard recordingSessionID == sessionID else { return true }
            // .recording = primeiro sample chegou; .processing/.idle = o
            // usuário parou/cancelou no meio do preparo — segue o fluxo normal.
            if state != .preparing { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return state != .preparing
    }

    private func monitorCapture(sessionID: UUID, startupGrace: Duration = .zero) {
        captureMonitoringTask?.cancel()
        // Após trocar a fonte, o engine Bluetooth pode abrir antes do primeiro
        // buffer. Aplica o mesmo prazo do início sem reiniciar a sessão.
        let startupDeadline = ContinuousClock.now.advanced(by: startupGrace)
        captureMonitoringTask = Task { [weak self, audioCapture] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) }
                catch { return }
                guard let self, self.recordingSessionID == sessionID,
                      self.state == .recording else { return }
                let receivingAudio = await audioCapture.isReceivingAudio()
                // A sessão pode ter sido encerrada enquanto consultávamos o actor.
                guard !Task.isCancelled, self.recordingSessionID == sessionID,
                      self.state == .recording else { return }
                if !receivingAudio && ContinuousClock.now >= startupDeadline {
                    self.errorMessage = !self.recordingIncludesMicrophone
                        ? "A captura do computador foi interrompida. A gravação foi encerrada; tente novamente."
                        : self.recordingIncludesSystemAudio
                        ? "O microfone ou a captura do computador foi interrompido. A gravação foi encerrada; tente novamente."
                        : "O microfone foi desconectado ou parou de enviar áudio. A gravação foi encerrada; tente novamente."
                    self.microphoneManager.refreshDevices()
                    self.stopRecording()
                    return
                }
            }
        }
    }

    private func stopRecording() {
        let deliveryInterval = PerfSignposter.begin(.stopToDelivery)
        lastDeliveryLatencyMs = nil
        lastDeliveryPath = nil
        lastTranscriptionLatencyMs = nil
        captureMonitoringTask?.cancel()
        captureMonitoringTask = nil
        onRecordingEnded?()
        let taskToStop = recordingTask
        let sessionID = recordingSessionID
        let focusedAppName = TextInserter.previousApp?.localizedName
        let vocabularyScope = resolvedVocabularyScopeForCurrentTarget()
        state = .processing

        Task {
            var didDeliver = false
            defer {
                if !didDeliver { PerfSignposter.discard(deliveryInterval) }
            }
            do {
                await taskToStop?.value
                if recordingSessionID == sessionID {
                    recordingTask = nil
                }
                let allowIncrementalReuse = canReuseLiveCommittedPrefix
                    && liveSessionVocabularyScope == vocabularyScope
                canReuseLiveCommittedPrefix = false

                let samples = await audioCapture.stop()
                // Encerra o live preview cancelando o backlog imediatamente e
                // aguardando qualquer predição CoreML em voo antes do ASR final.
                // Se blocos longos já foram finalizados com qualidade final,
                // recolhe o prefixo confirmado para transcrever apenas a cauda.
                let committedPrefix = await cancelLiveTranscriptionReturningCommittedPrefix()
                if recordingSessionID == sessionID {
                    recordingSessionID = nil
                }
                if playRecordingSounds {
                    stopChime?.play()
                }

                guard !samples.isEmpty else {
                    state = .idle
                    clearLiveTranscriptionState()
                    await warmUpAudioCapture()
                    return
                }

                let rawText: String
                if allowIncrementalReuse,
                   let prefix = committedPrefix,
                   prefix.matchesPrefix(of: samples) {
                    let tailSamples = Array(samples[prefix.committedSampleCount...])
                    let tailText: String
                    if tailSamples.isEmpty {
                        tailText = ""
                        lastTranscriptionLatencyMs = 0
                    } else {
                        let tailTrim: SpeechTrimResult
                        if let vadTrim = trimSpeechForASR {
                            tailTrim = await vadTrim(tailSamples)
                        } else {
                            tailTrim = SpeechSampleTrimmer.trimForASR(tailSamples)
                        }
                        if tailTrim.samples.count >= Self.minimumSpeechSampleCount {
                            let asrTailSamples = AudioFileTranscriber.prepareSamplesForASR(
                                tailTrim.samples,
                                addBoundaryPadding: true
                            )
                            let asrStartedAt = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                            tailText = try await PerfSignposter.measure(.asrTranscribe, metadata: [
                                "source": "microphone",
                                "incremental": "true",
                                "committed_samples": "\(prefix.committedSampleCount)",
                                "samples_in": "\(tailSamples.count)",
                                "samples_asr": "\(asrTailSamples.count)",
                                "trimmed_samples": "\(tailTrim.removedSampleCount)",
                            ]) {
                                try await transcriber.transcribe(asrTailSamples, vocabularyScope: vocabularyScope)
                            }
                            let asrNanos = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- asrStartedAt
                            lastTranscriptionLatencyMs = Int((Double(asrNanos) / 1_000_000).rounded())
                        } else {
                            tailText = ""
                            lastTranscriptionLatencyMs = 0
                        }
                    }

                    rawText = Self.joinedTranscriptionText(prefix.text, tailText)
                    guard !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        state = .idle
                        clearLiveTranscriptionState()
                        if samples.count > 16_000 {
                            errorMessage = ErrorMapper.friendlyMessage(for: ZSpeakUserError.noSpeechDetected)
                        }
                        await warmUpAudioCapture()
                        return
                    }
                } else {
                    // Gate de duração sobre a FALA aparada, não sobre o raw: o
                    // pre-roll de 0,5 s de silêncio não deve contar como "áudio
                    // suficiente", nem um "ok" real de 0,4 s ser descartado.
                    let trimResult: SpeechTrimResult
                    if let vadTrim = trimSpeechForASR {
                        trimResult = await vadTrim(samples)
                    } else {
                        trimResult = SpeechSampleTrimmer.trimForASR(samples)
                    }
                    guard trimResult.samples.count >= Self.minimumSpeechSampleCount else {
                        state = .idle
                        clearLiveTranscriptionState()
                        // Feedback explícito: antes o descarte era silencioso e o
                        // usuário via a waveform mexer sem receber texto nenhum.
                        if samples.count > 16_000 {
                            errorMessage = ErrorMapper.friendlyMessage(for: ZSpeakUserError.noSpeechDetected)
                        }
                        await warmUpAudioCapture()
                        return
                    }

                    // Mantém boundary padding de 250ms SEMPRE ligado no ditado (inclusive >8s)
                    // para proteger ataque/final de fala após o trim do VAD.
                    let asrSamples = AudioFileTranscriber.prepareSamplesForASR(
                        trimResult.samples,
                        addBoundaryPadding: true
                    )

                    let asrStartedAt = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                    rawText = try await PerfSignposter.measure(.asrTranscribe, metadata: [
                        "source": recordingIncludesSystemAudio ? (recordingIncludesMicrophone ? "microphone_and_system" : "system") : "microphone",
                        "incremental": "false",
                        "samples_in": "\(samples.count)",
                        "samples_asr": "\(asrSamples.count)",
                        "trimmed_samples": "\(trimResult.removedSampleCount)",
                    ]) {
                        try await transcriber.transcribe(asrSamples, vocabularyScope: vocabularyScope)
                    }
                    let asrNanos = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- asrStartedAt
                    lastTranscriptionLatencyMs = Int((Double(asrNanos) / 1_000_000).rounded())
                }

                // Aplica vocabulário customizado (substituições alias → term) via hook
                let text = applyVocabularyReplacements?(rawText) ?? rawText

                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    state = .idle
                    clearLiveTranscriptionState()
                    await warmUpAudioCapture()
                    return
                }

                let durationSeconds = Double(samples.count) / 16000.0
                let usedModelName = await transcriber.activeModelName
                lastTranscription = text
                let newID = persistTranscription?(
                    text,
                    usedModelName,
                    durationSeconds,
                    focusedAppName,
                    samples
                )
                lastTranscriptionRecordID = newID

                let shouldDeferInsertion = shouldDeferInsertionAfterTranscription?() ?? false
                var textToDeliver = text
                if !shouldDeferInsertion,
                   let polished = await autoPolishTranscription?(text, durationSeconds, newID, focusedAppName),
                   !polished.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    textToDeliver = polished
                }

                let deliveryPath: DeliveryPath?
                if shouldDeferInsertion {
                    deliveryPath = nil
                    // Só o primeiro resultado do prompt poderá iniciar uma colagem.
                    TextInserter.deferInitialPaste()
                    logger.info("Modo Prompt ativo: transcrição bruta não será inserida antes da LLM")
                } else if TextInserter.isClipboardOnlyMode(userDefaults: userDefaults) {
                    // Preferência explícita "Apenas copiar para o clipboard": não simula ⌘V
                    // e não exige permissão de Acessibilidade.
                    textInserter.copyOnly(textToDeliver)
                    deliveryPath = .clipboard
                } else if accessibilityGranted {
                    let inserted = await textInserter.insert(textToDeliver)
                    if inserted {
                        deliveryPath = .pasteEvent
                    } else if textInserter.clipboardChangedDuringPaste {
                        deliveryPath = nil
                        errorMessage = "A área de transferência mudou. A transcrição está no histórico."
                    } else {
                        deliveryPath = .clipboardFallback
                        textInserter.copyOnly(textToDeliver)
                        errorMessage = ErrorMapper.friendlyMessage(for: ZSpeakUserError.pasteFailedCopiedToClipboard)
                    }
                } else {
                    textInserter.copyOnly(textToDeliver)
                    deliveryPath = .clipboardFallback
                    errorMessage = "Transcrição copiada para o clipboard. Ative Acessibilidade para colar automaticamente."
                }
                if let deliveryPath {
                    let elapsedMs = PerfSignposter.end(deliveryInterval, metadata: ["path": deliveryPath.rawValue])
                    didDeliver = true
                    lastDeliveryPath = deliveryPath
                    lastDeliveryLatencyMs = Int(elapsedMs.rounded())
                }

                state = .idle
                clearLiveTranscriptionState()
                await warmUpAudioCapture()
            } catch {
                state = .idle
                await cancelLiveTranscriptionImmediately()
                errorMessage = "Erro na transcrição: \(ErrorMapper.friendlyMessage(for: error))"
                await warmUpAudioCapture()
            }
        }
    }

    private func resolvedVocabularyScopeForCurrentTarget() -> VocabularyEntryContext {
        let focusedBundleID = TextInserter.previousApp?.bundleIdentifier
        let focusedAppName = TextInserter.previousApp?.localizedName
        return FocusedAppContext.categories(
            forBundleID: focusedBundleID,
            appName: focusedAppName,
            defaults: userDefaults
        ).contains(.dev) ? .dev : .global
    }

    nonisolated static func joinedTranscriptionText(_ lhs: String, _ rhs: String) -> String {
        [lhs, rhs]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private func isLivePreviewEnabledForCurrentSession() -> Bool {
        if let shouldRunLivePreview {
            return shouldRunLivePreview()
        }
        return TrayLivePreview.isEnabled(defaults: userDefaults)
    }

    private func prepareLiveTranscriptionIfNeeded(
        sessionID: UUID,
        vocabularyScope: VocabularyEntryContext
    ) -> (@Sendable ([Float]) -> Void)? {
        TextInserter.resetLastPaste()
        guard isLivePreviewEnabledForCurrentSession() else {
            liveTranscriptionSessionID = nil
            liveAudioPipe = nil
            return nil
        }

        let pipe = LiveAudioChunkPipe()
        liveTranscriptionSessionID = sessionID
        liveAudioPipe = pipe

        let trimForCommit = trimSpeechForASR
        let prepareCommitSamples: @Sendable ([Float]) async -> [Float]? = { rawSamples in
            let trimmed: SpeechTrimResult
            if let trimForCommit {
                trimmed = await trimForCommit(rawSamples)
            } else {
                trimmed = SpeechSampleTrimmer.trimForASR(rawSamples)
            }
            guard trimmed.samples.count >= Self.minimumSpeechSampleCount else {
                return nil
            }
            return AudioFileTranscriber.prepareSamplesForASR(
                trimmed.samples,
                addBoundaryPadding: true
            )
        }

        liveTranscriptionStartTask = Task { [weak self, pipe, transcriber, prepareCommitSamples] in
            do {
                let liveSession = try await transcriber.startLiveTranscription(
                    vocabularyScope: vocabularyScope,
                    prepareCommitSamples: prepareCommitSamples
                ) { [weak self] update in
                    Task { @MainActor in
                        await self?.handleLiveTranscriptionUpdate(update, sessionID: sessionID)
                    }
                }
                await MainActor.run {
                    guard let self, self.liveTranscriptionSessionID == sessionID else {
                        Task { await liveSession.cancelImmediately() }
                        return
                    }
                    // `.utility`: os previews (CoreML/decoder TDT) herdam esta
                    // prioridade e deixam de competir de igual pra igual com a UI
                    // (waveform a 60 fps) e com a transcrição final. Preview é
                    // best-effort por definição — pode ceder CPU.
                    let pumpTask = Task(priority: .utility) { [pipe, liveSession] in
                        for await samples in pipe.stream {
                            if Task.isCancelled { break }
                            await liveSession.append(samples)
                        }
                    }
                    self.liveTranscriptionSession = liveSession
                    self.liveAudioPumpTask = pumpTask
                }
            } catch {
                logger.error("prepareLiveTranscriptionIfNeeded: streaming ASR indisponível (\(error.localizedDescription, privacy: .private))")
            }
        }

        return { [pipe] samples in
            pipe.yield(samples)
        }
    }

    private func handleLiveTranscriptionUpdate(_ update: LiveTranscriptionUpdate, sessionID: UUID) async {
        guard liveTranscriptionSessionID == sessionID else { return }
        guard state == .recording || state == .processing else { return }

        let text = applyVocabularyReplacements?(update.text) ?? update.text
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != lastLiveText else { return }

        lastLiveText = trimmed
        liveTranscriptionPreview = trimmed
    }

    /// Encerra o live preview via `cancelImmediately()`: fecha o pipe, cancela
    /// pump/start e backlog pendentes e aguarda apenas a predição CoreML em voo
    /// para eliminar concorrência no ANE/GPU quando o batch final iniciar.
    private func cancelLiveTranscriptionImmediately() async {
        liveAudioPipe?.finish()
        let startTask = liveTranscriptionStartTask
        let pumpTask = liveAudioPumpTask
        let session = liveTranscriptionSession

        // Limpa sessionID antes de qualquer suspensão para descartar entregas tardias.
        liveTranscriptionSessionID = nil
        liveTranscriptionSession = nil
        liveTranscriptionStartTask = nil
        liveAudioPumpTask = nil
        liveAudioPipe = nil
        canReuseLiveCommittedPrefix = false

        startTask?.cancel()
        pumpTask?.cancel()

        if let session {
            await session.cancelImmediately()
        }
    }

    /// Encerra o live preview no stop da gravação e devolve o prefixo já
    /// confirmado com qualidade final, caso exista.
    private func cancelLiveTranscriptionReturningCommittedPrefix() async -> LiveCommittedPrefix? {
        liveAudioPipe?.finish()
        let startTask = liveTranscriptionStartTask
        let pumpTask = liveAudioPumpTask
        let session = liveTranscriptionSession

        // Limpa sessionID antes de qualquer suspensão para descartar entregas tardias.
        liveTranscriptionSessionID = nil
        liveTranscriptionSession = nil
        liveTranscriptionStartTask = nil
        liveAudioPumpTask = nil
        liveAudioPipe = nil

        startTask?.cancel()
        pumpTask?.cancel()

        if let session {
            return await session.cancelImmediatelyReturningCommittedPrefix()
        }
        return nil
    }

    private func cancelLiveTranscription() async {
        await cancelLiveTranscriptionImmediately()
        clearLiveTranscriptionState()
    }

    private func clearLiveTranscriptionState() {
        liveTranscriptionSession = nil
        liveTranscriptionSessionID = nil
        liveAudioPipe = nil
        liveTranscriptionStartTask = nil
        liveAudioPumpTask = nil
        canReuseLiveCommittedPrefix = false
        liveTranscriptionPreview = ""
        lastLiveText = ""
    }

    private func resolveMicrophonePermission() {
        switch microphoneManager.permissionState {
        case .authorized:
            startRecording()

        case .notDetermined:
            guard !isRequestingMicrophonePermission else { return }
            isRequestingMicrophonePermission = true
            errorMessage = "Solicitando acesso ao microfone..."

            Task {
                let granted = await microphoneManager.requestPermissionIfNeeded()
                isRequestingMicrophonePermission = false

                guard state == .idle else { return }

                if granted {
                    startRecording()
                } else {
                    updateMicrophonePermissionError()
                }
            }

        case .denied, .restricted, .unavailable:
            updateMicrophonePermissionError()
        }
    }

    private func updateMicrophonePermissionError() {
        switch microphoneManager.permissionState {
        case .unavailable:
            errorMessage = "O build atual não expõe NSMicrophoneUsageDescription. Rode zspeak como app bundle para liberar o microfone."
        case .denied, .restricted:
            errorMessage = "Microfone necessário para gravar. Ative em Ajustes do Sistema → Privacidade → Microfone."
        case .notDetermined:
            errorMessage = "Solicitando acesso ao microfone..."
        case .authorized:
            errorMessage = nil
        }
    }

    private var playRecordingSounds: Bool {
        userDefaults.bool(forKey: SettingsKey.playRecordingSounds)
    }
}
