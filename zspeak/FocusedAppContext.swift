import Foundation

/// Classifica o app em foco em categorias de contexto de vocabulário.
///
/// A categoria decide quais entradas de vocabulário participam do biasing
/// nativo e das substituições alias→term na gravação corrente. `.global`
/// sempre participa; `.dev` só quando o app em foco é terminal/IDE/editor/app de IA.
enum FocusedAppContext {

    static let customDevBundleIDsKey = "customDevBundleIDs"

    /// Bundle IDs exatos de terminais, IDEs, editores de código e apps de IA.
    static let devBundleIDs: Set<String> = [
        // Terminais
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "dev.warp.Warp",
        "dev.warp.Warp-Stable",
        "com.github.wez.wezterm",
        "net.kovidgoyal.kitty",
        "org.alacritty",
        "io.alacritty",
        "com.mitchellh.ghostty",
        "co.zeit.hyper",
        // IDEs / editores
        "com.apple.dt.Xcode",
        "com.microsoft.VSCode",
        "com.microsoft.VSCodeInsiders",
        "com.vscodium",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "com.codeium.windsurf",
        "com.exafunction.windsurf",
        "dev.zed.Zed",
        "com.sublimetext.4",
        "com.sublimetext.3",
        "com.panic.Nova",
        "org.vim.MacVim",
        "com.neovide.neovide",
        // Apps de IA / agentes de desenvolvimento
        "com.google.antigravity",
        "com.google.antigravity-ide",
        "com.anthropic.claudefordesktop",
        "com.openai.chat",
        "com.openai.codex",
    ]

    /// Prefixos de bundle ID que cobrem famílias inteiras de apps dev/IA.
    static let devBundleIDPrefixes: [String] = [
        "com.jetbrains.",          // IntelliJ, WebStorm, DataGrip, Rider, ...
        "com.google.android.studio",
        "com.google.antigravity",  // Antigravity e variantes (-ide, nightly, ...)
    ]

    /// Nomes de apps de desenvolvimento e IA (normalizados em minúsculas) usados
    /// como fallback quando o bundle ID muda entre builds ou não está na lista fixa.
    static let devAppNames: Set<String> = [
        "antigravity",
        "antigravity ide",
        "claude",
        "claude desktop",
        "chatgpt",
        "codex",
        "cursor",
        "windsurf",
        "zed",
        "xcode",
        "visual studio code",
        "vscodium",
        "terminal",
        "iterm2",
        "iterm",
        "warp",
        "ghostty",
        "wezterm",
        "kitty",
        "alacritty",
        "hyper",
        "sublime text",
        "nova",
        "macvim",
        "neovide",
        "android studio",
    ]

    private static let devAppNamePrefixes: [String] = [
        "antigravity ",
        "claude ",
        "chatgpt ",
        "windsurf ",
        "visual studio code ",
        "jetbrains ",
    ]

    // MARK: - Lista customizável de apps .dev (persistida em UserDefaults)

    /// Retorna os bundle IDs customizados cadastrados pelo usuário para o escopo `.dev`.
    static func customDevBundleIDs(defaults: UserDefaults = .standard) -> [String] {
        let raw = defaults.stringArray(forKey: customDevBundleIDsKey) ?? []
        var seen = Set<String>()
        var normalized: [String] = []
        for item in raw {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                normalized.append(trimmed)
            }
        }
        return normalized
    }

    /// Adiciona um bundle ID à lista customizável de apps `.dev`.
    /// Retorna `true` se o item foi inserido (e `false` se vazio ou duplicado).
    @discardableResult
    static func addDevBundleID(_ bundleID: String, defaults: UserDefaults = .standard) -> Bool {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        var current = customDevBundleIDs(defaults: defaults)
        guard !current.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else {
            return false
        }
        current.append(trimmed)
        defaults.set(current, forKey: customDevBundleIDsKey)
        return true
    }

    /// Remove um bundle ID da lista customizável de apps `.dev`.
    /// Retorna `true` se algum item foi removido.
    @discardableResult
    static func removeDevBundleID(_ bundleID: String, defaults: UserDefaults = .standard) -> Bool {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        var current = customDevBundleIDs(defaults: defaults)
        let before = current.count
        current.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
        guard current.count != before else { return false }
        defaults.set(current, forKey: customDevBundleIDsKey)
        return true
    }

    // MARK: - Classificação

    /// Categorias de vocabulário ativas para o app em foco.
    /// `nil`/desconhecido → só `.global` (postura conservadora: termos dev
    /// não interferem em prosa de e-mail/chat/notas).
    static func categories(
        forBundleID bundleID: String?,
        appName: String? = nil,
        defaults: UserDefaults = .standard
    ) -> Set<VocabularyEntryContext> {
        guard isDevApp(bundleID: bundleID, appName: appName, defaults: defaults) else {
            return [.global]
        }
        return [.global, .dev]
    }

    static func isDevApp(
        bundleID: String?,
        appName: String? = nil,
        defaults: UserDefaults = .standard
    ) -> Bool {
        if let bundleID = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !bundleID.isEmpty {
            if devBundleIDs.contains(bundleID) { return true }
            if devBundleIDPrefixes.contains(where: { bundleID.hasPrefix($0) }) { return true }
            if customDevBundleIDs(defaults: defaults).contains(where: {
                $0.caseInsensitiveCompare(bundleID) == .orderedSame
            }) {
                return true
            }
        }
        if let appName = appName?.trimmingCharacters(in: .whitespacesAndNewlines), !appName.isEmpty {
            return isDevAppName(appName)
        }
        return false
    }

    static func isDevAppName(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        if devAppNames.contains(lower) { return true }
        return devAppNamePrefixes.contains(where: { lower.hasPrefix($0) })
    }
}
