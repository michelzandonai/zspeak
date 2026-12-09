import CoreGraphics
import Foundation
import KeyboardShortcuts
import Testing
@testable import zspeak

@Suite(
    "HotkeyManager - Event Tap",
    .disabled(
        if: ProcessInfo.processInfo.environment["CI"] != nil,
        "Depende de AXIsProcessTrusted() — no runner CI retorna true e falsifica asserções."
    )
)
@MainActor
struct HotkeyManagerTests {

    @Test("estado inicial: isEventTapActive é false")
    func testInitialState() {
        let isolated = TestUserDefaults(prefix: "com.zspeak.tests.hotkey")
        defer { isolated.cleanup() }
        let akm = ActivationKeyManager(userDefaults: isolated.defaults)
        let manager = HotkeyManager(activationKeyManager: akm)
        #expect(manager.isEventTapActive == false)
    }

    @Test("setup sem Accessibility mantém isEventTapActive false")
    func testSetupCallsCreateEventTap() {
        let isolated = TestUserDefaults(prefix: "com.zspeak.tests.hotkey")
        defer { isolated.cleanup() }
        let akm = ActivationKeyManager(userDefaults: isolated.defaults)
        let manager = HotkeyManager(activationKeyManager: akm)

        manager.setup(
            onToggle: {},
            onStartRecording: {},
            onStopRecording: {},
            onCancelRecording: {},
            onTranslateSelection: {},
            onToggleSelectionLookupMode: {}
        )

        #expect(manager.isEventTapActive == false)
    }

    @Test("recreateEventTap sem Accessibility mantém isEventTapActive false")
    func testEventTapInactiveWithoutAccessibility() {
        let isolated = TestUserDefaults(prefix: "com.zspeak.tests.hotkey")
        defer { isolated.cleanup() }
        let akm = ActivationKeyManager(userDefaults: isolated.defaults)
        let manager = HotkeyManager(activationKeyManager: akm)

        manager.recreateEventTap()
        #expect(manager.isEventTapActive == false)
    }
}

@Suite("HotkeyManager - Máquina de Estados, Híbrido, Custom e ESC")
@MainActor
struct HotkeyManagerBehaviorTests {

    private final class MutableClock {
        var now: Date
        init(_ start: Date = Date(timeIntervalSince1970: 1_700_000_000)) { self.now = start }
        func advance(by seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
    }

    // MARK: - Toggle e Double Tap no keyUp limpo

    @Test("Toggle dispara apenas no keyUp limpo e ignora atalhos com outra tecla (Right ⌘ + C)")
    func toggleFiresOnlyOnCleanKeyUp() {
        let isolated = TestUserDefaults(prefix: "com.zspeak.tests.hotkey.toggle")
        defer { isolated.cleanup() }
        let akm = ActivationKeyManager(userDefaults: isolated.defaults)
        akm.selectedKey = .rightCommand
        akm.activationMode = .toggle

        let manager = HotkeyManager(activationKeyManager: akm)
        var toggles = 0
        manager.setup(
            onToggle: { toggles += 1 },
            onStartRecording: {},
            onStopRecording: {},
            onCancelRecording: {},
            onTranslateSelection: {},
            onToggleSelectionLookupMode: {}
        )

        // 1. KeyDown do Right ⌘ NÃO deve disparar toggle
        manager.processFlagsChanged(keyCode: HotkeyKeyCode.rightCommand.rawValue, flags: [.maskCommand])
        #expect(toggles == 0)

        // 2. KeyUp limpo do Right ⌘ dispara toggle
        manager.processFlagsChanged(keyCode: HotkeyKeyCode.rightCommand.rawValue, flags: [])
        #expect(toggles == 1)

        // 3. Right ⌘ + tecla C (cópia normal) NÃO deve disparar toggle ao soltar Right ⌘
        manager.processFlagsChanged(keyCode: HotkeyKeyCode.rightCommand.rawValue, flags: [.maskCommand])
        _ = manager.processKeyDown(keyCode: 8, flags: [.maskCommand]) // tecla 'C'
        manager.processFlagsChanged(keyCode: HotkeyKeyCode.rightCommand.rawValue, flags: [])
        #expect(toggles == 1)

        // 4. Right ⌘ + Shift (modificador extra) também NÃO deve disparar toggle
        manager.processFlagsChanged(keyCode: HotkeyKeyCode.rightCommand.rawValue, flags: [.maskCommand])
        manager.processFlagsChanged(keyCode: HotkeyKeyCode.leftShift.rawValue, flags: [.maskCommand, .maskShift])
        manager.processFlagsChanged(keyCode: HotkeyKeyCode.leftShift.rawValue, flags: [.maskCommand])
        manager.processFlagsChanged(keyCode: HotkeyKeyCode.rightCommand.rawValue, flags: [])
        #expect(toggles == 1)
    }

    @Test("Combo ⌥ + ⌘ checa borda estrita e adicionar ⇧ não dispara uma segunda vez")
    func comboEdgeDetectionIgnoresExtraModifiers() {
        let isolated = TestUserDefaults(prefix: "com.zspeak.tests.hotkey.combo")
        defer { isolated.cleanup() }
        let akm = ActivationKeyManager(userDefaults: isolated.defaults)
        akm.selectedKey = .optionCommand
        akm.activationMode = .toggle

        let manager = HotkeyManager(activationKeyManager: akm)
        var toggles = 0
        manager.setup(
            onToggle: { toggles += 1 },
            onStartRecording: {},
            onStopRecording: {},
            onCancelRecording: {},
            onTranslateSelection: {},
            onToggleSelectionLookupMode: {}
        )

        // Pressiona ⌥, depois ⌘ (borda de subida), depois solta ⌘ (borda de descida limpa)
        manager.processFlagsChanged(keyCode: HotkeyKeyCode.leftOption.rawValue, flags: [.maskAlternate])
        manager.processFlagsChanged(keyCode: HotkeyKeyCode.leftCommand.rawValue, flags: [.maskAlternate, .maskCommand])
        #expect(toggles == 0)
        manager.processFlagsChanged(keyCode: HotkeyKeyCode.leftCommand.rawValue, flags: [.maskAlternate])
        #expect(toggles == 1)
        manager.processFlagsChanged(keyCode: HotkeyKeyCode.leftOption.rawValue, flags: [])

        // Pressiona ⌥ + ⌘ e adiciona ⇧: não deve disparar no ⇧ nem ao soltar
        manager.processFlagsChanged(keyCode: HotkeyKeyCode.leftOption.rawValue, flags: [.maskAlternate])
        manager.processFlagsChanged(keyCode: HotkeyKeyCode.leftCommand.rawValue, flags: [.maskAlternate, .maskCommand])
        manager.processFlagsChanged(keyCode: HotkeyKeyCode.leftShift.rawValue, flags: [.maskAlternate, .maskCommand, .maskShift])
        manager.processFlagsChanged(keyCode: HotkeyKeyCode.leftShift.rawValue, flags: [.maskAlternate, .maskCommand])
        manager.processFlagsChanged(keyCode: HotkeyKeyCode.leftCommand.rawValue, flags: [.maskAlternate])
        manager.processFlagsChanged(keyCode: HotkeyKeyCode.leftOption.rawValue, flags: [])
        #expect(toggles == 1)
    }

    @Test("Double Tap exige dois keyUps limpos dentro do intervalo")
    func doubleTapRequiresTwoCleanKeyUps() {
        let isolated = TestUserDefaults(prefix: "com.zspeak.tests.hotkey.doubletap")
        defer { isolated.cleanup() }
        let akm = ActivationKeyManager(userDefaults: isolated.defaults)
        akm.selectedKey = .rightCommand
        akm.activationMode = .doubleTap

        let clock = MutableClock()
        let manager = HotkeyManager(activationKeyManager: akm, nowProvider: { clock.now })
        var toggles = 0
        manager.setup(
            onToggle: { toggles += 1 },
            onStartRecording: {},
            onStopRecording: {},
            onCancelRecording: {},
            onTranslateSelection: {},
            onToggleSelectionLookupMode: {}
        )

        // Primeiro toque limpo
        manager.processFlagsChanged(keyCode: HotkeyKeyCode.rightCommand.rawValue, flags: [.maskCommand])
        manager.processFlagsChanged(keyCode: HotkeyKeyCode.rightCommand.rawValue, flags: [])
        #expect(toggles == 0)

        // Segundo toque 150ms depois → dispara toggle
        clock.advance(by: 0.15)
        manager.processFlagsChanged(keyCode: HotkeyKeyCode.rightCommand.rawValue, flags: [.maskCommand])
        #expect(toggles == 0) // Só no keyUp!
        manager.processFlagsChanged(keyCode: HotkeyKeyCode.rightCommand.rawValue, flags: [])
        #expect(toggles == 1)
    }

    // MARK: - Modo Híbrido

    @Test("Modo Híbrido: toque curto (<= 300ms) faz toggle; segurar (> 300ms) faz hold-to-talk")
    func hybridModeShortTapTogglesAndLongHoldHolds() {
        let isolated = TestUserDefaults(prefix: "com.zspeak.tests.hotkey.hybrid")
        defer { isolated.cleanup() }
        let akm = ActivationKeyManager(userDefaults: isolated.defaults)
        akm.selectedKey = .rightCommand
        akm.activationMode = .hybrid

        let clock = MutableClock()
        let manager = HotkeyManager(activationKeyManager: akm, nowProvider: { clock.now })
        var toggles = 0
        var starts = 0
        var stops = 0
        var recording = false

        manager.isRecordingProvider = { recording }
        manager.setup(
            onToggle: {
                toggles += 1
                recording.toggle()
            },
            onStartRecording: {
                starts += 1
                recording = true
            },
            onStopRecording: {
                stops += 1
                recording = false
            },
            onCancelRecording: {},
            onTranslateSelection: {},
            onToggleSelectionLookupMode: {}
        )

        // 1. Toque curto (100ms) → toggle inicia gravação
        manager.processFlagsChanged(keyCode: HotkeyKeyCode.rightCommand.rawValue, flags: [.maskCommand])
        clock.advance(by: 0.10)
        manager.processFlagsChanged(keyCode: HotkeyKeyCode.rightCommand.rawValue, flags: [])
        #expect(toggles == 1)
        #expect(starts == 0)
        #expect(recording == true)

        // 2. Segundo toque curto → toggle para gravação
        clock.advance(by: 0.50)
        manager.processFlagsChanged(keyCode: HotkeyKeyCode.rightCommand.rawValue, flags: [.maskCommand])
        clock.advance(by: 0.10)
        manager.processFlagsChanged(keyCode: HotkeyKeyCode.rightCommand.rawValue, flags: [])
        #expect(toggles == 2)
        #expect(recording == false)

        // 3. Segurar > 300ms → entra em hold-to-talk (start) e ao soltar chama stop
        clock.advance(by: 0.50)
        manager.processFlagsChanged(keyCode: HotkeyKeyCode.rightCommand.rawValue, flags: [.maskCommand])
        clock.advance(by: 0.35)
        manager.promoteHybridToHoldIfStillPressed()
        #expect(starts == 1)
        #expect(stops == 0)
        #expect(recording == true)

        manager.processFlagsChanged(keyCode: HotkeyKeyCode.rightCommand.rawValue, flags: [])
        #expect(stops == 1)
        #expect(recording == false)
        #expect(toggles == 2)
    }

    // MARK: - Atalho customizado (.custom)

    @Test("ActivationKey.custom dispara gravação nos modos Toggle e Hold")
    func customActivationShortcutWorksEndToEnd() {
        let isolated = TestUserDefaults(prefix: "com.zspeak.tests.hotkey.custom")
        defer { isolated.cleanup() }
        let akm = ActivationKeyManager(userDefaults: isolated.defaults)
        akm.selectedKey = .custom
        akm.activationMode = .toggle

        let clock = MutableClock()
        let manager = HotkeyManager(activationKeyManager: akm, nowProvider: { clock.now })
        var toggles = 0
        var starts = 0
        var stops = 0

        manager.setup(
            onToggle: { toggles += 1 },
            onStartRecording: { starts += 1 },
            onStopRecording: { stops += 1 },
            onCancelRecording: {},
            onTranslateSelection: {},
            onToggleSelectionLookupMode: {}
        )

        manager.triggerCustomActivationDown(source: "Test")
        #expect(toggles == 0)
        manager.triggerCustomActivationUp(source: "Test")
        #expect(toggles == 1)

        // Modo Hold com custom
        akm.activationMode = .hold
        clock.advance(by: 0.5)
        manager.triggerCustomActivationDown(source: "Test")
        #expect(starts == 1)
        #expect(stops == 0)
        clock.advance(by: 0.5)
        manager.triggerCustomActivationUp(source: "Test")
        #expect(stops == 1)
    }

    // MARK: - ESC inteligente e consumo no CGEvent tap

    @Test("ESC prioriza cancelar gravação antes do Modo Prompt e consome o evento")
    func escapePrioritizesRecordingOverPromptMode() {
        let isolated = TestUserDefaults(prefix: "com.zspeak.tests.hotkey.esc")
        defer { isolated.cleanup() }
        let akm = ActivationKeyManager(userDefaults: isolated.defaults)
        let promptMode = PromptModeManager(userDefaults: isolated.defaults)
        promptMode.enable()

        let manager = HotkeyManager(activationKeyManager: akm)
        manager.promptModeManager = promptMode

        var recording = true
        var cancels = 0
        manager.isRecordingProvider = { recording }
        manager.recordingDurationProvider = { 2.0 } // <= 5s (curta)
        manager.setup(
            onToggle: {},
            onStartRecording: {},
            onStopRecording: {},
            onCancelRecording: {
                cancels += 1
                recording = false
            },
            onTranslateSelection: {},
            onToggleSelectionLookupMode: {}
        )

        // 1º ESC durante gravação curta: cancela gravação, MANTÉM Modo Prompt ligado, e consome ESC
        let consumedFirst = manager.processKeyDown(keyCode: HotkeyKeyCode.escape.rawValue, flags: [])
        #expect(consumedFirst == true)
        #expect(cancels == 1)
        #expect(promptMode.isEnabled == true)

        // 2º ESC já fora de gravação: desliga Modo Prompt e consome ESC
        let consumedSecond = manager.processKeyDown(keyCode: HotkeyKeyCode.escape.rawValue, flags: [])
        #expect(consumedSecond == true)
        #expect(promptMode.isEnabled == false)

        // 3º ESC totalmente ocioso: NÃO consome (deixa passar para Vim / app ativo)
        let consumedIdle = manager.processKeyDown(keyCode: HotkeyKeyCode.escape.rawValue, flags: [])
        #expect(consumedIdle == false)
    }

    @Test("ESC em gravação longa (> 5s) exige duplo ESC dentro de 1.5s e notifica overlay")
    func escapeOnLongRecordingRequiresDoublePressWithinWindow() {
        let isolated = TestUserDefaults(prefix: "com.zspeak.tests.hotkey.esclong")
        defer { isolated.cleanup() }
        let akm = ActivationKeyManager(userDefaults: isolated.defaults)

        let clock = MutableClock()
        let manager = HotkeyManager(activationKeyManager: akm, nowProvider: { clock.now })

        var recording = true
        var cancels = 0
        var confirmationEvents: [Bool] = []

        manager.isRecordingProvider = { recording }
        manager.recordingDurationProvider = { 12.0 } // > 5s (longa)
        manager.onEscapeConfirmationChanged = { confirmationEvents.append($0) }
        manager.setup(
            onToggle: {},
            onStartRecording: {},
            onStopRecording: {},
            onCancelRecording: {
                cancels += 1
                recording = false
            },
            onTranslateSelection: {},
            onToggleSelectionLookupMode: {}
        )

        // 1º ESC: não cancela ainda, arma confirmação e consome evento
        let firstConsumed = manager.processKeyDown(keyCode: HotkeyKeyCode.escape.rawValue, flags: [])
        #expect(firstConsumed == true)
        #expect(cancels == 0)
        #expect(manager.isAwaitingEscapeConfirmation == true)
        #expect(confirmationEvents == [true])

        // Se passar mais de 1.5s, outro ESC só re-arma confirmação (não descarta áudio!)
        clock.advance(by: 2.0)
        let afterExpiryConsumed = manager.processKeyDown(keyCode: HotkeyKeyCode.escape.rawValue, flags: [])
        #expect(afterExpiryConsumed == true)
        #expect(cancels == 0)
        #expect(manager.isAwaitingEscapeConfirmation == true)

        // 2º ESC dentro de 1.5s (0.6s depois): cancela gravação e limpa confirmação
        clock.advance(by: 0.6)
        let secondConsumed = manager.processKeyDown(keyCode: HotkeyKeyCode.escape.rawValue, flags: [])
        #expect(secondConsumed == true)
        #expect(cancels == 1)
        #expect(manager.isAwaitingEscapeConfirmation == false)
        #expect(confirmationEvents.last == false)
    }

    // MARK: - Seleção rápida de prompts 1..9 no Modo Prompt

    @Test("⌃⌥1..9 seleciona prompt correspondente apenas quando Modo Prompt está ativo")
    func promptDigitShortcutsWorkOnlyInPromptMode() {
        let isolated = TestUserDefaults(prefix: "com.zspeak.tests.hotkey.digits")
        defer { isolated.cleanup() }
        let akm = ActivationKeyManager(userDefaults: isolated.defaults)
        let promptMode = PromptModeManager(userDefaults: isolated.defaults)

        let manager = HotkeyManager(activationKeyManager: akm)
        manager.promptModeManager = promptMode
        manager.isRecordingProvider = { false }

        var selectedIndices: [Int] = []
        manager.setup(
            onToggle: {},
            onStartRecording: {},
            onStopRecording: {},
            onCancelRecording: {},
            onTranslateSelection: {},
            onToggleSelectionLookupMode: {},
            onSelectPromptAtIndex: { selectedIndices.append($0) }
        )

        // Modo Prompt desligado: não consome nem dispara
        let consumedOff = manager.processKeyDown(
            keyCode: HotkeyKeyCode.digit2.rawValue,
            flags: [.maskControl, .maskAlternate]
        )
        #expect(consumedOff == false)
        #expect(selectedIndices.isEmpty)

        // Modo Prompt ligado: ⌃⌥2 seleciona índice 1 e consome o evento
        promptMode.enable()
        let consumedOn = manager.processKeyDown(
            keyCode: HotkeyKeyCode.digit2.rawValue,
            flags: [.maskControl, .maskAlternate]
        )
        #expect(consumedOn == true)
        #expect(selectedIndices == [1])
    }

    @Test("cycleActivePrompt não consome CGEvent quando Modo Prompt está desligado")
    func cycleActivePromptDoesNotConsumeWhenPromptModeDisabled() {
        let isolated = TestUserDefaults(prefix: "com.zspeak.tests.hotkey.cycle")
        defer { isolated.cleanup() }
        let akm = ActivationKeyManager(userDefaults: isolated.defaults)
        let promptMode = PromptModeManager(userDefaults: isolated.defaults)

        let previousShortcut = KeyboardShortcuts.getShortcut(for: .cycleActivePrompt)
        let testShortcut = KeyboardShortcuts.Shortcut(.n, modifiers: [.control, .option])
        KeyboardShortcuts.setShortcut(testShortcut, for: .cycleActivePrompt)
        defer { KeyboardShortcuts.setShortcut(previousShortcut, for: .cycleActivePrompt) }

        let manager = HotkeyManager(activationKeyManager: akm)
        manager.promptModeManager = promptMode
        var cycleCount = 0
        manager.setup(
            onToggle: {},
            onStartRecording: {},
            onStopRecording: {},
            onCancelRecording: {},
            onTranslateSelection: {},
            onToggleSelectionLookupMode: {},
            onCyclePrompt: { cycleCount += 1 }
        )

        // Modo Prompt desligado: NÃO consome nem dispara
        let consumedOff = manager.processKeyDown(
            keyCode: UInt16(testShortcut.carbonKeyCode),
            flags: [.maskControl, .maskAlternate]
        )
        #expect(consumedOff == false)
        #expect(cycleCount == 0)

        // Modo Prompt ligado: consome e cicla
        promptMode.enable()
        let consumedOn = manager.processKeyDown(
            keyCode: UInt16(testShortcut.carbonKeyCode),
            flags: [.maskControl, .maskAlternate]
        )
        #expect(consumedOn == true)
        #expect(cycleCount == 1)
    }

    @Test("Auto-repeat de ESC respeita escapeToCancel e cobre overlay descartável")
    func escapeAutoRepeatMatchesEscapePolicy() {
        let isolated = TestUserDefaults(prefix: "com.zspeak.tests.hotkey.escrepeat")
        defer { isolated.cleanup() }
        let akm = ActivationKeyManager(userDefaults: isolated.defaults)
        let manager = HotkeyManager(activationKeyManager: akm)

        var recording = true
        var hasOverlay = false
        manager.isRecordingProvider = { recording }
        manager.hasDismissibleOverlayProvider = { hasOverlay }

        // Gravando com escapeToCancel == false → NÃO consome auto-repeat
        akm.escapeToCancel = false
        #expect(manager.processKeyDown(keyCode: HotkeyKeyCode.escape.rawValue, flags: [], isAutoRepeat: true) == false)

        // Gravando com escapeToCancel == true → consome auto-repeat
        akm.escapeToCancel = true
        #expect(manager.processKeyDown(keyCode: HotkeyKeyCode.escape.rawValue, flags: [], isAutoRepeat: true) == true)

        // Fora de gravação, mas com overlay descartável ativo → consome auto-repeat
        recording = false
        hasOverlay = true
        #expect(manager.processKeyDown(keyCode: HotkeyKeyCode.escape.rawValue, flags: [], isAutoRepeat: true) == true)

        // Totalmente ocioso → NÃO consome auto-repeat
        hasOverlay = false
        #expect(manager.processKeyDown(keyCode: HotkeyKeyCode.escape.rawValue, flags: [], isAutoRepeat: true) == false)
    }

    @Test("Modo Híbrido sem promoção do timer após >300ms não dispara start+stop sintético de 0ms")
    func hybridLateReleaseWithoutTimerPromotionDoesNotEmitZeroDurationHold() {
        let isolated = TestUserDefaults(prefix: "com.zspeak.tests.hotkey.hybridnopulse")
        defer { isolated.cleanup() }
        let akm = ActivationKeyManager(userDefaults: isolated.defaults)
        akm.selectedKey = .rightCommand
        akm.activationMode = .hybrid

        let clock = MutableClock()
        let manager = HotkeyManager(activationKeyManager: akm, nowProvider: { clock.now })
        var toggles = 0
        var starts = 0
        var stops = 0
        manager.isRecordingProvider = { false }
        manager.setup(
            onToggle: { toggles += 1 },
            onStartRecording: { starts += 1 },
            onStopRecording: { stops += 1 },
            onCancelRecording: {},
            onTranslateSelection: {},
            onToggleSelectionLookupMode: {}
        )

        manager.processFlagsChanged(keyCode: HotkeyKeyCode.rightCommand.rawValue, flags: [.maskCommand])
        // Relógio passa de 300ms sem promoteHybridToHoldIfStillPressed() rodar (ex.: atraso de MainActor)
        clock.advance(by: 0.45)
        manager.processFlagsChanged(keyCode: HotkeyKeyCode.rightCommand.rawValue, flags: [])

        #expect(starts == 0)
        #expect(stops == 0)
        #expect(toggles == 0)
    }
}

@Suite("Recording source and global shortcuts")
struct RecordingSourceShortcutTests {
    @Test("Atalho padrão usa Control Option A e novos nomes globais são distintos")
    func defaultSourceShortcutAndNewGlobalNames() {
        #expect(KeyboardShortcuts.Name.toggleRecordingSource.defaultShortcut == KeyboardShortcuts.Shortcut(.a, modifiers: [.control, .option]))
        #expect(KeyboardShortcuts.Name.toggleRecordingSource != .translateSelection)
        #expect(KeyboardShortcuts.Name.repasteLastTranscription != .applyActivePrompt)
        #expect(KeyboardShortcuts.Name.applyActivePrompt != .cycleActivePrompt)
        #expect(KeyboardShortcuts.Name.customActivationShortcut != .togglePromptMode)
    }
}
