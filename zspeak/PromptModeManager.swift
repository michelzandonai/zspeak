import Foundation

/// Modo Prompt LLM toggleável — quando ativo, mantém o overlay visível
/// com lista de prompts clicáveis para correção da última transcrição.
@Observable
@MainActor
final class PromptModeManager {
    private let userDefaults: UserDefaults

    var isEnabled: Bool {
        didSet { userDefaults.set(isEnabled, forKey: "promptModeEnabled") }
    }

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        self.isEnabled = userDefaults.bool(forKey: "promptModeEnabled")
    }

    func toggle() {
        isEnabled.toggle()
    }

    func disable() {
        isEnabled = false
    }

    func enable() {
        isEnabled = true
    }
}
