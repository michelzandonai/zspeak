import AppKit
import Foundation
import os.log

private let selectionTranslationLogger = Logger(subsystem: "com.zspeak", category: "SelectionTranslation")

enum SelectionTranslationPresentation: Sendable, Equatable {
    case fullTranslation
    case compactLookup
}

@MainActor
@Observable
final class SelectionTranslationCoordinator {
    private static let ambientLookupEnabledDefaultsKey = "selectionAmbientLookupEnabled"

    var isVisible: Bool = false
    var isTranslating: Bool = false
    var sourceText: String = ""
    var translatedText: String?
    var anchorRect: NSRect?
    var presentation: SelectionTranslationPresentation = .fullTranslation
    var errorMessage: String? {
        didSet {
            // Não propaga limpeza (`nil`) para não apagar erros não relacionados do AppState.
            guard errorMessage != oldValue, let errorMessage else { return }
            onErrorMessageChange?(errorMessage)
        }
    }
    var selectedLookupTerm: String?
    var lookupTranslation: String?
    var isLookingUpTerm: Bool = false
    var lookupErrorMessage: String?
    var isAmbientLookupEnabled: Bool {
        didSet {
            guard oldValue != isAmbientLookupEnabled else { return }
            UserDefaults.standard.set(isAmbientLookupEnabled, forKey: Self.ambientLookupEnabledDefaultsKey)
            handleAmbientLookupModeChange()
        }
    }

    var onErrorMessageChange: (@MainActor (String?) -> Void)?

    private let llmManager: any LLMCorrecting
    private let selectionReader: any SelectedTextReading
    private let eventTapInstaller: (() -> Bool)?
    /// Identifica a tradução em voo. Todo write de estado pós-await confere
    /// este ID: parciais atrasadas de uma tradução cancelada/dispensada (o hop
    /// `Task { @MainActor }` não herda o cancelamento da task de origem) não
    /// podem sobrescrever o estado da tradução atual nem de overlay fechado.
    private var translationRunID: UUID?
    private var translationTask: Task<Void, Never>?
    private var lookupTask: Task<Void, Never>?
    @ObservationIgnored
    nonisolated(unsafe) private var ambientLookupTask: Task<Void, Never>?
    @ObservationIgnored
    nonisolated(unsafe) private var ambientPollingTask: Task<Void, Never>?
    @ObservationIgnored
    nonisolated(unsafe) private var ambientDismissTask: Task<Void, Never>?
    @ObservationIgnored
    nonisolated(unsafe) private var ambientEventTap: CFMachPort?
    @ObservationIgnored
    nonisolated(unsafe) private var ambientRunLoopSource: CFRunLoopSource?
    private(set) var isAmbientEventTapActive: Bool = false
    var isAmbientSelectionPollingActive: Bool { ambientPollingTask != nil }
    private var lookupCache: [String: String] = [:]
    private var activeLookupCacheKey: String?
    private var lastAmbientSelectionKey: String?

    /// Só usa polling de 350ms quando o tap global de mouse não está ativo.
    static func shouldPollAmbientSelection(isEnabled: Bool, isEventTapActive: Bool) -> Bool {
        isEnabled && !isEventTapActive
    }

    /// Reabilita o tap global sempre que o sistema o desativa por timeout ou entrada do usuário.
    nonisolated static func shouldReenableEventTap(for type: CGEventType) -> Bool {
        type == .tapDisabledByTimeout || type == .tapDisabledByUserInput
    }

    /// Remove source do RunLoop principal, desabilita e invalida o `CFMachPort`.
    nonisolated static func tearDownEventTap(tap: CFMachPort?, source: CFRunLoopSource?) {
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
    }

    init(
        llmManager: any LLMCorrecting,
        selectionReader: any SelectedTextReading,
        ambientLookupEnabled: Bool? = nil,
        eventTapInstaller: (() -> Bool)? = nil
    ) {
        self.llmManager = llmManager
        self.selectionReader = selectionReader
        self.eventTapInstaller = eventTapInstaller
        self.isAmbientLookupEnabled = ambientLookupEnabled
            ?? UserDefaults.standard.bool(forKey: Self.ambientLookupEnabledDefaultsKey)

        if isAmbientLookupEnabled {
            updateAmbientSelectionMonitoring()
            Task {
                await llmManager.setKeepAlive(true)
            }
        }
    }

    deinit {
        ambientPollingTask?.cancel()
        ambientLookupTask?.cancel()
        ambientDismissTask?.cancel()
        Self.tearDownEventTap(tap: ambientEventTap, source: ambientRunLoopSource)
    }

    func translateSelection(targetLanguage: String = "português brasileiro") {
        translationTask?.cancel()
        TextInserter.saveFocusedApp()

        let runID = UUID()
        translationRunID = runID

        isVisible = true
        isTranslating = true
        presentation = .fullTranslation
        sourceText = ""
        translatedText = nil
        anchorRect = NSRect(origin: NSEvent.mouseLocation, size: .zero)
        errorMessage = nil
        resetLookupState(clearCache: true)

        translationTask = Task { [weak self, llmManager, selectionReader] in
            await llmManager.setKeepAlive(true)

            do {
                let selection = try await selectionReader.readSelectedText()
                let tokenLimit: Int
                do {
                    guard let self, !Task.isCancelled, self.translationRunID == runID else { return }

                    self.sourceText = selection.text
                    self.anchorRect = selection.bounds ?? self.anchorRect

                    if let term = Self.compactLookupTerm(from: selection.text) {
                        self.startCompactLookup(
                            term: term,
                            selectedText: selection.text,
                            anchor: selection.bounds,
                            targetLanguage: targetLanguage,
                            immediate: true
                        )
                        self.isTranslating = false
                        self.translationTask = nil
                        return
                    }

                    tokenLimit = self.maxTokens(for: selection.text)
                }

                let translated = try await llmManager.translate(
                    text: selection.text,
                    targetLanguage: targetLanguage,
                    maxTokens: tokenLimit,
                    onPartial: { [weak self] partial in
                        Task { @MainActor in
                            // Confere o runID, não Task.isCancelled: este hop é uma
                            // task NOVA que nunca está cancelada, mesmo quando a
                            // tradução de origem já foi cancelada/finalizada.
                            guard let self, self.translationRunID == runID else { return }
                            self.translatedText = partial
                        }
                    }
                )

                guard let self, !Task.isCancelled, self.translationRunID == runID else { return }

                let trimmed = translated.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    self.translatedText = nil
                    self.errorMessage = "Tradução vazia."
                } else {
                    self.translatedText = trimmed
                    selectionTranslationLogger.info("Seleção traduzida: \(selection.text.count) -> \(trimmed.count) chars")
                }
            } catch is CancellationError {
                selectionTranslationLogger.debug("Tradução de seleção cancelada")
            } catch {
                guard let self, !Task.isCancelled, self.translationRunID == runID else { return }
                self.translatedText = nil
                self.errorMessage = error.localizedDescription
                selectionTranslationLogger.error("Tradução de seleção falhou: \(error.localizedDescription)")
            }

            // Encerra o run SINCRONAMENTE junto com o resultado final: qualquer
            // parcial ainda na fila do MainActor falha no guard de runID e não
            // sobrescreve a tradução completa. Só mexe no estado se este run
            // ainda é o corrente (um translateSelection novo pode ter assumido).
            if let self, self.translationRunID == runID {
                self.isTranslating = false
                self.translationTask = nil
                self.translationRunID = nil
            }
        }
    }

    func setAmbientLookupEnabled(_ enabled: Bool) {
        isAmbientLookupEnabled = enabled
    }

    func toggleAmbientLookupEnabled() {
        isAmbientLookupEnabled.toggle()
    }

    func refreshAmbientLookupEventTap() {
        guard isAmbientLookupEnabled else { return }
        updateAmbientSelectionMonitoring()
    }

    func lookupWord(
        _ rawWord: String,
        targetLanguage: String = "português brasileiro",
        immediate: Bool = false
    ) {
        let term = Self.lookupTerm(from: rawWord)
        guard !term.isEmpty,
              term.rangeOfCharacter(from: .letters) != nil
        else { return }

        startTermLookup(
            term: term,
            context: sourceText,
            targetLanguage: targetLanguage,
            immediate: immediate
        )
    }

    private func startCompactLookup(
        term: String,
        selectedText: String,
        anchor: NSRect?,
        targetLanguage: String,
        immediate: Bool
    ) {
        ambientDismissTask?.cancel()
        ambientDismissTask = nil
        translationTask?.cancel()
        translationTask = nil
        // Fecha o run: writes atrasados da tradução cancelada são descartados.
        translationRunID = nil
        presentation = .compactLookup
        isVisible = true
        isTranslating = false
        sourceText = selectedText
        translatedText = nil
        anchorRect = anchor ?? NSRect(origin: NSEvent.mouseLocation, size: .zero)
        errorMessage = nil

        startTermLookup(
            term: term,
            context: selectedText,
            targetLanguage: targetLanguage,
            immediate: immediate
        )
    }

    private func startTermLookup(
        term: String,
        context: String?,
        targetLanguage: String,
        immediate: Bool
    ) {
        let cacheKey = Self.lookupCacheKey(for: term)
        if activeLookupCacheKey == cacheKey,
           (isLookingUpTerm || lookupTranslation != nil || lookupErrorMessage != nil) {
            return
        }

        lookupTask?.cancel()
        selectedLookupTerm = term
        activeLookupCacheKey = cacheKey
        lookupErrorMessage = nil

        if let cached = lookupCache[cacheKey] {
            lookupTranslation = cached
            isLookingUpTerm = false
            return
        }

        lookupTranslation = nil
        isLookingUpTerm = true

        lookupTask = Task { [weak self] in
            guard let self else { return }

            do {
                if !immediate {
                    try await Task.sleep(for: .milliseconds(240))
                }

                let translated = try await llmManager.translateTerm(
                    term: term,
                    context: context,
                    targetLanguage: targetLanguage,
                    maxTokens: 64,
                    onPartial: { [weak self] partial in
                        Task { @MainActor in
                            // isLookingUpTerm fecha a janela de parciais: o tail
                            // do lookup zera a flag no MESMO bloco síncrono do
                            // resultado final, então um parcial atrasado na fila
                            // não sobrescreve a tradução completa.
                            guard let self,
                                  self.activeLookupCacheKey == cacheKey,
                                  self.isLookingUpTerm,
                                  !partial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            else { return }
                            self.lookupTranslation = partial
                        }
                    }
                )

                guard !Task.isCancelled, activeLookupCacheKey == cacheKey else { return }

                let trimmed = translated.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    lookupTranslation = nil
                    lookupErrorMessage = "Sem tradução."
                } else {
                    lookupCache[cacheKey] = trimmed
                    lookupTranslation = trimmed
                    lookupErrorMessage = nil
                    selectionTranslationLogger.debug("Termo traduzido no overlay: \(term, privacy: .public)")
                }
            } catch is CancellationError {
                selectionTranslationLogger.debug("Lookup de termo cancelado")
            } catch {
                guard !Task.isCancelled, activeLookupCacheKey == cacheKey else { return }
                lookupTranslation = nil
                lookupErrorMessage = error.localizedDescription
                selectionTranslationLogger.error("Lookup de termo falhou: \(error.localizedDescription)")
            }

            if !Task.isCancelled, activeLookupCacheKey == cacheKey {
                isLookingUpTerm = false
                lookupTask = nil
            }
        }
    }

    @discardableResult
    func dismiss(releaseKeepAlive: Bool? = nil) -> Bool {
        let wasVisible = isVisible
        translationTask?.cancel()
        translationTask = nil
        // Fecha o run: parciais ainda na fila do MainActor não reaparecem
        // num overlay já dispensado (nem vazam para a próxima tradução).
        translationRunID = nil
        lookupTask?.cancel()
        lookupTask = nil
        ambientLookupTask?.cancel()
        ambientLookupTask = nil
        ambientDismissTask?.cancel()
        ambientDismissTask = nil
        isVisible = false
        isTranslating = false
        presentation = .fullTranslation
        sourceText = ""
        translatedText = nil
        anchorRect = nil
        errorMessage = nil
        resetLookupState(clearCache: true)

        let shouldReleaseKeepAlive = releaseKeepAlive ?? !isAmbientLookupEnabled
        if shouldReleaseKeepAlive {
            Task {
                await llmManager.setKeepAlive(false)
            }
        }
        return wasVisible
    }

    private func handleAmbientLookupModeChange() {
        if isAmbientLookupEnabled {
            updateAmbientSelectionMonitoring()
            Task {
                await llmManager.setKeepAlive(true)
            }
        } else {
            removeAmbientLookupEventTap()
            ambientLookupTask?.cancel()
            ambientLookupTask = nil
            stopAmbientSelectionPolling()
            lastAmbientSelectionKey = nil
            if presentation == .compactLookup {
                dismiss(releaseKeepAlive: false)
            }
            Task {
                await llmManager.setKeepAlive(false)
            }
        }
    }

    private func updateAmbientSelectionMonitoring() {
        createAmbientLookupEventTap()
        if Self.shouldPollAmbientSelection(isEnabled: isAmbientLookupEnabled, isEventTapActive: isAmbientEventTapActive) {
            startAmbientSelectionPolling()
        } else {
            stopAmbientSelectionPolling()
            // Faz uma leitura inicial única quando o tap assume o monitoramento.
            ambientLookupTask?.cancel()
            ambientLookupTask = Task { [weak self] in
                guard let self, !Task.isCancelled else { return }
                await self.readAmbientSelection(allowClipboardFallback: false)
            }
        }
    }

    private func createAmbientLookupEventTap() {
        removeAmbientLookupEventTap()

        if let eventTapInstaller {
            isAmbientEventTapActive = eventTapInstaller()
            return
        }

        guard AXIsProcessTrusted() else {
            isAmbientEventTapActive = false
            selectionTranslationLogger.debug("Modo Tradução ativo, mas Accessibility ainda não foi concedida")
            return
        }

        let eventMask = 1 << CGEventType.leftMouseUp.rawValue
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .tailAppendEventTap,
            options: .listenOnly,
            eventsOfInterest: CGEventMask(eventMask),
            callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
                guard let refcon else {
                    return Unmanaged.passUnretained(event)
                }

                let coordinator = Unmanaged<SelectionTranslationCoordinator>
                    .fromOpaque(refcon)
                    .takeUnretainedValue()

                if SelectionTranslationCoordinator.shouldReenableEventTap(for: type) {
                    if let eventTap = coordinator.ambientEventTap {
                        CGEvent.tapEnable(tap: eventTap, enable: true)
                    }
                    return Unmanaged.passUnretained(event)
                }

                guard type == .leftMouseUp else {
                    return Unmanaged.passUnretained(event)
                }

                Task { @MainActor in
                    coordinator.handleAmbientMouseUp()
                }

                return Unmanaged.passUnretained(event)
            },
            userInfo: refcon
        ) else {
            isAmbientEventTapActive = false
            selectionTranslationLogger.error("Não foi possível criar event tap do Modo Tradução")
            return
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            Self.tearDownEventTap(tap: tap, source: nil)
            isAmbientEventTapActive = false
            selectionTranslationLogger.error("Não foi possível criar run loop source do Modo Tradução")
            return
        }

        ambientEventTap = tap
        ambientRunLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        isAmbientEventTapActive = true
        selectionTranslationLogger.debug("Event tap do Modo Tradução criado")
    }

    private func removeAmbientLookupEventTap() {
        let tap = ambientEventTap
        let source = ambientRunLoopSource
        ambientRunLoopSource = nil
        ambientEventTap = nil
        Self.tearDownEventTap(tap: tap, source: source)
        isAmbientEventTapActive = false
    }

    private func handleAmbientMouseUp() {
        guard isAmbientLookupEnabled else { return }

        ambientLookupTask?.cancel()
        ambientLookupTask = Task { [weak self] in
            guard let self else { return }

            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            await readAmbientSelection(allowClipboardFallback: false)
        }
    }

    private func startAmbientSelectionPolling() {
        guard ambientPollingTask == nil else { return }

        ambientPollingTask = Task { [weak self] in
            guard let self else { return }

            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
                await readAmbientSelection(allowClipboardFallback: false)
            }
        }
    }

    private func stopAmbientSelectionPolling() {
        ambientPollingTask?.cancel()
        ambientPollingTask = nil
    }

    private func readAmbientSelection(allowClipboardFallback: Bool) async {
        guard isAmbientLookupEnabled else { return }

        do {
            let selection = try await selectionReader.readSelectedText(
                preferSavedFocusedApp: false,
                allowClipboardFallback: allowClipboardFallback
            )
            guard isAmbientLookupEnabled else { return }
            guard let term = Self.compactLookupTerm(from: selection.text) else {
                clearAmbientCompactLookupIfNeeded()
                return
            }

            let selectionKey = Self.ambientSelectionKey(term: term, anchor: selection.bounds)
            if selectionKey == lastAmbientSelectionKey,
               presentation == .compactLookup,
               (isLookingUpTerm || lookupTranslation != nil || lookupErrorMessage != nil) {
                return
            }

            lastAmbientSelectionKey = selectionKey
            startCompactLookup(
                term: term,
                selectedText: selection.text,
                anchor: selection.bounds,
                targetLanguage: "português brasileiro",
                immediate: false
            )
        } catch {
            clearAmbientCompactLookupIfNeeded()
        }
    }

    private func clearAmbientCompactLookupIfNeeded() {
        guard lastAmbientSelectionKey != nil else { return }
        lastAmbientSelectionKey = nil

        guard presentation == .compactLookup, isVisible else { return }

        ambientDismissTask?.cancel()
        ambientDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, !Task.isCancelled else { return }
            _ = dismiss(releaseKeepAlive: false)
        }
    }

    private func maxTokens(for text: String) -> Int {
        min(1_024, max(256, text.count / 2 + 128))
    }

    private func resetLookupState(clearCache: Bool) {
        lookupTask?.cancel()
        lookupTask = nil
        selectedLookupTerm = nil
        lookupTranslation = nil
        isLookingUpTerm = false
        lookupErrorMessage = nil
        activeLookupCacheKey = nil
        if clearCache {
            lookupCache.removeAll()
        }
    }

    private static func lookupTerm(from rawWord: String) -> String {
        rawWord
            .split(whereSeparator: { $0.isWhitespace })
            .map { cleanLookupToken(String($0)) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func cleanLookupToken(_ rawToken: String) -> String {
        let edgeTrimmed = rawToken.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var result = ""

        for scalar in edgeTrimmed.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar)
                || scalar == "'"
                || scalar == "-" {
                result.unicodeScalars.append(scalar)
            }
        }

        return result.trimmingCharacters(in: CharacterSet(charactersIn: "'-"))
    }

    private static func compactLookupTerm(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(where: \.isNewline)
        else { return nil }

        let rawWordCount = trimmed.split(whereSeparator: { $0.isWhitespace }).count
        if rawWordCount > 1 {
            var phrasePunctuation = CharacterSet.punctuationCharacters
            phrasePunctuation.remove(charactersIn: "'-")
            guard trimmed.rangeOfCharacter(from: phrasePunctuation) == nil else { return nil }
        }

        let term = lookupTerm(from: trimmed)
        let wordCount = term.split(whereSeparator: { $0.isWhitespace }).count
        guard wordCount > 0,
              wordCount <= 3,
              term.count <= 48,
              term.rangeOfCharacter(from: .letters) != nil
        else { return nil }

        return term
    }

    private static func lookupCacheKey(for term: String) -> String {
        term
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .lowercased()
    }

    private static func ambientSelectionKey(term: String, anchor: NSRect?) -> String {
        let normalizedTerm = lookupCacheKey(for: term)
        guard let anchor else { return normalizedTerm }

        return [
            normalizedTerm,
            String(Int(anchor.origin.x.rounded())),
            String(Int(anchor.origin.y.rounded())),
            String(Int(anchor.width.rounded())),
            String(Int(anchor.height.rounded()))
        ].joined(separator: "|")
    }
}
