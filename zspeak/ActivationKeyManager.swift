import Foundation
import KeyboardShortcuts

enum ActivationMode: String, CaseIterable, Codable {
    case toggle = "Toggle"
    case hold = "Hold"
    case hybrid = "Hybrid"
    case doubleTap = "Double Tap"

    /// Nome amigável para exibição na UI em português.
    var displayName: String {
        switch self {
        case .toggle: return "Toggle"
        case .hold: return "Hold"
        case .hybrid: return "Híbrido"
        case .doubleTap: return "Double Tap"
        }
    }

    /// Explicação curta exibida abaixo do seletor de modo.
    var descriptionText: String {
        switch self {
        case .toggle:
            return "Toggle: toque e solte a tecla para começar; toque de novo para parar."
        case .hold:
            return "Hold: mantenha a tecla pressionada enquanto grava; solte para parar."
        case .hybrid:
            return "Híbrido: toque rápido (<300 ms) alterna gravação; segurar (>300 ms) grava enquanto pressionado."
        case .doubleTap:
            return "Double Tap: dois toques rápidos para iniciar; dois toques para parar."
        }
    }
}

enum ActivationKey: String, CaseIterable, Codable, Identifiable {
    case notSpecified = "Not specified"
    case rightCommand = "Right ⌘"
    case rightOption = "Right ⌥"
    case rightShift = "Right ⇧"
    case rightControl = "Right ⌃"
    case optionCommand = "⌥ + ⌘"
    case controlCommand = "⌃ + ⌘"
    case controlOption = "⌃ + ⌥"
    case shiftCommand = "⇧ + ⌘"
    case optionShift = "⌥ + ⇧"
    case controlShift = "⌃ + ⇧"
    case fn = "Fn"
    case custom = "Record shortcut..."

    var id: String { rawValue }
}

@Observable
@MainActor
final class ActivationKeyManager {
    private let userDefaults: UserDefaults

    @ObservationIgnored
    private var shortcutObserver: NSObjectProtocol?

    var selectedKey: ActivationKey {
        didSet { userDefaults.set(selectedKey.rawValue, forKey: "activationKey") }
    }

    var activationMode: ActivationMode {
        didSet { userDefaults.set(activationMode.rawValue, forKey: "activationMode") }
    }

    var escapeToCancel: Bool {
        didSet { userDefaults.set(escapeToCancel, forKey: "escapeToCancel") }
    }

    var customShortcutDescription: String {
        didSet { userDefaults.set(customShortcutDescription, forKey: "customShortcutDescription") }
    }

    /// Descrição amigável do atalho customizado atualmente gravado via `KeyboardShortcuts`.
    var customShortcutDisplay: String {
        if let shortcut = KeyboardShortcuts.getShortcut(for: .customActivationShortcut) {
            return shortcut.description
        }
        let trimmed = customShortcutDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? ActivationKey.custom.rawValue : trimmed
    }

    /// Texto pronto para exibir no keycap de preview da tecla principal.
    var selectedKeyDisplay: String {
        selectedKey == .custom ? customShortcutDisplay : selectedKey.rawValue
    }

    /// Indica se existe um atalho customizado gravado quando `selectedKey == .custom`.
    var hasCustomShortcutConfigured: Bool {
        KeyboardShortcuts.getShortcut(for: .customActivationShortcut) != nil
    }

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults

        if let keyRaw = userDefaults.string(forKey: "activationKey"),
           let key = ActivationKey(rawValue: keyRaw) {
            self.selectedKey = key
        } else {
            self.selectedKey = .rightCommand
        }

        if let modeRaw = userDefaults.string(forKey: "activationMode"),
           let mode = ActivationMode(rawValue: modeRaw) {
            self.activationMode = mode
        } else {
            self.activationMode = .toggle
        }

        let escapeKey = "escapeToCancel"
        if userDefaults.object(forKey: escapeKey) != nil {
            self.escapeToCancel = userDefaults.bool(forKey: escapeKey)
        } else {
            self.escapeToCancel = true
        }

        self.customShortcutDescription = userDefaults.string(forKey: "customShortcutDescription") ?? ""

        // Mantém a descrição sincronizada quando o usuário grava ou limpa o atalho customizado na UI.
        if userDefaults === UserDefaults.standard {
            syncCustomShortcutDescription()
            shortcutObserver = NotificationCenter.default.addObserver(
                forName: Notification.Name("KeyboardShortcuts_shortcutByNameDidChange"),
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let name = notification.userInfo?["name"] as? KeyboardShortcuts.Name,
                      name == .customActivationShortcut else { return }
                Task { @MainActor [weak self] in
                    self?.syncCustomShortcutDescription()
                }
            }
        }
    }

    /// Sincroniza `customShortcutDescription` com o atalho persistido em `KeyboardShortcuts`.
    func syncCustomShortcutDescription() {
        let description = KeyboardShortcuts.getShortcut(for: .customActivationShortcut)?.description ?? ""
        if customShortcutDescription != description {
            customShortcutDescription = description
        }
    }
}
