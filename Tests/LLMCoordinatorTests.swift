import Foundation
import Testing
@testable import zspeak

@Suite("LLMCoordinator", .serialized)
@MainActor
struct LLMCoordinatorTests {

    @Test("Watchdog escala com maxTokens sem cair abaixo do piso de 120s")
    func watchdogTimeoutScalesWithMaxTokens() {
        #expect(LLMCoordinator.correctionTimeout(forMaxTokens: 1_024) == 120)
        #expect(LLMCoordinator.correctionTimeout(forMaxTokens: 2_400) == 120)
        #expect(LLMCoordinator.correctionTimeout(forMaxTokens: 6_000) == 300)
        #expect(LLMCoordinator.correctionTimeout(forMaxTokens: 12_000) == 600)
    }

    @Test("applyPromptToTextInput e applyPromptToFileText nunca acionam replaceLastPaste e zeram lastPastedCount")
    func textInputAndFileTextNeverTriggerReplaceLastPaste() async throws {
        try await withTextInserterLock {
            let isolated = TestUserDefaults(prefix: "com.zspeak.tests.llmcoord")
            defer {
                TextInserter.resetLastPaste()
                isolated.cleanup()
            }

            let fakeLLM = StubLLMCorrector(output: "Texto polido.")
            let fakeInserter = SpyTextInserter(replaceResult: true)
            let coordinator = LLMCoordinator(
                llmManager: fakeLLM,
                textInserter: fakeInserter,
                userDefaults: isolated.defaults
            )
            coordinator.accessibilityGranted = true
            let prompt = CorrectionPrompt(name: "Clareza", systemPrompt: "Melhore a clareza.", isActive: true)
            coordinator.activePromptProvider = { prompt }

            TextInserter.lastPastedCount = 30
            coordinator.applyPromptToTextInput("texto manual digitado")

            try await waitUntilOnMain(timeout: .seconds(5)) {
                coordinator.isApplyingPrompt == false && coordinator.lastLLMResult == "Texto polido."
            }

            #expect(TextInserter.lastPastedCount == 0)
            #expect(fakeInserter.replaceCalls.isEmpty)
            #expect(fakeInserter.copiedTexts == ["Texto polido."])

            // Mesmo comportamento para texto de arquivo (inclusive zerando lastTranscriptionRecordID quando sourceRecordID == nil)
            TextInserter.lastPastedCount = 25
            coordinator.lastTranscriptionRecordID = UUID()
            coordinator.applyPromptToFileText("transcrição do arquivo")

            try await waitUntilOnMain(timeout: .seconds(5)) {
                coordinator.isApplyingPrompt == false && fakeInserter.copiedTexts.count == 2
            }

            #expect(TextInserter.lastPastedCount == 0)
            #expect(coordinator.lastTranscriptionRecordID == nil)
            #expect(fakeInserter.replaceCalls.isEmpty)
            #expect(fakeInserter.copiedTexts.last == "Texto polido.")
        }
    }

    @Test("applyPromptToLast trata retorno false de replaceLastPaste com fallback clipboard + erro visível")
    func replaceLastPasteFailureFallsBackToClipboardWithVisibleError() async throws {
        let isolated = TestUserDefaults(prefix: "com.zspeak.tests.llmcoord.fallback")
        defer { isolated.cleanup() }

        let fakeLLM = StubLLMCorrector(output: "Aqui está o texto corrigido:\nVamos ajustar o WeSpeaker.")
        let fakeInserter = SpyTextInserter(replaceResult: false)
        let coordinator = LLMCoordinator(
            llmManager: fakeLLM,
            textInserter: fakeInserter,
            userDefaults: isolated.defaults
        )
        coordinator.accessibilityGranted = true
        coordinator.lastTranscription = "vamos ajustar o WeSpeaker"
        coordinator.vocabularyTermsProvider = { ["zspeak", "Parakeet Ultra"] }
        coordinator.focusedAppContextProvider = { ("Antigravity", true) }
        coordinator.postProcessLLMOutput = { text in
            text.replacingOccurrences(of: "WeSpeaker", with: "zspeak")
        }

        let prompt = CorrectionPrompt(name: "Correção geral", systemPrompt: "Corrija.", isActive: true)
        coordinator.applyPromptToLast(prompt)

        try await waitUntilOnMain(timeout: .seconds(5)) {
            coordinator.isApplyingPrompt == false
        }

        // Contexto foi injetado no prompt enviado ao LLM
        let receivedPrompt = await fakeLLM.lastSystemPrompt() ?? ""
        #expect(receivedPrompt.contains("Antigravity"))
        #expect(receivedPrompt.contains("zspeak, Parakeet Ultra"))

        // Saída foi sanitizada (preâmbulo removido) e vocabulário reaplicado
        #expect(coordinator.lastLLMResult == "Vamos ajustar o zspeak.")
        #expect(fakeInserter.replaceCalls == ["Vamos ajustar o zspeak."])
        // Como replaceLastPaste retornou false, houve fallback para clipboard + errorMessage visível
        #expect(fakeInserter.copiedTexts == ["Vamos ajustar o zspeak."])
        #expect(coordinator.errorMessage?.contains("clipboard") == true)

        // Se alguém copiou outra coisa durante o ⌘V, preserve essa cópia.
        fakeInserter.clipboardChangedDuringPaste = true
        coordinator.applyPromptToLast(prompt)
        try await waitUntilOnMain { !coordinator.isApplyingPrompt }
        #expect(fakeInserter.replaceCalls.count == 2)
        #expect(fakeInserter.copiedTexts.count == 1)
        #expect(coordinator.errorMessage?.contains("área de transferência mudou") == true)
        #expect(coordinator.lastLLMResult == "Vamos ajustar o zspeak.")
    }

    @Test("llmCorrectionEnabled é desligado por padrão e polimento automático só dispara em ditados longos >= 15s")
    func autoPolishOnlyRunsWhenEnabledAndDurationMeetsThreshold() async {
        let isolated = TestUserDefaults(prefix: "com.zspeak.tests.llmcoord.auto")
        defer { isolated.cleanup() }

        let fakeLLM = StubLLMCorrector(output: "Texto longo polido.")
        let fakeInserter = SpyTextInserter(replaceResult: true)
        let coordinator = LLMCoordinator(
            llmManager: fakeLLM,
            textInserter: fakeInserter,
            userDefaults: isolated.defaults
        )
        let prompt = CorrectionPrompt(name: "Clareza", systemPrompt: "Melhore.", isActive: true)
        coordinator.activePromptProvider = { prompt }

        // Desligado por padrão
        #expect(coordinator.llmCorrectionEnabled == false)
        #expect(coordinator.autoCorrectionMinDurationSeconds == 15.0)
        #expect(coordinator.shouldAutoPolish(duration: 30.0) == false)

        // Liga polimento automático: ditado curto (< 15s) continua sem LLM
        coordinator.llmCorrectionEnabled = true
        #expect(coordinator.shouldAutoPolish(duration: 8.0) == false)
        let shortResult = await coordinator.autoPolishIfEligible(text: "oi tudo bem", duration: 8.0)
        #expect(shortResult == nil)

        // Ditado longo (>= 15s): dispara polimento e retorna texto corrigido
        #expect(coordinator.shouldAutoPolish(duration: 15.0) == true)
        let longResult = await coordinator.autoPolishIfEligible(
            text: "um ditado bem longo com mais de quinze segundos",
            duration: 18.5
        )
        #expect(longResult == "Texto longo polido.")
    }

    @Test("O prazo libera o ditado mesmo quando o modelo ignora o cancelamento e termina depois")
    func autoPolishReleasesEvenWhenTheModelIgnoresCancellation() async throws {
        let isolated = TestUserDefaults(prefix: "com.zspeak.tests.llmcoord.delayed")
        let originalTimeout = LLMCoordinator.autoPolishTimeoutSeconds
        defer {
            LLMCoordinator.autoPolishTimeoutSeconds = originalTimeout
            isolated.cleanup()
        }
        LLMCoordinator.autoPolishTimeoutSeconds = 0.08
        let model = StubLLMCorrector(output: "resultado atrasado", ignoresCancellation: true)
        let coordinator = LLMCoordinator(
            llmManager: model, textInserter: SpyTextInserter(replaceResult: true), userDefaults: isolated.defaults
        )
        coordinator.llmCorrectionEnabled = true
        coordinator.activePromptProvider = { CorrectionPrompt(name: "Clareza", systemPrompt: "Revisar.", isActive: true) }
        var persisted: [String] = []
        coordinator.persistLLMResult = { text, _, _, _ in persisted.append(text) }
        let start = ContinuousClock.now
        let output = await coordinator.autoPolishIfEligible(text: "fala de teste", duration: 20)
        #expect(output == nil)
        #expect(start.duration(to: .now) < .milliseconds(600))
        #expect(!coordinator.isApplyingPrompt)
        try await waitUntil(timeout: .seconds(3)) { await model.didComplete }
        #expect(persisted.isEmpty)
        #expect(coordinator.lastLLMResult == nil)
    }

    @Test("autoPolishIfEligible respeita timeout do watchdog e cancelamento concorrente via cancelActiveCorrection")
    func autoPolishRespectsWatchdogTimeoutAndConcurrentCancellation() async {
        let isolated = TestUserDefaults(prefix: "com.zspeak.tests.llmcoord.autowatchdog")
        let originalTimeout = LLMCoordinator.autoPolishTimeoutSeconds
        defer {
            LLMCoordinator.autoPolishTimeoutSeconds = originalTimeout
            isolated.cleanup()
        }

        // 1. Timeout do watchdog: LLM lento retorna nil sem travar entrega do texto ASR
        LLMCoordinator.autoPolishTimeoutSeconds = 0.08
        let slowLLM = StubLLMCorrector(output: "nunca chega", delay: .seconds(2))
        let fakeInserter = SpyTextInserter(replaceResult: true)
        let coordinator = LLMCoordinator(
            llmManager: slowLLM,
            textInserter: fakeInserter,
            userDefaults: isolated.defaults
        )
        coordinator.llmCorrectionEnabled = true
        coordinator.activePromptProvider = {
            CorrectionPrompt(name: "Clareza", systemPrompt: "Melhore.", isActive: true)
        }

        let timedOutResult = await coordinator.autoPolishIfEligible(
            text: "ditado longo travado",
            duration: 20.0
        )
        #expect(timedOutResult == nil)
        #expect(coordinator.isApplyingPrompt == false)

        // 2. Corrida com applyPromptToLast: nova task assume o runID e autoPolish cancelado não limpa o estado dela
        LLMCoordinator.autoPolishTimeoutSeconds = 5.0
        let slowAutoTask = Task { @MainActor in
            await coordinator.autoPolishIfEligible(text: "ditado antigo", duration: 20.0)
        }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(coordinator.isApplyingPrompt == true)

        coordinator.lastTranscription = "novo texto manual"
        coordinator.applyPromptToLast(
            CorrectionPrompt(name: "Novo", systemPrompt: "Novo.", isActive: true),
            deliveryMode: .copyToClipboardOnly
        )

        let cancelledResult = await slowAutoTask.value
        #expect(cancelledResult == nil)
        // A nova task ainda deve permanecer ativa (não teve `isApplyingPrompt` apagado pelo autoPolish antigo)
        #expect(coordinator.isApplyingPrompt == true)
        coordinator.cancelActiveCorrection()
        #expect(coordinator.isApplyingPrompt == false)
    }
}

// MARK: - Fakes locais de teste

@MainActor
private final class SpyTextInserter: TextInserting {
    var clipboardChangedDuringPaste = false
    let replaceResult: Bool
    var insertedTexts: [String] = []
    var copiedTexts: [String] = []
    var replaceCalls: [String] = []

    init(replaceResult: Bool) {
        self.replaceResult = replaceResult
    }

    @discardableResult
    func insert(_ text: String) async -> Bool {
        insertedTexts.append(text)
        return true
    }

    func copyToClipboard(_ text: String) {
        copiedTexts.append(text)
    }

    @discardableResult
    func replaceLastPaste(_ newText: String) async -> Bool {
        replaceCalls.append(newText)
        return replaceResult
    }
}

private actor StubLLMCorrector: LLMCorrecting {
    var modelState: LLMCorrectionManager.ModelState = .ready
    var selectedModel: LLMModelOption = .defaultModel
    private let output: String
    private let delay: Duration?
    private let ignoresCancellation: Bool
    private(set) var didComplete = false
    private var capturedSystemPrompt: String?

    init(output: String, delay: Duration? = nil, ignoresCancellation: Bool = false) {
        self.output = output
        self.delay = delay
        self.ignoresCancellation = ignoresCancellation
    }

    func lastSystemPrompt() -> String? { capturedSystemPrompt }
    func setKeepAlive(_ alive: Bool) {}
    func selectModel(id: String) -> LLMCorrectionManager.ModelState { modelState }
    func downloadModel() async throws {}
    func downloadProgressSnapshot() -> LLMDownloadProgressSnapshot? { nil }
    func cancelDownloadAndCleanup() throws {}
    func loadModel() async throws {}
    func deleteModel() throws {}
    func deleteModel(id: String) throws {}
    func modelSizeOnDisk() -> Int64? { nil }
    func cachedModelsOnDisk() -> [LLMCorrectionManager.CachedModelInfo] { [] }

    func correct(
        text: String,
        systemPrompt: String,
        maxTokens: Int,
        onPartial: (@Sendable (String) -> Void)?
    ) async throws -> String {
        capturedSystemPrompt = systemPrompt
        if ignoresCancellation {
            await Task.detached {
                try? await Task.sleep(for: .seconds(1))
            }.value
        }
        if let delay {
            try await Task.sleep(for: delay)
        }
        onPartial?(output)
        didComplete = true
        return output
    }

    func translate(
        text: String,
        targetLanguage: String,
        maxTokens: Int,
        onPartial: (@Sendable (String) -> Void)?
    ) async throws -> String {
        output
    }

    func translateTerm(
        term: String,
        context: String?,
        targetLanguage: String,
        maxTokens: Int,
        onPartial: (@Sendable (String) -> Void)?
    ) async throws -> String {
        output
    }
}
