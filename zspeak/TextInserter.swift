import AppKit
import ApplicationServices
import CoreGraphics
import os.log

private let logger = Logger(subsystem: "com.zspeak", category: "TextInserter")

/// Insere texto no app ativo via clipboard + Cmd+V simulado.
/// Requer permissão de Acessibilidade (System Settings > Privacy > Accessibility).
struct TextInserter {

    /// Chave UserDefaults do modo de inserção ("instant" ou "clipboard").
    static let pasteModeKey = "pasteMode"

    /// Chave UserDefaults da preferência "Sempre manter transcrição no clipboard" (default: false).
    static let keepTranscriptionInClipboardKey = "keepTranscriptionInClipboard"

    /// App que estava em foco antes de iniciar a gravação.
    @MainActor static var previousApp: NSRunningApplication?

    /// Quantidade de chars (grapheme clusters) do último texto colado via insert/replaceLastPaste.
    /// Usado em replaceLastPaste para deletar exatamente N chars via Backspace antes de colar
    /// o novo texto — evita Cmd+Z que agrupa operações e destrói edições anteriores do usuário.
    @MainActor static var lastPastedCount: Int = 0

    /// PID do app onde ocorreu o último paste bem-sucedido — evita que `replaceLastPaste`
    /// envie backspaces no app errado se o usuário trocou de janela.
    @MainActor static var lastPastedAppPID: pid_t?

    /// Task pendente de restauração do clipboard, agendada após paste bem-sucedido.
    /// Operações subsequentes aguardam sua conclusão antes de capturar novo snapshot,
    /// para não fotografar um estado intermediário nosso em vez do conteúdo do usuário.
    @MainActor static var pendingClipboardRestore: Task<Void, Never>?

    /// Delay antes de restaurar o clipboard após o Cmd+V (~600ms para dar folga a
    /// apps Electron/browsers sob carga que consomem o pasteboard assincronamente).
    @MainActor static var clipboardRestoreDelay: UInt64 = 600_000_000

    /// Hook opcional para injetar verificação de campo editável em testes sem AX real.
    @MainActor static var focusedElementEditableChecker: (@MainActor (NSRunningApplication?) -> Bool)?

    private let userDefaults: UserDefaults

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }

    // MARK: - Preferências e Políticas Puras

    /// Retorna true quando o usuário configurou `pasteMode == "clipboard"` ("Apenas copiar").
    @MainActor static func isClipboardOnlyMode(userDefaults: UserDefaults = .standard) -> Bool {
        userDefaults.string(forKey: pasteModeKey) == "clipboard"
    }

    /// Retorna true quando o usuário ativou "Sempre manter transcrição no clipboard".
    @MainActor static func shouldKeepTranscriptionInClipboard(userDefaults: UserDefaults = .standard) -> Bool {
        userDefaults.bool(forKey: keepTranscriptionInClipboardKey)
    }

    /// Decide se o clipboard anterior deve ser restaurado após um Cmd+V bem-sucedido.
    /// Mantém a transcrição no clipboard como fallback se não houver campo editável
    /// confirmado ou se a preferência `keepTranscriptionInClipboard` estiver ativa.
    @MainActor static func shouldRestoreClipboard(
        isFocusedElementEditable: Bool,
        keepTranscriptionInClipboard: Bool
    ) -> Bool {
        guard !keepTranscriptionInClipboard else { return false }
        return isFocusedElementEditable
    }

    /// Decide se devemos reativar `previousApp` (e aguardar o foco assentar).
    /// Só reativa se o `frontmostApplication` atual for o próprio zspeak — se o app alvo
    /// já estiver em foco (ou se o usuário trocou de app intencionalmente), pula `activate()`
    /// e economiza o sleep de 250ms.
    static func shouldActivatePreviousApp(
        frontmostPID: pid_t?,
        previousAppPID: pid_t?,
        selfPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> Bool {
        guard let previousAppPID, previousAppPID != selfPID else { return false }
        return frontmostPID == selfPID
    }

    /// Zera o estado do último paste para impedir que um `replaceLastPaste` posterior
    /// apague texto no app errado ou após entrada manual/arquivo.
    @MainActor static func resetLastPaste() {
        lastPastedCount = 0
        lastPastedAppPID = nil
    }

    /// Salva o app em foco atual (chamar antes de começar gravação).
    /// Não sobrescreve `previousApp` com o próprio zspeak se já houver um app externo salvo,
    /// e zera `lastPastedCount` ao detectar mudança de app em foco.
    @MainActor static func saveFocusedApp() {
        let frontmost = NSWorkspace.shared.frontmostApplication
        let selfPID = ProcessInfo.processInfo.processIdentifier

        if let frontmost, frontmost.processIdentifier == selfPID, let existing = previousApp, !existing.isTerminated {
            logger.debug("App em foco é o próprio zspeak — mantendo previousApp: \(existing.localizedName ?? "?")")
            return
        }

        if let lastPID = lastPastedAppPID, frontmost?.processIdentifier != lastPID {
            resetLastPaste()
        }

        previousApp = frontmost
        logger.debug("App em foco salvo: \(previousApp?.localizedName ?? "nenhum")")
    }

    /// Aguarda a conclusão da restauração pendente (se houver) antes de uma nova
    /// operação de paste — sem isso, o snapshot seguinte fotografaria nossa própria
    /// transcrição em vez do conteúdo original do usuário.
    @MainActor static func awaitPendingClipboardRestore() async {
        if let pending = pendingClipboardRestore {
            await pending.value
            pendingClipboardRestore = nil
        }
    }

    /// Cancela qualquer restauração de clipboard agendada sem aguardar o delay.
    @MainActor static func cancelPendingClipboardRestore() {
        pendingClipboardRestore?.cancel()
        pendingClipboardRestore = nil
    }

    /// Agenda a devolução do snapshot ao clipboard após `clipboardRestoreDelay`.
    /// A restauração só acontece se o `changeCount` não mudou nesse meio tempo —
    /// se o usuário ou outro app copiou algo novo, o conteúdo mais recente vence.
    /// Snapshot vazio não agenda nada: não há o que devolver e a transcrição
    /// permanece no clipboard.
    @MainActor static func scheduleClipboardRestore(
        _ snapshot: ClipboardSnapshot,
        to pasteboard: NSPasteboard,
        ifChangeCountIs expected: Int
    ) {
        guard !snapshot.isEmpty else { return }
        pendingClipboardRestore?.cancel()
        pendingClipboardRestore = Task { @MainActor in
            try? await Task.sleep(nanoseconds: clipboardRestoreDelay)
            guard !Task.isCancelled else { return }
            if snapshot.restore(to: pasteboard, ifChangeCountIs: expected) {
                logger.debug("Clipboard anterior do usuário restaurado após paste")
            } else {
                logger.debug("Restore do clipboard pulado — conteúdo mudou após o paste")
            }
        }
    }

    // MARK: - Validação de Campo Editável via Accessibility

    /// Verifica via Accessibility API se o elemento atualmente focado no app alvo
    /// aceita edição de texto. Retorna `false` quando não há campo editável detectado,
    /// preservando a transcrição no clipboard como fallback seguro.
    @MainActor static func isFocusedElementEditable(in app: NSRunningApplication?) -> Bool {
        if let customChecker = focusedElementEditableChecker {
            return customChecker(app)
        }
        guard AXIsProcessTrusted() else { return false }

        let element: AXUIElement?
        if let app {
            let appElement = AXUIElementCreateApplication(app.processIdentifier)
            element = copyFocusedElement(from: appElement) ?? copyFocusedElement(from: AXUIElementCreateSystemWide())
        } else {
            element = copyFocusedElement(from: AXUIElementCreateSystemWide())
        }

        guard let element else { return false }
        return isAXElementEditable(element)
    }

    private static func copyFocusedElement(from root: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(
            root,
            kAXFocusedUIElementAttribute as CFString,
            &value
        )
        guard error == .success, let value else { return nil }
        guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    private static func isAXElementEditable(_ element: AXUIElement) -> Bool {
        // 1. Checa roles explicitamente editáveis (AppKit, SwiftUI, Chromium, Electron, Terminal)
        if let role = copyStringAttribute(kAXRoleAttribute, from: element) {
            let editableRoles: Set<String> = [
                kAXTextFieldRole,
                kAXTextAreaRole,
                kAXComboBoxRole,
                "AXSearchField",
            ]
            if editableRoles.contains(role) {
                return true
            }
        }

        // 2. Checa subroles de entrada de texto
        if let subrole = copyStringAttribute(kAXSubroleAttribute, from: element) {
            let editableSubroles: Set<String> = [
                kAXSearchFieldSubrole,
                kAXSecureTextFieldSubrole,
            ]
            if editableSubroles.contains(subrole) {
                return true
            }
        }

        // 3. WebKit / Chromium / Electron expõem AXEditable para elementos contenteditable
        var editableValue: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, "AXEditable" as CFString, &editableValue) == .success,
           let flag = editableValue as? Bool, flag {
            return true
        }

        // 4. Checa se kAXSelectedTextAttribute ou kAXValueAttribute é settable
        var isSettable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &isSettable) == .success,
           isSettable.boolValue {
            return true
        }

        isSettable = false
        if AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &isSettable) == .success,
           isSettable.boolValue {
            return true
        }

        return false
    }

    private static func copyStringAttribute(_ attribute: String, from element: AXUIElement) -> String? {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard error == .success else { return nil }
        return value as? String
    }

    // MARK: - Operações de Inserção / Clipboard

    /// Copia texto para o clipboard sem simular Cmd+V e sem restaurar o conteúdo anterior.
    /// Zera `lastPastedCount` porque nada foi inserido via paste automático.
    @MainActor func copyOnly(_ text: String) {
        Self.cancelPendingClipboardRestore()
        Self.resetLastPaste()
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        logger.debug("Texto copiado (copyOnly) para o clipboard (\(text.count) chars)")
    }

    /// Copia texto para o clipboard sem restaurar o conteúdo anterior.
    /// Usado como fallback quando a colagem automática não está disponível.
    @MainActor func copyToClipboard(_ text: String) {
        Self.cancelPendingClipboardRestore()
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        logger.debug("Texto copiado para o clipboard (\(text.count) chars)")
    }

    /// Insere texto no app em foco.
    /// Retorna true se conseguiu inserir (ou copiou quando `pasteMode == "clipboard"`),
    /// false se falhou (sem permissão de Acessibilidade ou erro).
    @discardableResult
    @MainActor func insert(_ text: String) async -> Bool {
        // Respeita a preferência "Apenas copiar para o clipboard" configurada em Geral
        if Self.isClipboardOnlyMode(userDefaults: userDefaults) {
            copyOnly(text)
            return true
        }

        // Verifica permissão de Acessibilidade antes de tudo
        guard AXIsProcessTrusted() else {
            logger.error("Sem permissão de Acessibilidade — não é possível simular paste")
            Self.resetLastPaste()
            return false
        }

        // Aguarda restauração pendente de um paste anterior para fotografar o
        // conteúdo real do usuário, não um estado intermediário nosso.
        await Self.awaitPendingClipboardRestore()

        let pasteboard = NSPasteboard.general
        let keepInClipboard = Self.shouldKeepTranscriptionInClipboard(userDefaults: userDefaults)

        // Fotografa o conteúdo do usuário antes de sobrescrever (somente se pudermos restaurar)
        let snapshot = keepInClipboard ? .empty : ClipboardSnapshot.capture(from: pasteboard)

        // Coloca texto transcrito no clipboard (permanece lá para fallback manual)
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        let transcriptChangeCount = pasteboard.changeCount
        logger.debug("Texto colocado no clipboard (\(text.count) chars)")

        // Decide app alvo sem roubar foco nem adicionar 250ms desnecessários
        guard let resolution = await resolveTargetAppForPaste(activationDelayNanoseconds: 250_000_000) else {
            Self.resetLastPaste()
            return false
        }

        let isEditable = Self.isFocusedElementEditable(in: resolution.targetApp)
        let pasteOk = Self.simulatePaste()

        if pasteOk {
            logger.debug("Paste simulado com sucesso (editável=\(isEditable), manterClipboard=\(keepInClipboard))")
            if Self.shouldRestoreClipboard(
                isFocusedElementEditable: isEditable,
                keepTranscriptionInClipboard: keepInClipboard
            ) {
                Self.scheduleClipboardRestore(snapshot, to: pasteboard, ifChangeCountIs: transcriptChangeCount)
            } else {
                logger.debug("Transcrição mantida no clipboard (campo não editável ou preferência ativa)")
            }
        } else {
            logger.error("Falha ao simular paste — CGEvent retornou nil. Texto permanece no clipboard.")
        }

        // Só arma o contador quando o paste disparou num campo editável confirmado.
        if pasteOk && isEditable {
            Self.lastPastedCount = text.count
            Self.lastPastedAppPID = resolution.targetApp?.processIdentifier
        } else {
            Self.resetLastPaste()
        }

        return pasteOk
    }

    /// Substitui o último texto colado enviando Backspace N vezes + novo Cmd+V.
    ///
    /// Por que Backspace e não Cmd+Z: Cmd+Z agrupa operações no undo history de muitos
    /// apps (ex: apps baseados em AppKit, editores web), e desfaz não só o paste original
    /// mas também edições que o usuário fez antes. Backspace N vezes deleta exatamente
    /// os N chars colados previamente sem tocar no histórico de undo.
    @discardableResult
    @MainActor func replaceLastPaste(_ newText: String) async -> Bool {
        if Self.isClipboardOnlyMode(userDefaults: userDefaults) {
            copyOnly(newText)
            return true
        }

        guard AXIsProcessTrusted() else {
            logger.error("Sem permissão de Acessibilidade — não é possível substituir paste")
            return false
        }

        let charsToDelete = Self.lastPastedCount
        guard charsToDelete > 0 else {
            logger.warning("replaceLastPaste: lastPastedCount = 0, nada para substituir — apenas cola novo texto")
            return await insert(newText)
        }

        // Aguarda restauração pendente do paste original antes de fotografar,
        // para capturar o conteúdo do usuário e não a transcrição bruta.
        await Self.awaitPendingClipboardRestore()

        let pasteboard = NSPasteboard.general
        let keepInClipboard = Self.shouldKeepTranscriptionInClipboard(userDefaults: userDefaults)
        let snapshot = keepInClipboard ? .empty : ClipboardSnapshot.capture(from: pasteboard)

        guard let resolution = await resolveTargetAppForPaste(activationDelayNanoseconds: 200_000_000) else {
            pasteboard.clearContents()
            pasteboard.setString(newText, forType: .string)
            Self.resetLastPaste()
            return false
        }

        // Proteção contra troca de app: se o app alvo atual não é o mesmo onde o último
        // paste aconteceu, nunca envia N backspaces no app errado — faz fallback para insert.
        if let lastPID = Self.lastPastedAppPID,
           let targetPID = resolution.targetApp?.processIdentifier,
           lastPID != targetPID {
            logger.warning("replaceLastPaste: foco mudou de app — abortando backspaces e inserindo texto novo")
            Self.resetLastPaste()
            return await insert(newText)
        }

        // Valida via AX se há campo editável antes de enviar backspaces destrutivos
        let isEditable = Self.isFocusedElementEditable(in: resolution.targetApp)
        guard isEditable else {
            logger.warning("replaceLastPaste: elemento focado não é editável — mantendo texto corrigido no clipboard")
            pasteboard.clearContents()
            pasteboard.setString(newText, forType: .string)
            Self.resetLastPaste()
            return false
        }

        // Envia N Backspaces com flags limpas e throttle leve para não congestionar o app alvo
        guard await Self.simulateBackspaces(count: charsToDelete) else {
            logger.error("replaceLastPaste: simulateBackspaces falhou. Texto corrigido será colocado no clipboard.")
            pasteboard.clearContents()
            pasteboard.setString(newText, forType: .string)
            Self.resetLastPaste()
            return false
        }
        logger.debug("Enviados \(charsToDelete) backspaces para substituir paste anterior")

        // Delay proporcional curto para o app processar os backspaces antes do Cmd+V
        let settleMs = min(150, max(50, charsToDelete))
        try? await Task.sleep(nanoseconds: UInt64(settleMs) * 1_000_000)

        // Coloca texto corrigido no clipboard
        pasteboard.clearContents()
        pasteboard.setString(newText, forType: .string)
        let correctedChangeCount = pasteboard.changeCount

        // Delay curto para clipboard propagar
        try? await Task.sleep(nanoseconds: 50_000_000)
        let pasteOk = Self.simulatePaste()
        if pasteOk {
            if Self.shouldRestoreClipboard(
                isFocusedElementEditable: isEditable,
                keepTranscriptionInClipboard: keepInClipboard
            ) {
                Self.scheduleClipboardRestore(snapshot, to: pasteboard, ifChangeCountIs: correctedChangeCount)
            }
        } else {
            logger.error("replaceLastPaste: simulatePaste falhou. Texto permanece no clipboard.")
        }

        if pasteOk {
            Self.lastPastedCount = newText.count
            Self.lastPastedAppPID = resolution.targetApp?.processIdentifier
        } else {
            Self.resetLastPaste()
        }

        return pasteOk
    }

    // MARK: - Resolução de Foco (sem roubar foco nem dormir à toa)

    private struct TargetAppResolution {
        let targetApp: NSRunningApplication?
        let didActivate: Bool
    }

    @MainActor
    private func resolveTargetAppForPaste(activationDelayNanoseconds: UInt64) async -> TargetAppResolution? {
        let currentFrontmost = NSWorkspace.shared.frontmostApplication
        let selfPID = ProcessInfo.processInfo.processIdentifier

        if Self.shouldActivatePreviousApp(
            frontmostPID: currentFrontmost?.processIdentifier,
            previousAppPID: Self.previousApp?.processIdentifier,
            selfPID: selfPID
        ) {
            guard let prev = Self.previousApp, !prev.isTerminated else {
                logger.warning("App anterior (\(Self.previousApp?.localizedName ?? "?")) já foi encerrado — texto disponível no clipboard")
                return nil
            }
            prev.activate()
            logger.debug("App reativado: \(prev.localizedName ?? "?")")
            try? await Task.sleep(nanoseconds: activationDelayNanoseconds)
            return TargetAppResolution(targetApp: prev, didActivate: true)
        }

        // O frontmost atual já é um app externo (ou o previousApp já estava em foco, ou o
        // usuário mudou de app intencionalmente): pula activate() e o sleep de 250ms.
        if let currentFrontmost, currentFrontmost.processIdentifier != selfPID {
            Self.previousApp = currentFrontmost
            return TargetAppResolution(targetApp: currentFrontmost, didActivate: false)
        }

        // Frontmost é o próprio zspeak e não há app externo anterior válido
        if let prev = Self.previousApp, prev.isTerminated {
            logger.warning("App anterior já foi encerrado — texto disponível no clipboard")
            return nil
        }

        return TargetAppResolution(targetApp: currentFrontmost, didActivate: false)
    }

    // MARK: - Síntese de Eventos CGEvent (privateState + flags explícitas)

    /// Envia N eventos de Backspace (keycode 51) em sequência via CGEvent usando
    /// `privateState` e flags explicitamente vazias (`[]`) para impedir que teclas
    /// modificadoras seguradas pelo usuário (⌘/⌥) transformem Backspace em ⌘⌫/⌥⌫.
    private static func simulateBackspaces(count: Int) async -> Bool {
        guard count > 0 else { return true }
        let source = CGEventSource(stateID: .privateState)
        for index in 0..<count {
            if Task.isCancelled { return false }
            guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 51, keyDown: true),
                  let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 51, keyDown: false) else {
                logger.error("simulateBackspaces: CGEvent retornou nil")
                return false
            }
            keyDown.flags = []
            keyUp.flags = []
            keyDown.post(tap: .cgAnnotatedSessionEventTap)
            keyUp.post(tap: .cgAnnotatedSessionEventTap)

            // Throttle leve a cada 4 backspaces (~2ms) para evitar perda de eventos em Electron/browsers
            if (index + 1) % 4 == 0 && (index + 1) < count {
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
        }
        return true
    }

    /// Simula pressionamento de Cmd+V via CGEvent usando `privateState` e flags
    /// `.maskCommand` explícitas tanto no `keyDown` quanto no `keyUp`.
    /// Retorna false se CGEvent não pôde ser criado (sem permissão).
    private static func simulatePaste() -> Bool {
        let source = CGEventSource(stateID: .privateState)

        // V key = keycode 9
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false) else {
            logger.error("CGEvent retornou nil — permissão de Acessibilidade pode estar ausente")
            return false
        }

        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand

        keyDown.post(tap: .cgAnnotatedSessionEventTap)
        keyUp.post(tap: .cgAnnotatedSessionEventTap)
        return true
    }
}
