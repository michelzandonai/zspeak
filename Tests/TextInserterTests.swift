import AppKit
import Foundation
import Testing
@testable import zspeak

@Suite(
    "TextInserter",
    .disabled(
        if: ProcessInfo.processInfo.environment["CI"] != nil,
        "Depende de AXIsProcessTrusted() — no runner CI retorna true e falsifica asserções."
    )
)
@MainActor
struct TextInserterTests {

    @Test("previousApp começa nil")
    func testPreviousAppStartsNil() async {
        await withTextInserterLock {
            TextInserter.previousApp = nil
            #expect(TextInserter.previousApp == nil)
        }
    }

    @Test("saveFocusedApp define previousApp")
    func testSaveFocusedAppSetsValue() async {
        await withTextInserterLock {
            TextInserter.previousApp = nil
            TextInserter.saveFocusedApp()
            #expect(TextInserter.previousApp != nil)
        }
    }

    @Test("insert retorna false sem permissão de Acessibilidade no modo instant")
    func testInsertReturnsFalseWithoutAccessibility() async {
        await withTextInserterLock {
            let isolated = TestUserDefaults(prefix: "com.zspeak.tests.inserter")
            defer { isolated.cleanup() }
            let inserter = TextInserter(userDefaults: isolated.defaults)
            let result = await inserter.insert("texto de teste")
            #expect(result == false)
        }
    }

    @Test("insert com string vazia retorna false sem Acessibilidade")
    func testInsertEmptyStringReturnsFalse() async {
        await withTextInserterLock {
            let isolated = TestUserDefaults(prefix: "com.zspeak.tests.inserter")
            defer { isolated.cleanup() }
            let inserter = TextInserter(userDefaults: isolated.defaults)
            let result = await inserter.insert("")
            #expect(result == false)
        }
    }

    @Test("copyToClipboard atualiza o clipboard")
    func testCopyToClipboard() async {
        await withTextInserterLock {
            let inserter = TextInserter()
            inserter.copyToClipboard("zspeak teste")
            #expect(NSPasteboard.general.string(forType: .string) == "zspeak teste")
        }
    }
}

@Suite("TextInserter - Políticas de foco, clipboard e pasteMode", .serialized)
@MainActor
struct TextInserterPolicyTests {

    @Test("Janela padrão de restauração do clipboard é de 600ms")
    func defaultClipboardRestoreDelayIs600ms() async {
        await withTextInserterLock {
            #expect(TextInserter.clipboardRestoreDelay == 600_000_000)
        }
    }

    @Test("shouldActivatePreviousApp só reativa quando frontmost é o próprio zspeak")
    func onlyActivatesPreviousAppWhenZSpeakIsFrontmost() {
        let selfPID: pid_t = 100
        let targetPID: pid_t = 200
        let switchedAppPID: pid_t = 300

        // App alvo já é o frontmost → NÃO ativa nem dorme 250ms
        #expect(TextInserter.shouldActivatePreviousApp(
            frontmostPID: targetPID,
            previousAppPID: targetPID,
            selfPID: selfPID
        ) == false)

        // Usuário trocou para outro app intencionalmente → NÃO rouba foco
        #expect(TextInserter.shouldActivatePreviousApp(
            frontmostPID: switchedAppPID,
            previousAppPID: targetPID,
            selfPID: selfPID
        ) == false)

        // Frontmost é o próprio zspeak e previousApp é app externo → reativa previousApp
        #expect(TextInserter.shouldActivatePreviousApp(
            frontmostPID: selfPID,
            previousAppPID: targetPID,
            selfPID: selfPID
        ) == true)

        // Frontmost é o próprio zspeak mas previousApp também é zspeak → não reativa
        #expect(TextInserter.shouldActivatePreviousApp(
            frontmostPID: selfPID,
            previousAppPID: selfPID,
            selfPID: selfPID
        ) == false)
    }

    @Test("shouldRestoreClipboard mantém transcrição no clipboard quando campo não é editável ou preferência ativa")
    func clipboardRestorePolicyPreservesFallback() {
        // Campo editável + preferência desligada → pode restaurar
        #expect(TextInserter.shouldRestoreClipboard(
            isFocusedElementEditable: true,
            keepTranscriptionInClipboard: false
        ) == true)

        // Sem campo editável → mantém transcrição no clipboard como fallback
        #expect(TextInserter.shouldRestoreClipboard(
            isFocusedElementEditable: false,
            keepTranscriptionInClipboard: false
        ) == false)

        // Preferência "Sempre manter transcrição no clipboard" ativa → nunca restaura
        #expect(TextInserter.shouldRestoreClipboard(
            isFocusedElementEditable: true,
            keepTranscriptionInClipboard: true
        ) == false)
    }

    @Test("insert respeita pasteMode == clipboard fazendo copyOnly sem exigir Acessibilidade")
    func insertRespectsClipboardOnlyPasteMode() async {
        await withTextInserterLock {
            let isolated = TestUserDefaults(prefix: "com.zspeak.tests.pastemode")
            defer { isolated.cleanup() }
            isolated.defaults.set("clipboard", forKey: TextInserter.pasteModeKey)

            TextInserter.lastPastedCount = 42
            let inserter = TextInserter(userDefaults: isolated.defaults)
            let ok = await inserter.insert("somente no clipboard")

            #expect(ok == true)
            #expect(NSPasteboard.general.string(forType: .string) == "somente no clipboard")
            #expect(TextInserter.lastPastedCount == 0)
            #expect(TextInserter.lastPastedAppPID == nil)
        }
    }

    @Test("resetLastPaste zera lastPastedCount e lastPastedAppPID")
    func resetLastPasteClearsState() async {
        await withTextInserterLock {
            TextInserter.lastPastedCount = 15
            TextInserter.lastPastedAppPID = 999
            TextInserter.resetLastPaste()
            #expect(TextInserter.lastPastedCount == 0)
            #expect(TextInserter.lastPastedAppPID == nil)
        }
    }

    @Test("keepTranscriptionInClipboard é false por padrão e lê da suite isolada")
    func keepTranscriptionInClipboardDefaultAndOverride() {
        let isolated = TestUserDefaults(prefix: "com.zspeak.tests.keepclip")
        defer { isolated.cleanup() }

        #expect(TextInserter.shouldKeepTranscriptionInClipboard(userDefaults: isolated.defaults) == false)
        isolated.defaults.set(true, forKey: TextInserter.keepTranscriptionInClipboardKey)
        #expect(TextInserter.shouldKeepTranscriptionInClipboard(userDefaults: isolated.defaults) == true)
    }
}

@Suite("ErrorMapper - Mensagens em português por domínio")
struct ErrorMapperTests {

    @Test("Traduz erros de permissão, microfone, VAD, paste, ASR, LLM e rede")
    func translatesAllSupportedErrorDomains() {
        // Permissão
        let axMsg = ErrorMapper.friendlyMessage(for: ZSpeakUserError.accessibilityPermissionRequired)
        #expect(axMsg.contains("Acessibilidade"))
        #expect(ErrorMapper.category(for: ZSpeakUserError.accessibilityPermissionRequired) == .permission)

        // Microfone (OSStatus CoreAudio)
        let micError = NSError(domain: NSOSStatusErrorDomain, code: -10868)
        #expect(ErrorMapper.friendlyMessage(for: micError).contains("microfone"))
        #expect(ErrorMapper.category(for: micError) == .microphone)

        // VAD
        #expect(ErrorMapper.friendlyMessage(for: ZSpeakUserError.noSpeechDetected).contains("Nenhuma fala"))
        #expect(ErrorMapper.category(for: ZSpeakUserError.noSpeechDetected) == .vad)

        // Paste
        #expect(ErrorMapper.friendlyMessage(for: ZSpeakUserError.pasteFailedCopiedToClipboard).contains("clipboard"))
        #expect(ErrorMapper.category(for: ZSpeakUserError.pasteFailedCopiedToClipboard) == .paste)

        // ASR
        #expect(ErrorMapper.friendlyMessage(for: ZSpeakUserError.asrModelNotReady).contains("transcrição"))
        #expect(ErrorMapper.category(for: ZSpeakUserError.asrModelNotReady) == .asr)

        // LLM
        #expect(ErrorMapper.friendlyMessage(for: LLMCorrectionManager.LLMError.modelNotReady).contains("LLM"))
        #expect(ErrorMapper.category(for: LLMCorrectionManager.LLMError.modelNotReady) == .llm)

        // Rede
        let offline = URLError(.notConnectedToInternet)
        #expect(ErrorMapper.friendlyMessage(for: offline).contains("internet"))
        #expect(ErrorMapper.category(for: offline) == .network)

        // Cancelamento
        #expect(ErrorMapper.friendlyMessage(for: CancellationError()) == "Operação cancelada.")
        #expect(ErrorMapper.category(for: CancellationError()) == .cancelled)
    }
}

@Suite("Proteção da correção no editor")
struct PasteSafetyTests {
    @Test("A primeira correção exige a mesma posição sem texto selecionado")
    func deferredPrompt() {
        let same = CFRange(location: 7, length: 0)
        #expect(TextInserter.canDeliverDeferred(sameField: true, start: 7, selection: same))
        #expect(!TextInserter.canDeliverDeferred(sameField: false, start: 7, selection: same))
        #expect(!TextInserter.canDeliverDeferred(sameField: true, start: 6, selection: same))
        #expect(!TextInserter.canDeliverDeferred(sameField: true, start: 7, selection: CFRange(location: 7, length: 1)))
    }

    @Test("Só corrige o trecho original no mesmo campo com o cursor após o texto")
    func exactFieldAndUTF16Range() {
        let original = "você 👩🏽‍💻"
        let end = 8 + original.utf16.count
        func allowed(_ field: Bool, _ location: Int, _ length: Int, _ text: String?) -> Bool {
            TextInserter.canCorrectPaste(sameField: field, start: 8, original: original,
                                         caret: CFRange(location: location, length: length), current: text)
        }
        #expect(allowed(true, end, 0, original))
        #expect(!allowed(false, end, 0, original))
        #expect(!allowed(true, end + 1, 0, original))
        #expect(!allowed(true, end, 1, original))
        #expect(!allowed(true, end, 0, "outro texto"))
        #expect(!allowed(true, end, 0, nil))
        #expect(!allowed(true, end, 0, original.decomposedStringWithCanonicalMapping))
    }
}
