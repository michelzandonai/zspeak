using System.Text.RegularExpressions;

namespace ZSpeak.Core.Text;

/// <summary>
/// Faixa de texto protegida contra substituições ou capitalização indevida.
/// </summary>
public readonly record struct ProtectedSpan(int Start, int Length, bool IsHardLiteral)
{
    public int End => Start + Length;
}

/// <summary>
/// Identifica trechos em sintaxe técnica (blocos de código, URLs, caminhos, flags,
/// identificadores snake_case e compostos pontuados) para evitar corrupção em substituições.
/// </summary>
public static partial class TextLiteralProtection
{
    // Literais rígidos: nunca sofrem substituição de vocabulário nem capitalização.
    // Inclui cercas de código, backticks, URLs, caminhos Unix/Windows, flags CLI e snake_case.
    [GeneratedRegex(
        @"(?s:```.*?```)|`[^`\r\n]+`|(?<![\p{L}\p{M}\p{N}_])(?:[a-zA-Z][a-zA-Z0-9+.\-]*://[^\s<>""'`]*[^\s<>""'`.,;:!?)]|[a-zA-Z]:\\[^\s<>""'`]+|(?:~|\.{1,2})?[\\/][\p{L}\p{M}\p{N}_]+(?:[_.\\/@+=:\-]+[\p{L}\p{M}\p{N}_]+)*|--?[\p{L}][\p{L}\p{M}\p{N}_]*(?:[_.\\/@+=:\-]+[\p{L}\p{M}\p{N}_]+)*|[\p{L}\p{M}\p{N}]+(?:_[\p{L}\p{M}\p{N}\-]+)+)",
        RegexOptions.Compiled)]
    private static partial Regex HardLiteralPattern();

    // Tokens compostos com hífen, barra ou ponto (ex.: "anti-gravity", "ci/cd", "node.js").
    // Protegem matches parciais sem pontuação, mas são liberados para aliases explícitos
    // cadastrados com hífen/barra/ponto (fora de literais rígidos).
    [GeneratedRegex(
        @"(?<![\p{L}\p{M}\p{N}_])[\p{L}\p{M}\p{N}]+(?:[.\-\\/@+=:]+[\p{L}\p{M}\p{N}]+)+",
        RegexOptions.Compiled)]
    private static partial Regex PunctuatedCompoundPattern();

    /// <summary>
    /// Retorna todas as faixas protegidas ordenadas por posição inicial.
    /// </summary>
    public static IReadOnlyList<ProtectedSpan> GetProtectedSpans(string text)
    {
        if (string.IsNullOrEmpty(text))
        {
            return Array.Empty<ProtectedSpan>();
        }

        var hardMatches = HardLiteralPattern().Matches(text);
        var compoundMatches = PunctuatedCompoundPattern().Matches(text);
        if (hardMatches.Count == 0 && compoundMatches.Count == 0)
        {
            return Array.Empty<ProtectedSpan>();
        }

        var spans = new List<ProtectedSpan>(hardMatches.Count + compoundMatches.Count);
        foreach (Match match in hardMatches)
        {
            if (match.Length > 0)
            {
                spans.Add(new ProtectedSpan(match.Index, match.Length, IsHardLiteral: true));
            }
        }

        foreach (Match match in compoundMatches)
        {
            if (match.Length == 0)
            {
                continue;
            }

            // Se já estiver contido em um literal rígido, não duplica como composto brando.
            var overlapsHard = false;
            for (var i = 0; i < spans.Count; i++)
            {
                var existing = spans[i];
                if (existing.IsHardLiteral && existing.Start < match.Index + match.Length && match.Index < existing.End)
                {
                    overlapsHard = true;
                    break;
                }
            }

            if (!overlapsHard)
            {
                spans.Add(new ProtectedSpan(match.Index, match.Length, IsHardLiteral: false));
            }
        }

        spans.Sort(static (a, b) => a.Start != b.Start ? a.Start.CompareTo(b.Start) : b.Length.CompareTo(a.Length));
        return spans;
    }

    /// <summary>
    /// Verifica se o intervalo [start, start + length) está bloqueado por alguma faixa protegida.
    /// Quando <paramref name="allowExplicitPunctuatedAlias"/> é true (alias explícito contendo
    /// hífen/barra/ponto), apenas literais rígidos continuam bloqueando a substituição.
    /// </summary>
    public static bool IsBlocked(
        IReadOnlyList<ProtectedSpan> spans,
        int start,
        int length,
        bool allowExplicitPunctuatedAlias)
    {
        var end = start + length;
        for (var i = 0; i < spans.Count; i++)
        {
            var span = spans[i];
            if (span.Start >= end)
            {
                break;
            }

            if (span.End <= start)
            {
                continue;
            }

            if (span.IsHardLiteral)
            {
                return true;
            }

            if (!allowExplicitPunctuatedAlias)
            {
                return true;
            }

            // Mesmo com alias explícito contendo hífen/barra/ponto, só libera quando o match
            // cobre o token composto inteiro (não fatia o meio de um identificador maior).
            if (start != span.Start || end != span.End)
            {
                return true;
            }
        }

        return false;
    }
}
