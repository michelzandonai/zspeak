import Cocoa
import KeyboardShortcuts
import os.log

private let hotkeyLogger = Logger(subsystem: "com.zspeak", category: "HotkeyManager")

private let legacyTranslateSelectionShortcut = KeyboardShortcuts.Shortcut(
    .t,
    modifiers: [.command, .option]
)

private let defaultTranslateSelectionShortcut = KeyboardShortcuts.Shortcut(
    .t,
    modifiers: [.control, .option]
)

extension KeyboardShortcuts.Name {
    static let customActivationShortcut = Self("customActivationShortcut")
    static let toggleRecordingSource = Self("toggleRecordingSource", default: .init(.a, modifiers: [.control, .option]))
    static let togglePromptMode = Self("togglePromptMode")
    static let toggleSelectionLookupMode = Self("toggleSelectionLookupMode")
    static let translateSelection = Self(
        "translateSelection",
        default: defaultTranslateSelectionShortcut
    )
    /// Re-cola ou copia a última transcrição para o app ativo / clipboard.
    static let repasteLastTranscription = Self("repasteLastTranscription")
    /// Aplica o prompt LLM atualmente ativo na última transcrição.
    static let applyActivePrompt = Self("applyActivePrompt")
    /// Alterna para o próximo prompt disponível quando em Modo Prompt.
    static let cycleActivePrompt = Self("cycleActivePrompt")
}

/// Keycodes para teclas modificadoras individuais (left/right), Escape e dígitos 1..9.
enum HotkeyKeyCode: UInt16 {
    case rightCommand = 54
    case leftCommand = 55
    case rightOption = 61
    case leftOption = 58
    case rightShift = 60
    case leftShift = 56
    case rightControl = 62
    case leftControl = 59
    case fn = 63
    case escape = 53

    // Dígitos ANSI 1..9 usados para seleção rápida de prompt no Modo Prompt
    case digit1 = 18
    case digit2 = 19
    case digit3 = 20
    case digit4 = 21
    case digit5 = 23
    case digit6 = 22
    case digit7 = 26
    case digit8 = 28
    case digit9 = 25

    static func promptIndex(for keyCode: UInt16) -> Int? {
        switch keyCode {
        case digit1.rawValue: return 0
        case digit2.rawValue: return 1
        case digit3.rawValue: return 2
        case digit4.rawValue: return 3
        case digit5.rawValue: return 4
        case digit6.rawValue: return 5
        case digit7.rawValue: return 6
        case digit8.rawValue: return 7
        case digit9.rawValue: return 8
        default: return nil
        }
    }
}

/// Gerencia hotkeys globais via CGEvent tap e KeyboardShortcuts, suportando
/// modos toggle, hold, híbrido e doubleTap, além de atalho customizado e ESC inteligente.
@MainActor
final class HotkeyManager {

    /// Limiar do modo híbrido: toque curto (<= 300ms) = toggle, segurar (> 300ms) = hold-to-talk.
    static let hybridHoldThreshold: TimeInterval = 0.3
    /// Duração acima da qual cancelar gravação exige duplo ESC para evitar descarte acidental.
    static let longRecordingEscapeThreshold: TimeInterval = 5.0
    /// Janela de tempo para confirmar o segundo ESC em gravações longas.
    static let escapeConfirmationWindow: TimeInterval = 1.5
    /// Intervalo máximo entre dois toques no modo Double Tap.
    static let defaultDoubleTapInterval: TimeInterval = 0.3

    private static let relevantModifierMask: CGEventFlags = [
        .maskCommand,
        .maskAlternate,
        .maskControl,
        .maskShift,
        .maskSecondaryFn,
    ]

    private nonisolated(unsafe) var eventTap: CFMachPort?
    private nonisolated(unsafe) var runLoopSource: CFRunLoopSource?
    private let activationKeyManager: ActivationKeyManager
    private let nowProvider: () -> Date

    /// Indica se o event tap está ativo e monitorando teclas.
    private(set) var isEventTapActive: Bool = false

    /// Indica se o primeiro ESC já foi pressionado numa gravação longa e aguarda confirmação.
    private(set) var isAwaitingEscapeConfirmation: Bool = false

    // Callbacks principais
    private var onToggleRecordingSource: (@MainActor () -> Void)?
    private var onToggle: (@MainActor () -> Void)?
    private var onStartRecording: (@MainActor () -> Void)?
    private var onStopRecording: (@MainActor () -> Void)?
    private var onCancelRecording: (@MainActor () -> Void)?
    private var onTranslateSelection: (@MainActor () -> Void)?
    private var onToggleSelectionLookupMode: (@MainActor () -> Void)?
    private var onRepasteLastTranscription: (@MainActor () -> Void)?
    private var onApplyActivePrompt: (@MainActor () -> Void)?
    private var onSelectPromptAtIndex: (@MainActor (Int) -> Void)?
    private var onCyclePrompt: (@MainActor () -> Void)?

    /// Gerenciador do Modo Prompt LLM (setado externamente via App.swift).
    var promptModeManager: PromptModeManager?

    /// Informa se há gravação ativa ou em preparo — usado pelo ESC (prioriza cancelar
    /// gravação antes de fechar o Modo Prompt) e pelo modo híbrido.
    var isRecordingProvider: (@MainActor () -> Bool)?

    /// Informa a duração atual (em segundos) da gravação em andamento para decidir
    /// entre cancelamento imediato (`<= 5s`) e confirmação com duplo ESC (`> 5s`).
    var recordingDurationProvider: (@MainActor () -> TimeInterval)?

    /// Informa se existe algum overlay descartável por ESC (ex.: tradução de seleção).
    var hasDismissibleOverlayProvider: (@MainActor () -> Bool)?

    /// Notifica a UI/overlay quando a confirmação de duplo ESC entra (`true`) ou sai (`false`).
    var onEscapeConfirmationChanged: (@MainActor (Bool) -> Void)?

    // Estado interno para double tap
    private var lastTapTime: Date?
    private let doubleTapInterval: TimeInterval

    // Estado interno para detecção limpa de modificadores / hold / híbrido
    private var isHolding = false
    private var isActivationDown = false
    private var activationPressedAt: Date?
    private var otherKeyPressedDuringActivation = false
    private var hybridEnteredHold = false
    private var hybridHoldTask: Task<Void, Never>?

    // Estado interno para confirmação de duplo ESC em gravações longas
    private var firstEscapeAt: Date?
    private var escapeConfirmationTask: Task<Void, Never>?

    // Guarda as flags anteriores para detectar bordas em combinações de modificadores
    private var previousFlags: CGEventFlags = []

    // Debounces para evitar duplo disparo quando Carbon (KeyboardShortcuts) e CGEvent tap
    // capturam o mesmo atalho simultaneamente.
    private var lastSourceShortcutAt: Date?
    private var lastTranslateShortcutAt: Date?
    private var lastRepasteShortcutAt: Date?
    private var lastApplyPromptShortcutAt: Date?
    private var lastCyclePromptShortcutAt: Date?
    private var lastCustomDownAt: Date?
    private var lastCustomUpAt: Date?
    private let shortcutDebounce: TimeInterval = 0.45
    private let customKeyDebounce: TimeInterval = 0.12

    init(
        activationKeyManager: ActivationKeyManager,
        doubleTapInterval: TimeInterval = HotkeyManager.defaultDoubleTapInterval,
        nowProvider: @escaping () -> Date = Date.init
    ) {
        self.activationKeyManager = activationKeyManager
        self.doubleTapInterval = doubleTapInterval
        self.nowProvider = nowProvider
    }

    deinit {
        // Desregistra o event tap antes da desalocação (essencial em testes com
        // Acessibilidade ativa, onde o callback retém `self` via Unmanaged unretained).
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
    }

    /// Configura os callbacks e inicia o monitoramento de teclas globais.
    func setup(
        onToggle: @escaping @MainActor () -> Void,
        onStartRecording: @escaping @MainActor () -> Void,
        onStopRecording: @escaping @MainActor () -> Void,
        onCancelRecording: @escaping @MainActor () -> Void,
        onTranslateSelection: @escaping @MainActor () -> Void,
        onToggleSelectionLookupMode: @escaping @MainActor () -> Void,
        onToggleRecordingSource: @escaping @MainActor () -> Void = {},
        onRepasteLastTranscription: @escaping @MainActor () -> Void = {},
        onApplyActivePrompt: @escaping @MainActor () -> Void = {},
        onSelectPromptAtIndex: @escaping @MainActor (Int) -> Void = { _ in },
        onCyclePrompt: @escaping @MainActor () -> Void = {}
    ) {
        self.onToggleRecordingSource = onToggleRecordingSource
        self.onToggle = onToggle
        self.onStartRecording = onStartRecording
        self.onStopRecording = onStopRecording
        self.onCancelRecording = onCancelRecording
        self.onTranslateSelection = onTranslateSelection
        self.onToggleSelectionLookupMode = onToggleSelectionLookupMode
        self.onRepasteLastTranscription = onRepasteLastTranscription
        self.onApplyActivePrompt = onApplyActivePrompt
        self.onSelectPromptAtIndex = onSelectPromptAtIndex
        self.onCyclePrompt = onCyclePrompt
        migrateTranslateSelectionShortcutIfNeeded()
        createEventTap()

        // Atalho customizado principal de gravação (quando ActivationKey.custom está selecionado).
        KeyboardShortcuts.onKeyDown(for: .customActivationShortcut) { [weak self] in
            self?.triggerCustomActivationDown(source: "KeyboardShortcuts")
        }
        KeyboardShortcuts.onKeyUp(for: .customActivationShortcut) { [weak self] in
            self?.triggerCustomActivationUp(source: "KeyboardShortcuts")
        }

        // Atalho global de toggle do Modo Prompt LLM.
        // Salva o frontmost app ANTES do toggle — garante que o paste do
        // resultado LLM vá para o app destino correto, mesmo quando o usuário entra
        // no Modo Prompt sem gravar antes.
        KeyboardShortcuts.onKeyDown(for: .togglePromptMode) { [weak self] in
            TextInserter.saveFocusedApp()
            self?.promptModeManager?.toggle()
        }

        // Caminho principal para atalhos de combinação via Carbon. O CGEvent tap
        // permanece como fallback para contextos onde Carbon não dispara.
        KeyboardShortcuts.onKeyDown(for: .translateSelection) { [weak self] in
            self?.triggerTranslateSelection(source: "KeyboardShortcuts")
        }

        KeyboardShortcuts.onKeyDown(for: .toggleRecordingSource) { [weak self] in
            self?.triggerRecordingSourceSwitch()
        }

        KeyboardShortcuts.onKeyDown(for: .toggleSelectionLookupMode) { [weak self] in
            self?.onToggleSelectionLookupMode?()
        }

        KeyboardShortcuts.onKeyDown(for: .repasteLastTranscription) { [weak self] in
            self?.triggerRepasteLastTranscription(source: "KeyboardShortcuts")
        }

        KeyboardShortcuts.onKeyDown(for: .applyActivePrompt) { [weak self] in
            self?.triggerApplyActivePrompt(source: "KeyboardShortcuts")
        }

        KeyboardShortcuts.onKeyDown(for: .cycleActivePrompt) { [weak self] in
            self?.triggerCyclePrompt(source: "KeyboardShortcuts")
        }
    }

    private func migrateTranslateSelectionShortcutIfNeeded() {
        guard KeyboardShortcuts.getShortcut(for: .translateSelection) == legacyTranslateSelectionShortcut else {
            return
        }

        KeyboardShortcuts.setShortcut(defaultTranslateSelectionShortcut, for: .translateSelection)
        hotkeyLogger.info("Atalho de tradução migrado de ⌥⌘T para ⌃⌥T para evitar conflito com a tecla de gravação")
    }

    /// Recria o event tap (usado quando a permissão de Accessibility é concedida após o startup).
    func recreateEventTap() {
        createEventTap()
    }

    /// Limpa o estado pendente de confirmação de duplo ESC (ex.: ao encerrar gravação normalmente).
    func resetEscapeConfirmation() {
        escapeConfirmationTask?.cancel()
        escapeConfirmationTask = nil
        firstEscapeAt = nil
        if isAwaitingEscapeConfirmation {
            isAwaitingEscapeConfirmation = false
            onEscapeConfirmationChanged?(false)
        }
    }

    // MARK: - CGEvent Tap

    private func createEventTap() {
        removeEventTap()

        // Verificar permissão de Accessibility antes de tentar criar o tap
        guard AXIsProcessTrusted() else {
            isEventTapActive = false
            return
        }

        // Captura flagsChanged (modificadores), keyDown e keyUp (Escape, atalhos e detecção limpa)
        let eventMask = (1 << CGEventType.flagsChanged.rawValue)
            | (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)

        // Pointer estável para self (capturado como Unmanaged)
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(eventMask),
            callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let manager = Unmanaged<HotkeyManager>.fromOpaque(refcon).takeUnretainedValue()

                // Se o tap for desabilitado pelo sistema, reabilitar
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let eventTap = manager.eventTap {
                        CGEvent.tapEnable(tap: eventTap, enable: true)
                    }
                    return Unmanaged.passUnretained(event)
                }

                let shouldConsume = manager.handleEvent(type: type, event: event)
                return shouldConsume ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: refcon
        ) else {
            isEventTapActive = false
            return
        }

        eventTap = tap
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        isEventTapActive = true
    }

    private func removeEventTap() {
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes)
            runLoopSource = nil
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
        isEventTapActive = false
    }

    // MARK: - Event Handling (chamado da callback C — NÃO é @MainActor)

    /// Nota: esta função é chamada da callback do CGEvent tap (thread do RunLoop),
    /// mas como o tap é adicionado ao RunLoop principal, roda na main thread.
    /// Retorna `true` quando o zspeak consumiu o evento e ele NÃO deve vazar para o app ativo.
    private nonisolated func handleEvent(type: CGEventType, event: CGEvent) -> Bool {
        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags
        let isAutoRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0

        return MainActor.assumeIsolated {
            switch type {
            case .keyDown:
                return processKeyDown(keyCode: keyCode, flags: flags, isAutoRepeat: isAutoRepeat)
            case .keyUp:
                return processKeyUp(keyCode: keyCode, flags: flags)
            case .flagsChanged:
                processFlagsChanged(keyCode: keyCode, flags: flags)
                return false
            default:
                return false
            }
        }
    }

    // MARK: - Processamento de Eventos (testável sem CGEventTap)

    /// Processa um evento `keyDown`. Retorna `true` se o evento foi consumido pelo zspeak.
    @discardableResult
    func processKeyDown(keyCode: UInt16, flags: CGEventFlags, isAutoRepeat: Bool = false) -> Bool {
        // Se uma tecla modificadora de ativação está segurada e o usuário pressionou
        // qualquer tecla normal (ex.: Right ⌘ + C, ⌥⌘I), o pressionamento deixa de ser
        // um toque limpo e NÃO deve disparar gravação ao soltar.
        if isActivationDown && activationKeyManager.selectedKey != .custom {
            markActivationDirty()
        }

        if keyCode == HotkeyKeyCode.escape.rawValue {
            guard !isAutoRepeat else {
                // Alinha consumo de auto-repeat com a mesma política de handleEscape()
                return shouldConsumeEscape()
            }
            return handleEscape()
        }

        // Atalho customizado de ativação quando ActivationKey.custom está selecionado
        if activationKeyManager.selectedKey == .custom,
           matchesKeyboardShortcut(keyCode: keyCode, flags: flags, name: .customActivationShortcut) {
            if !isAutoRepeat {
                triggerCustomActivationDown(source: "CGEvent")
            }
            return true
        }

        guard !isAutoRepeat else { return false }

        if matchesKeyboardShortcut(keyCode: keyCode, flags: flags, name: .toggleRecordingSource) {
            triggerRecordingSourceSwitch()
            return true
        }

        if matchesKeyboardShortcut(keyCode: keyCode, flags: flags, name: .translateSelection) {
            triggerTranslateSelection(source: "CGEvent")
            return true
        }

        if matchesKeyboardShortcut(keyCode: keyCode, flags: flags, name: .repasteLastTranscription) {
            triggerRepasteLastTranscription(source: "CGEvent")
            return true
        }

        if matchesKeyboardShortcut(keyCode: keyCode, flags: flags, name: .applyActivePrompt) {
            triggerApplyActivePrompt(source: "CGEvent")
            return true
        }

        if promptModeManager?.isEnabled == true,
           matchesKeyboardShortcut(keyCode: keyCode, flags: flags, name: .cycleActivePrompt) {
            triggerCyclePrompt(source: "CGEvent")
            return true
        }

        // Atalhos rápidos de seleção de prompt (1..9) quando em Modo Prompt e fora de gravação.
        // Aceita ⌃⌥1..9 globalmente (não conflita com abas ⌘1..9 de browsers/IDEs) e
        // ⌘1..9 quando o próprio zspeak está em foco.
        if handlePromptSelectionShortcut(keyCode: keyCode, flags: flags) {
            return true
        }

        return false
    }

    /// Processa um evento `keyUp`. Retorna `true` se o evento foi consumido pelo zspeak.
    @discardableResult
    func processKeyUp(keyCode: UInt16, flags: CGEventFlags) -> Bool {
        if activationKeyManager.selectedKey == .custom,
           isActivationDown,
           let configuredShortcut = KeyboardShortcuts.getShortcut(for: .customActivationShortcut),
           configuredShortcut.carbonKeyCode == Int(keyCode) {
            triggerCustomActivationUp(source: "CGEvent")
            return true
        }
        return false
    }

    /// Processa um evento `flagsChanged` (pressionar/soltar modificadores).
    func processFlagsChanged(keyCode: UInt16, flags: CGEventFlags) {
        let selectedKey = activationKeyManager.selectedKey
        defer { previousFlags = flags }

        guard selectedKey != .notSpecified && selectedKey != .custom else {
            return
        }

        let currentRelevant = flags.intersection(Self.relevantModifierMask)

        // Caso 1: tecla modificadora individual (ex.: Right ⌘, Right ⌥, Fn)
        if let expectedKeyCode = singleKeyCode(for: selectedKey),
           let expectedFlag = expectedFlagForSingleKey(selectedKey) {
            let isExpectedKeyEvent = (keyCode == expectedKeyCode)
            let isExpectedDown = isModifierKeyDown(keyCode: keyCode, flags: flags)
            let extraModifiers = currentRelevant.subtracting(expectedFlag)

            if isExpectedKeyEvent {
                if isExpectedDown && !isActivationDown {
                    // Borda de subida da tecla individual
                    let isCleanStart = extraModifiers.isEmpty
                    beginActivationPress(cleanStart: isCleanStart)
                } else if !isExpectedDown && isActivationDown {
                    // Borda de descida: soltou a tecla individual
                    endActivationPress()
                }
            } else if isActivationDown {
                // Qualquer outro modificador pressionado durante a tecla de ativação
                // invalida o toque limpo (ex.: Right ⌘ + ⇧).
                if !extraModifiers.isEmpty {
                    markActivationDirty()
                }
            }
            return
        }

        // Caso 2: combinação de 2 modificadores (ex.: ⌥ + ⌘)
        if let combo = comboFlags(for: selectedKey) {
            let comboMask: CGEventFlags = [combo.0, combo.1]
            let wasBothActive = previousFlags.contains(combo.0) && previousFlags.contains(combo.1)
            let bothActive = flags.contains(combo.0) && flags.contains(combo.1)
            let extraModifiers = currentRelevant.subtracting(comboMask)

            if !wasBothActive && bothActive {
                // Borda de subida estrita (!wasBothActive && bothActive)
                let isCleanStart = extraModifiers.isEmpty
                beginActivationPress(cleanStart: isCleanStart)
            } else if wasBothActive && bothActive {
                // Combo já estava ativo e outro modificador foi adicionado (ex.: ⌥⌘ + ⇧):
                // NÃO dispara novamente e marca o gesto como sujo.
                if !extraModifiers.isEmpty && isActivationDown {
                    markActivationDirty()
                }
            } else if wasBothActive && !bothActive {
                // Borda de descida do combo
                if isActivationDown {
                    endActivationPress()
                }
            }
        }
    }

    // MARK: - Atalhos de Prompt (1..9 e ciclo)

    private func handlePromptSelectionShortcut(keyCode: UInt16, flags: CGEventFlags) -> Bool {
        guard promptModeManager?.isEnabled == true else { return false }
        guard isRecordingProvider?() != true else { return false }
        guard let index = HotkeyKeyCode.promptIndex(for: keyCode) else { return false }

        let modifiers = modifierFlags(from: flags)
        let isControlOptionDigit = modifiers == [.control, .option]
        let isCommandDigitInSelfApp = modifiers == [.command] && isZSpeakFrontmost()

        guard isControlOptionDigit || isCommandDigitInSelfApp else { return false }
        onSelectPromptAtIndex?(index)
        return true
    }

    private func isZSpeakFrontmost() -> Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
    }

    // MARK: - Triggers com debounce

    private func triggerRecordingSourceSwitch() {
        let now = nowProvider()
        guard lastSourceShortcutAt.map({ now.timeIntervalSince($0) >= shortcutDebounce }) ?? true else { return }
        lastSourceShortcutAt = now
        onToggleRecordingSource?()
    }

    private func triggerTranslateSelection(source: String) {
        let now = nowProvider()
        if let lastTranslateShortcutAt,
           now.timeIntervalSince(lastTranslateShortcutAt) < shortcutDebounce {
            hotkeyLogger.debug("Atalho de tradução ignorado por debounce (\(source, privacy: .public))")
            return
        }

        lastTranslateShortcutAt = now
        hotkeyLogger.debug("Atalho de tradução da seleção acionado via \(source, privacy: .public)")
        TextInserter.saveFocusedApp()
        onTranslateSelection?()
    }

    private func triggerRepasteLastTranscription(source: String) {
        let now = nowProvider()
        guard lastRepasteShortcutAt.map({ now.timeIntervalSince($0) >= shortcutDebounce }) ?? true else { return }
        lastRepasteShortcutAt = now
        hotkeyLogger.debug("Atalho de re-colar última transcrição acionado via \(source, privacy: .public)")
        onRepasteLastTranscription?()
    }

    private func triggerApplyActivePrompt(source: String) {
        let now = nowProvider()
        guard lastApplyPromptShortcutAt.map({ now.timeIntervalSince($0) >= shortcutDebounce }) ?? true else { return }
        lastApplyPromptShortcutAt = now
        hotkeyLogger.debug("Atalho de aplicar prompt ativo acionado via \(source, privacy: .public)")
        onApplyActivePrompt?()
    }

    private func triggerCyclePrompt(source: String) {
        guard promptModeManager?.isEnabled == true else { return }
        let now = nowProvider()
        guard lastCyclePromptShortcutAt.map({ now.timeIntervalSince($0) >= 0.2 }) ?? true else { return }
        lastCyclePromptShortcutAt = now
        hotkeyLogger.debug("Atalho de ciclar prompt acionado via \(source, privacy: .public)")
        onCyclePrompt?()
    }

    /// Dispara o pressionamento do atalho customizado (`ActivationKey.custom`).
    func triggerCustomActivationDown(source: String = "Direct") {
        guard activationKeyManager.selectedKey == .custom else { return }
        let now = nowProvider()
        if let lastCustomDownAt, now.timeIntervalSince(lastCustomDownAt) < customKeyDebounce {
            return
        }
        lastCustomDownAt = now
        guard !isActivationDown else { return }
        hotkeyLogger.debug("Atalho customizado pressionado via \(source, privacy: .public)")
        beginActivationPress(cleanStart: true)
    }

    /// Dispara a soltura do atalho customizado (`ActivationKey.custom`).
    func triggerCustomActivationUp(source: String = "Direct") {
        guard activationKeyManager.selectedKey == .custom else { return }
        let now = nowProvider()
        if let lastCustomUpAt, now.timeIntervalSince(lastCustomUpAt) < customKeyDebounce {
            return
        }
        lastCustomUpAt = now
        guard isActivationDown else { return }
        hotkeyLogger.debug("Atalho customizado solto via \(source, privacy: .public)")
        endActivationPress()
    }

    private func matchesKeyboardShortcut(
        keyCode: UInt16,
        flags: CGEventFlags,
        name: KeyboardShortcuts.Name
    ) -> Bool {
        guard let configuredShortcut = KeyboardShortcuts.getShortcut(for: name),
              configuredShortcut.carbonKeyCode == Int(keyCode)
        else {
            return false
        }

        return modifierFlags(from: flags) == shortcutModifierFlags(configuredShortcut.modifiers)
    }

    private func modifierFlags(from flags: CGEventFlags) -> NSEvent.ModifierFlags {
        var modifiers = NSEvent.ModifierFlags()
        if flags.contains(.maskCommand) { modifiers.insert(.command) }
        if flags.contains(.maskAlternate) { modifiers.insert(.option) }
        if flags.contains(.maskControl) { modifiers.insert(.control) }
        if flags.contains(.maskShift) { modifiers.insert(.shift) }
        return modifiers
    }

    private func shortcutModifierFlags(_ flags: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
        var modifiers = NSEvent.ModifierFlags()
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        return modifiers
    }

    // MARK: - Escape Inteligente

    /// Só permite que `ESC` global dispense tradução, modal ou aviso `.error` — toasts
    /// `.info`/`.warning` não devem engolir `ESC` em apps externos como Vim ou terminais.
    static func shouldConsumeEscapeForOverlay(
        isSelectionTranslationVisible: Bool,
        transientNoticeKind: OverlayNotice.Kind?,
        isModalVisible: Bool = false
    ) -> Bool {
        isSelectionTranslationVisible || isModalVisible || transientNoticeKind == .error
    }

    /// Trata o pressionamento de ESC. Retorna `true` se o zspeak consumiu o evento
    /// (o CGEvent tap retorna `nil`, impedindo vazamento para Vim/modais/autocomplete).
    ///
    /// Prioridade:
    /// 1. Cancelar gravação em andamento (se `escapeToCancel == true`):
    ///    - `<= 5s`: cancela no primeiro ESC.
    ///    - `> 5s`: exige duplo ESC dentro de `1.5s`, notificando `onEscapeConfirmationChanged`.
    /// 2. Dispensar overlay descartável (ex.: tradução de seleção).
    /// 3. Desligar Modo Prompt.
    /// 4. Caso nada esteja ativo: retorna `false` (não consome ESC).
    @discardableResult
    func handleEscape() -> Bool {
        // 1. Prioridade máxima: gravação ativa (antes de desligar o Modo Prompt!)
        if let isRecording = isRecordingProvider?(), isRecording {
            guard activationKeyManager.escapeToCancel else {
                return false
            }

            let duration = recordingDurationProvider?() ?? 0
            if duration > Self.longRecordingEscapeThreshold {
                let now = nowProvider()
                if isAwaitingEscapeConfirmation,
                   let firstAt = firstEscapeAt,
                   now.timeIntervalSince(firstAt) <= Self.escapeConfirmationWindow {
                    resetEscapeConfirmation()
                    onCancelRecording?()
                    return true
                }

                // Primeiro ESC numa gravação longa: entra em modo de confirmação
                armEscapeConfirmation(at: now)
                return true
            }

            resetEscapeConfirmation()
            onCancelRecording?()
            return true
        }

        // Se não há gravação ativa, qualquer confirmação pendente deixa de fazer sentido
        resetEscapeConfirmation()

        // 2. Overlay descartável (ex.: tradução de seleção visível)
        if hasDismissibleOverlayProvider?() == true {
            onCancelRecording?()
            return true
        }

        // 3. Modo Prompt ativo (fora de gravação)
        if let modeManager = promptModeManager, modeManager.isEnabled {
            modeManager.disable()
            return true
        }

        // 4. Fallback legado caso nenhum provider de gravação tenha sido conectado ainda
        if isRecordingProvider == nil, activationKeyManager.escapeToCancel {
            onCancelRecording?()
        }

        return false
    }

    private func shouldConsumeEscape() -> Bool {
        if isRecordingProvider?() == true {
            return activationKeyManager.escapeToCancel
        }
        if hasDismissibleOverlayProvider?() == true {
            return true
        }
        if promptModeManager?.isEnabled == true {
            return true
        }
        return false
    }

    private func armEscapeConfirmation(at timestamp: Date) {
        escapeConfirmationTask?.cancel()
        firstEscapeAt = timestamp
        isAwaitingEscapeConfirmation = true
        onEscapeConfirmationChanged?(true)

        let window = Self.escapeConfirmationWindow
        escapeConfirmationTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(window))
            guard !Task.isCancelled else { return }
            self?.resetEscapeConfirmation()
        }
    }

    // MARK: - Verificações de Modificadores

    /// Verifica se o modificador foi pressionado (down) ou solto (up).
    private func isModifierKeyDown(keyCode: UInt16, flags: CGEventFlags) -> Bool {
        if keyCode == HotkeyKeyCode.fn.rawValue {
            return flags.contains(.maskSecondaryFn)
        }
        guard let flag = flagForKeyCode(keyCode) else { return false }
        return flags.contains(flag)
    }

    /// Retorna o CGEventFlags para um keycode de modificador.
    private func flagForKeyCode(_ keyCode: UInt16) -> CGEventFlags? {
        switch keyCode {
        case HotkeyKeyCode.leftCommand.rawValue, HotkeyKeyCode.rightCommand.rawValue:
            return .maskCommand
        case HotkeyKeyCode.leftOption.rawValue, HotkeyKeyCode.rightOption.rawValue:
            return .maskAlternate
        case HotkeyKeyCode.leftShift.rawValue, HotkeyKeyCode.rightShift.rawValue:
            return .maskShift
        case HotkeyKeyCode.leftControl.rawValue, HotkeyKeyCode.rightControl.rawValue:
            return .maskControl
        default:
            return nil
        }
    }

    // MARK: - Mapeamento ActivationKey → KeyCode/Flags

    private func singleKeyCode(for key: ActivationKey) -> UInt16? {
        switch key {
        case .rightCommand: return HotkeyKeyCode.rightCommand.rawValue
        case .rightOption: return HotkeyKeyCode.rightOption.rawValue
        case .rightShift: return HotkeyKeyCode.rightShift.rawValue
        case .rightControl: return HotkeyKeyCode.rightControl.rawValue
        case .fn: return HotkeyKeyCode.fn.rawValue
        default: return nil
        }
    }

    private func expectedFlagForSingleKey(_ key: ActivationKey) -> CGEventFlags? {
        switch key {
        case .rightCommand: return .maskCommand
        case .rightOption: return .maskAlternate
        case .rightShift: return .maskShift
        case .rightControl: return .maskControl
        case .fn: return .maskSecondaryFn
        default: return nil
        }
    }

    private func comboFlags(for key: ActivationKey) -> (CGEventFlags, CGEventFlags)? {
        switch key {
        case .optionCommand: return (.maskAlternate, .maskCommand)
        case .controlCommand: return (.maskControl, .maskCommand)
        case .controlOption: return (.maskControl, .maskAlternate)
        case .shiftCommand: return (.maskShift, .maskCommand)
        case .optionShift: return (.maskAlternate, .maskShift)
        case .controlShift: return (.maskControl, .maskShift)
        default: return nil
        }
    }

    // MARK: - Máquina de Estados de Ativação (Toggle / Hold / Híbrido / Double Tap)

    private func markActivationDirty() {
        otherKeyPressedDuringActivation = true
        hybridHoldTask?.cancel()
        hybridHoldTask = nil
    }

    private func beginActivationPress(cleanStart: Bool) {
        isActivationDown = true
        activationPressedAt = nowProvider()
        otherKeyPressedDuringActivation = !cleanStart
        hybridEnteredHold = false
        hybridHoldTask?.cancel()
        hybridHoldTask = nil

        let mode = activationKeyManager.activationMode
        switch mode {
        case .toggle, .doubleTap:
            // Dispara somente no keyUp limpo para evitar falsos positivos em atalhos de dev (⌘C, ⌥⌘I, etc.).
            break

        case .hold:
            if cleanStart && !isHolding {
                isHolding = true
                onStartRecording?()
            }

        case .hybrid:
            // Só agenda transição para hold-to-talk se o gesto começou limpo e ainda não está gravando.
            guard cleanStart, isRecordingProvider?() != true else { return }
            let threshold = Self.hybridHoldThreshold
            hybridHoldTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(threshold))
                guard !Task.isCancelled else { return }
                self?.promoteHybridToHoldIfStillPressed()
            }
        }
    }

    /// Promove um pressionamento no modo híbrido para hold-to-talk após o limiar de 300ms.
    func promoteHybridToHoldIfStillPressed() {
        guard activationKeyManager.activationMode == .hybrid,
              isActivationDown,
              !otherKeyPressedDuringActivation,
              !hybridEnteredHold else { return }

        hybridEnteredHold = true
        isHolding = true
        onStartRecording?()
    }

    private func endActivationPress() {
        let wasClean = !otherKeyPressedDuringActivation
        let pressedAt = activationPressedAt
        let enteredHold = hybridEnteredHold

        hybridHoldTask?.cancel()
        hybridHoldTask = nil
        isActivationDown = false
        activationPressedAt = nil
        otherKeyPressedDuringActivation = false
        hybridEnteredHold = false

        let mode = activationKeyManager.activationMode
        switch mode {
        case .toggle:
            guard wasClean else { return }
            onToggle?()

        case .hold:
            if isHolding {
                isHolding = false
                onStopRecording?()
            }

        case .hybrid:
            if enteredHold || isHolding {
                isHolding = false
                onStopRecording?()
                return
            }

            guard wasClean else { return }

            // Se já estava gravando (iniciado via toggle), um toque limpo encerra a gravação.
            if isRecordingProvider?() == true {
                onToggle?()
                return
            }

            // Se estava ocioso e o relógio já passou do limiar sem o timer promover para hold
            // (ex.: atraso de MainActor), não dispara start+stop sintético de 0ms nem toggle indevido.
            if let pressedAt,
               nowProvider().timeIntervalSince(pressedAt) > Self.hybridHoldThreshold {
                return
            }

            // Toque curto (<= 300ms): age como toggle.
            onToggle?()

        case .doubleTap:
            guard wasClean else {
                lastTapTime = nil
                return
            }

            let now = nowProvider()
            if let last = lastTapTime, now.timeIntervalSince(last) <= doubleTapInterval {
                lastTapTime = nil
                onToggle?()
            } else {
                lastTapTime = now
            }
        }
    }
}
