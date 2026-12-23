import AppKit
import ApplicationServices
import CoreGraphics
import os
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

    @MainActor static var lastPastedCount: Int = 0
    @MainActor static var lastPastedAppPID: pid_t?

    /// A posição do editor usa unidades UTF-16, inclusive para emojis e acentos.
    private struct PasteAnchor {
        let id = UUID()
        let element: AXUIElement
        let pid: pid_t
        let location: Int
        let text: String
    }
    private struct SendableAXElement: @unchecked Sendable {
        let value: AXUIElement
    }

    private struct SendableRecordingTarget: Sendable {
        let element: SendableAXElement
        let pid: pid_t
        let location: Int
    }

    typealias RecordingTargetResolver = @Sendable (pid_t) -> (element: AXUIElement, location: Int)?

    private static let recordingTargetResolverLock = OSAllocatedUnfairLock<RecordingTargetResolver?>(initialState: nil)

    nonisolated static func setRecordingTargetResolverForTests(_ resolver: RecordingTargetResolver?) {
        recordingTargetResolverLock.withLock { $0 = resolver }
    }

    private nonisolated static func currentRecordingTargetResolver() -> RecordingTargetResolver? {
        recordingTargetResolverLock.withLock { $0 }
    }

    @MainActor private static var pasteAnchor: PasteAnchor?
    @MainActor private static var recordingTarget: PasteAnchor?
    @MainActor private static var recordingAppPID: pid_t?
    @MainActor private static var recordingTargetGeneration: UInt64 = 0
    @MainActor private static var recordingTargetCaptureTask: Task<Void, Never>?
    @MainActor private static var deferredTarget: PasteAnchor?
    private final class PasteStatus {
        @MainActor var clipboardChanged = false
    }
    private let pasteStatus = PasteStatus()
    @MainActor var clipboardChangedDuringPaste: Bool { pasteStatus.clipboardChanged }

    /// Uma primeira inserção adiada só vale para o cursor que iniciou o ditado.
    @MainActor static func deferInitialPaste() {
        let pendingTarget = recordingTarget
        recordingTargetCaptureTask?.cancel()
        recordingTargetCaptureTask = nil
        recordingTargetGeneration &+= 1
        recordingTarget = nil
        recordingAppPID = nil
        resetLastPaste()
        deferredTarget = pendingTarget
    }

    static func canDeliverDeferred(sameField: Bool, start: Int, selection: CFRange) -> Bool {
        sameField && start >= 0 && selection.location == start && selection.length == 0
    }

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
        pasteAnchor = nil
        deferredTarget = nil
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

    /// Atalhos auxiliares podem mudar previousApp, mas não o destino deste ditado.
    /// As consultas AX IPC rodam fora da `@MainActor` para não atrasar o início da gravação.
    @MainActor static func captureRecordingTarget(targetPIDOverride: pid_t? = nil) {
        if targetPIDOverride == nil {
            saveFocusedApp()
        }
        recordingTargetCaptureTask?.cancel()
        recordingTargetCaptureTask = nil
        recordingTargetGeneration &+= 1
        let generation = recordingTargetGeneration
        recordingTarget = nil
        recordingAppPID = targetPIDOverride ?? previousApp?.processIdentifier

        guard let pid = recordingAppPID, pid != ProcessInfo.processInfo.processIdentifier else { return }
        let customResolver = currentRecordingTargetResolver()
        guard customResolver != nil || AXIsProcessTrusted() else { return }

        recordingTargetCaptureTask = Task.detached(priority: .userInitiated) {
            let resolved: SendableRecordingTarget?
            if let customResolver {
                resolved = customResolver(pid).map {
                    SendableRecordingTarget(element: SendableAXElement(value: $0.element), pid: pid, location: $0.location)
                }
            } else if let field = Self.focusedEditor(pid: pid),
                      let selection = Self.selectedRange(in: field),
                      selection.length == 0,
                      selection.location >= 0 {
                resolved = SendableRecordingTarget(
                    element: SendableAXElement(value: field),
                    pid: pid,
                    location: selection.location
                )
            } else {
                resolved = nil
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard !Task.isCancelled,
                      Self.recordingTargetGeneration == generation,
                      Self.recordingAppPID == pid else { return }
                Self.recordingTargetCaptureTask = nil
                if let resolved {
                    Self.recordingTarget = PasteAnchor(
                        element: resolved.element.value,
                        pid: resolved.pid,
                        location: resolved.location,
                        text: ""
                    )
                }
            }
        }
    }

    /// Aguarda a captura assíncrona do cursor inicial antes de ler `recordingTarget` em `insert(_:)`.
    @MainActor static func awaitPendingRecordingTargetCapture() async {
        while let pending = recordingTargetCaptureTask {
            await pending.value
            if recordingTargetCaptureTask == pending {
                recordingTargetCaptureTask = nil
            }
        }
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

    /// Timeout das chamadas AX IPC para evitar travar a `@MainActor` em apps congelados.
    static let axMessagingTimeout: Float = 0.15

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
            AXUIElementSetMessagingTimeout(appElement, axMessagingTimeout)
            let systemElement = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(systemElement, axMessagingTimeout)
            element = copyFocusedElement(from: appElement) ?? copyFocusedElement(from: systemElement)
        } else {
            let systemElement = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(systemElement, axMessagingTimeout)
            element = copyFocusedElement(from: systemElement)
        }

        guard let element else { return false }
        AXUIElementSetMessagingTimeout(element, axMessagingTimeout)
        return isAXElementEditable(element)
    }

    private static func copyFocusedElement(from root: AXUIElement) -> AXUIElement? {
        AXUIElementSetMessagingTimeout(root, axMessagingTimeout)
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(
            root,
            kAXFocusedUIElementAttribute as CFString,
            &value
        )
        guard error == .success, let value else { return nil }
        guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let element = unsafeDowncast(value, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(element, axMessagingTimeout)
        return element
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
        pasteStatus.clipboardChanged = false
        await Self.awaitPendingRecordingTargetCapture()
        let originalTarget = Self.recordingTarget
        let originalApp = Self.recordingAppPID
        Self.recordingTarget = nil
        Self.recordingAppPID = nil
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

        guard !Task.isCancelled else { return false }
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
        let anchor = resolution.targetApp.flatMap { app -> PasteAnchor? in
            guard isEditable, let editor = Self.focusedEditor(pid: app.processIdentifier),
                  let selection = Self.selectedRange(in: editor), selection.location >= 0 else { return nil }
            return PasteAnchor(element: editor, pid: app.processIdentifier, location: selection.location, text: text)
        }
        pasteStatus.clipboardChanged = pasteboard.changeCount != transcriptChangeCount
        guard !Task.isCancelled, !clipboardChangedDuringPaste,
              let target = resolution.targetApp, target.isActive,
              originalApp == nil || originalApp == target.processIdentifier else {
            Self.resetLastPaste()
            return false
        }
        if let originalTarget {
            guard let anchor, originalTarget.pid == anchor.pid, CFEqual(originalTarget.element, anchor.element),
                  let range = Self.selectedRange(in: anchor.element),
                  Self.canDeliverDeferred(sameField: true, start: originalTarget.location, selection: range) else {
                Self.resetLastPaste()
                return false
            }
        }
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
            Self.pasteAnchor = anchor
            Self.lastPastedCount = text.count
            Self.lastPastedAppPID = resolution.targetApp?.processIdentifier
        } else {
            Self.resetLastPaste()
        }

        return pasteOk
    }

    private static func focusedEditor(pid: pid_t) -> AXUIElement? {
        let root = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(root, axMessagingTimeout)
        guard let element = copyFocusedElement(from: root) else { return nil }
        AXUIElementSetMessagingTimeout(element, axMessagingTimeout)
        var actual: pid_t = 0
        guard AXUIElementGetPid(element, &actual) == .success, actual == pid else { return nil }
        return element
    }

    private static func selectedRange(in element: AXUIElement) -> CFRange? {
        var value: CFTypeRef?
        var range = CFRange()
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(unsafeDowncast(value, to: AXValue.self), .cfRange, &range) else { return nil }
        return range
    }

    static func canCorrectPaste(sameField: Bool, start: Int, original: String,
                                caret: CFRange, current: String?) -> Bool {
        guard sameField, start >= 0, !original.isEmpty, caret.length == 0,
              caret.location >= start, caret.location - start == original.utf16.count,
              let current else { return false }
        return current.utf16.elementsEqual(original.utf16)
    }

    /// Corrige só o intervalo ainda verificável. O chamador copia o texto se o editor não permitir.
    @discardableResult
    @MainActor func replaceLastPaste(_ newText: String) async -> Bool {
        pasteStatus.clipboardChanged = false
        if Self.isClipboardOnlyMode(userDefaults: userDefaults) {
            copyOnly(newText)
            return true
        }
        if let first = Self.deferredTarget {
            let changeCount = NSPasteboard.general.changeCount
            var delivered = false
            defer {
                if Self.deferredTarget?.id == first.id { Self.deferredTarget = nil }
                if !delivered { pasteStatus.clipboardChanged = NSPasteboard.general.changeCount != changeCount }
            }
            guard AXIsProcessTrusted(), !newText.isEmpty, !Task.isCancelled,
                  let target = await resolveTargetAppForPaste(activationDelayNanoseconds: 250_000_000),
                  target.targetApp?.processIdentifier == first.pid, target.targetApp?.isActive == true,
                  !Task.isCancelled, Self.deferredTarget?.id == first.id else { return false }
            pasteStatus.clipboardChanged = NSPasteboard.general.changeCount != changeCount
            guard let editor = Self.focusedEditor(pid: first.pid),
                  let caret = Self.selectedRange(in: editor),
                  Self.canDeliverDeferred(sameField: CFEqual(editor, first.element), start: first.location, selection: caret),
                  AXUIElementSetAttributeValue(editor, kAXSelectedTextAttribute as CFString, newText as CFString) == .success
            else { return false }
            delivered = true
            Self.pasteAnchor = PasteAnchor(element: editor, pid: first.pid, location: first.location, text: newText)
            Self.lastPastedCount = newText.count
            Self.lastPastedAppPID = first.pid
            if !clipboardChangedDuringPaste && Self.shouldKeepTranscriptionInClipboard(userDefaults: userDefaults) {
                copyToClipboard(newText)
            }
            return true
        }
        guard let anchor = Self.pasteAnchor else { Self.resetLastPaste(); return false }
        let changeCount = NSPasteboard.general.changeCount
        var replaced = false
        defer {
            if !replaced {
                pasteStatus.clipboardChanged = NSPasteboard.general.changeCount != changeCount
                if Self.pasteAnchor?.id == anchor.id { Self.resetLastPaste() }
            }
        }
        guard !newText.isEmpty, AXIsProcessTrusted(), !Task.isCancelled,
              let target = await resolveTargetAppForPaste(activationDelayNanoseconds: 250_000_000),
              target.targetApp?.processIdentifier == anchor.pid, target.targetApp?.isActive == true,
              !Task.isCancelled, Self.pasteAnchor?.id == anchor.id,
              let editor = Self.focusedEditor(pid: anchor.pid), CFEqual(editor, anchor.element),
              let caret = Self.selectedRange(in: editor) else { return false }

        var interval = CFRange(location: anchor.location, length: anchor.text.utf16.count)
        var actual: CFTypeRef?
        var writable = DarwinBoolean(false)
        guard let range = AXValueCreate(.cfRange, &interval),
              AXUIElementCopyParameterizedAttributeValue(editor, kAXStringForRangeParameterizedAttribute as CFString,
                                                        range, &actual) == .success,
              Self.canCorrectPaste(sameField: CFEqual(editor, anchor.element), start: anchor.location,
                                   original: anchor.text, caret: caret, current: actual as? String),
              AXUIElementIsAttributeSettable(editor, kAXSelectedTextAttribute as CFString, &writable) == .success,
              writable.boolValue, !Task.isCancelled,
              AXUIElementSetAttributeValue(editor, kAXSelectedTextRangeAttribute as CFString, range) == .success
        else { return false }

        // Não envie teclas globais. Se o foco mudar, preserve também a seleção do novo campo.
        guard let focused = Self.focusedEditor(pid: anchor.pid), CFEqual(editor, focused),
              let selected = Self.selectedRange(in: editor),
              selected.location == interval.location, selected.length == interval.length else { return false }
        guard let text = Self.copyStringAttribute(kAXSelectedTextAttribute, from: editor),
              text.utf16.elementsEqual(anchor.text.utf16), !Task.isCancelled,
              AXUIElementSetAttributeValue(editor, kAXSelectedTextAttribute as CFString, newText as CFString) == .success
        else {
            var originalCaret = caret
            if let old = AXValueCreate(.cfRange, &originalCaret) {
                AXUIElementSetAttributeValue(editor, kAXSelectedTextRangeAttribute as CFString, old)
            }
            return false
        }
        Self.pasteAnchor = PasteAnchor(element: editor, pid: anchor.pid, location: anchor.location, text: newText)
        Self.lastPastedCount = newText.count
        Self.lastPastedAppPID = anchor.pid
        if NSPasteboard.general.changeCount == changeCount && Self.shouldKeepTranscriptionInClipboard(userDefaults: userDefaults) { copyToClipboard(newText) }
        replaced = true
        return true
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
