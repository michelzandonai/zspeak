using ZSpeak.Core.Models;

namespace ZSpeak.Core.Text;

/// <summary>
/// Classifica o aplicativo em foco no Windows para decidir quais contextos
/// de vocabulário participam da transcrição (Global vs Global + Dev).
/// </summary>
public static class FocusedAppContext
{
    private static readonly HashSet<string> DefaultDevProcesses = new(StringComparer.OrdinalIgnoreCase)
    {
        // Terminais
        "windowsterminal",
        "wt",
        "powershell",
        "pwsh",
        "cmd",
        "alacritty",
        "wezterm-gui",
        "hyper",
        "mintty",
        "bash",
        "wsl",
        // IDEs, editores e assistentes de código/IA
        "code",
        "code - insiders",
        "codium",
        "cursor",
        "windsurf",
        "antigravity",
        "antigravity-ide",
        "zed",
        "devenv",
        "rider64",
        "idea64",
        "webstorm64",
        "pycharm64",
        "datagrip64",
        "goland64",
        "clion64",
        "phpstorm64",
        "studio64",
        "sublime_text",
        "nvim-qt",
        "neovide",
        "claude",
        "chatgpt"
    };

    private static readonly string[] DevWindowTitleHints =
    {
        "Visual Studio Code",
        "Antigravity",
        "Cursor",
        "Windsurf",
        "Windows PowerShell",
        "PowerShell",
        "Command Prompt",
        "Prompt de Comando",
        "Terminal",
        "JetBrains",
        "Rider",
        "IntelliJ",
        "Claude"
    };

    public static bool IsDevApp(
        string? processName,
        string? windowTitle = null,
        IEnumerable<string>? customDevProcesses = null)
    {
        if (!string.IsNullOrWhiteSpace(processName))
        {
            var normalized = processName.Trim();
            if (normalized.EndsWith(".exe", StringComparison.OrdinalIgnoreCase))
            {
                normalized = normalized[..^4];
            }

            if (DefaultDevProcesses.Contains(normalized))
            {
                return true;
            }

            if (customDevProcesses is not null)
            {
                foreach (var custom in customDevProcesses)
                {
                    var clean = custom?.Trim() ?? string.Empty;
                    if (clean.EndsWith(".exe", StringComparison.OrdinalIgnoreCase))
                    {
                        clean = clean[..^4];
                    }

                    if (clean.Length > 0 && string.Equals(normalized, clean, StringComparison.OrdinalIgnoreCase))
                    {
                        return true;
                    }
                }
            }
        }

        if (!string.IsNullOrWhiteSpace(windowTitle))
        {
            foreach (var hint in DevWindowTitleHints)
            {
                if (windowTitle.Contains(hint, StringComparison.OrdinalIgnoreCase))
                {
                    return true;
                }
            }
        }

        return false;
    }

    public static IReadOnlySet<VocabularyEntryContext> CategoriesFor(
        string? processName,
        string? windowTitle = null,
        IEnumerable<string>? customDevProcesses = null) =>
        IsDevApp(processName, windowTitle, customDevProcesses)
            ? new HashSet<VocabularyEntryContext> { VocabularyEntryContext.Global, VocabularyEntryContext.Dev }
            : new HashSet<VocabularyEntryContext> { VocabularyEntryContext.Global };
}
