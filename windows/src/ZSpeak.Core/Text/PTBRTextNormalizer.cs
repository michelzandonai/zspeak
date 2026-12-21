using System.Text;
using System.Text.RegularExpressions;

namespace ZSpeak.Core.Text;

/// <summary>
/// Normalização PT-BR leve e determinística, preservando sintaxe técnica,
/// identificadores mixed-case e termos técnicos lowercase conhecidos.
/// </summary>
public static partial class PTBRTextNormalizer
{
    private static readonly (Regex Pattern, string Replacement)[] TechnicalAliases =
    {
        (Word("pulo request"), "pull request"),
        (Word("postgre sql"), "PostgreSQL"),
        (Word("postgresql"), "PostgreSQL"),
        (Word("kubernetes"), "Kubernetes"),
        (Word("redis"), "Redis")
    };

    // Termos técnicos/produtos canonicamente em minúsculas que não devem ser capitalizados
    // no início da frase.
    private static readonly HashSet<string> DefaultProtectedLowercaseTerms = new(StringComparer.OrdinalIgnoreCase)
    {
        "zspeak",
        "xcodebuild",
        "ffmpeg",
        "dotnet",
        "sherpa-onnx",
        "git",
        "npm",
        "npx",
        "curl",
        "ssh",
        "kubectl",
        "docker",
        "cache"
    };

    public static string Normalize(string text)
    {
        if (string.IsNullOrWhiteSpace(text))
        {
            return string.Empty;
        }

        var result = Whitespace().Replace(text.Trim(), " ");
        result = TransformOutsideLiterals(result, static segment =>
        {
            var cleaned = CleanPlainArtifacts(segment);
            cleaned = Olamundo().Replace(cleaned, "Olá mundo");
            foreach (var (pattern, replacement) in TechnicalAliases)
            {
                cleaned = pattern.Replace(cleaned, replacement);
            }

            return cleaned;
        });

        return result;
    }

    /// <summary>
    /// Normaliza o texto e, opcionalmente, aplica capitalização de início de frase
    /// protegendo tokens mixed-case (macOS, iPhone, topP) e termos lowercase conhecidos (zspeak, xcodebuild).
    /// </summary>
    public static string Normalize(
        string text,
        bool capitalizeSentences,
        IReadOnlySet<string>? protectedLowercaseTerms = null)
    {
        var normalized = Normalize(text);
        if (!capitalizeSentences || string.IsNullOrEmpty(normalized))
        {
            return normalized;
        }

        return CapitalizeSentenceStarts(normalized, protectedLowercaseTerms);
    }

    /// <summary>
    /// Limpeza determinística instantânea de gaguejos literais, pontuação malformada
    /// e deslizes comuns de siglas curtas com artigo em PT-BR (fora de literais técnicos).
    /// </summary>
    public static string CleanDeterministicArtifacts(string text)
    {
        if (string.IsNullOrEmpty(text))
        {
            return text;
        }

        return TransformOutsideLiterals(text, CleanPlainArtifacts);
    }

    private static string CleanPlainArtifacts(string text)
    {
        if (string.IsNullOrEmpty(text))
        {
            return text;
        }

        var result = MalformedQuestion().Replace(text, "?");
        result = LiteralStutter().Replace(result, "$1");
        result = ApiWithArticle().Replace(result, "$1 API");
        result = ViaMcpSlip().Replace(result, "via MCP");
        result = IaContextSlip().Replace(result, "$1 de IA");
        return result;
    }

    private static string TransformOutsideLiterals(string text, Func<string, string> transform)
    {
        var spans = TextLiteralProtection.GetProtectedSpans(text);
        if (spans.Count == 0)
        {
            return transform(text);
        }

        var builder = new StringBuilder(text.Length);
        var cursor = 0;
        for (var i = 0; i < spans.Count; i++)
        {
            var span = spans[i];
            if (span.End <= cursor)
            {
                continue;
            }

            var start = Math.Max(span.Start, cursor);
            if (cursor < start)
            {
                builder.Append(transform(text.Substring(cursor, start - cursor)));
            }

            builder.Append(text, start, span.End - start);
            cursor = span.End;
        }

        if (cursor < text.Length)
        {
            builder.Append(transform(text.Substring(cursor)));
        }

        return builder.ToString();
    }

    /// <summary>
    /// Aplica maiúscula no início do texto e após pontuação final de frase,
    /// protegendo literais técnicos, tokens mixed-case (ex.: macOS, iPhone, topP)
    /// e termos/marcas lowercase (ex.: zspeak, xcodebuild).
    /// </summary>
    public static string CapitalizeSentenceStarts(
        string text,
        IReadOnlySet<string>? protectedLowercaseTerms = null)
    {
        if (string.IsNullOrEmpty(text))
        {
            return text;
        }

        var spans = TextLiteralProtection.GetProtectedSpans(text);
        var spanIndex = 0;
        var builder = new StringBuilder(text.Length);
        var capitalizeNext = true;
        var pendingBoundary = false;
        var i = 0;

        while (i < text.Length)
        {
            while (spanIndex < spans.Count && spans[spanIndex].End <= i)
            {
                spanIndex++;
            }

            if (spanIndex < spans.Count && spans[spanIndex].Start == i)
            {
                var span = spans[spanIndex];
                builder.Append(text, span.Start, span.Length);
                i = span.End;
                capitalizeNext = false;
                pendingBoundary = false;
                continue;
            }

            var ch = text[i];
            if (capitalizeNext && char.IsLetter(ch))
            {
                var tokenEnd = FindTokenEnd(text, i);
                var token = text.Substring(i, tokenEnd - i);

                if (ShouldPreserveTokenCasing(token, protectedLowercaseTerms))
                {
                    builder.Append(token);
                }
                else
                {
                    builder.Append(char.ToUpper(ch, System.Globalization.CultureInfo.CurrentCulture));
                    if (token.Length > 1)
                    {
                        builder.Append(token, 1, token.Length - 1);
                    }
                }

                i = tokenEnd;
                capitalizeNext = false;
                pendingBoundary = false;
                continue;
            }

            if (char.IsLetterOrDigit(ch))
            {
                capitalizeNext = false;
                pendingBoundary = false;
            }
            else if (ch == '\n')
            {
                capitalizeNext = true;
                pendingBoundary = false;
            }
            else if (ch is '.' or '!' or '?' or '…')
            {
                pendingBoundary = true;
            }
            else if (pendingBoundary && char.IsWhiteSpace(ch))
            {
                capitalizeNext = true;
                pendingBoundary = false;
            }

            builder.Append(ch);
            i++;
        }

        return builder.ToString();
    }

    private static int FindTokenEnd(string text, int start)
    {
        var end = start;
        while (end < text.Length && (char.IsLetterOrDigit(text[end]) || text[end] == '-' || text[end] == '_'))
        {
            end++;
        }

        return end;
    }

    private static bool ShouldPreserveTokenCasing(string token, IReadOnlySet<string>? extraLowercaseTerms)
    {
        if (string.IsNullOrEmpty(token))
        {
            return false;
        }

        // Protege tokens mixed-case que começam em minúscula mas contêm maiúscula interna
        // (ex.: macOS, iPhone, iPad, topP, gRPC, camelCase).
        if (char.IsLower(token[0]))
        {
            for (var idx = 1; idx < token.Length; idx++)
            {
                if (char.IsUpper(token[idx]))
                {
                    return true;
                }
            }
        }

        if (DefaultProtectedLowercaseTerms.Contains(token))
        {
            return true;
        }

        if (extraLowercaseTerms is not null && extraLowercaseTerms.Contains(token))
        {
            return true;
        }

        return false;
    }

    private static Regex Word(string value) => new(
        $@"(?<![\p{{L}}\p{{N}}]){Regex.Escape(value)}(?![\p{{L}}\p{{N}}])",
        RegexOptions.IgnoreCase | RegexOptions.CultureInvariant | RegexOptions.Compiled);

    [GeneratedRegex(@"\s+", RegexOptions.Compiled)]
    private static partial Regex Whitespace();

    [GeneratedRegex(@"\bolamundo\b", RegexOptions.IgnoreCase | RegexOptions.Compiled)]
    private static partial Regex Olamundo();

    [GeneratedRegex(@"\.\?", RegexOptions.Compiled)]
    private static partial Regex MalformedQuestion();

    [GeneratedRegex(@"\b(a|de|do|da|dos|das|no|na|nos|nas|para|que|o|os)\s+\1\b", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant | RegexOptions.Compiled)]
    private static partial Regex LiteralStutter();

    [GeneratedRegex(@"\b(a|na|da|pela)\s+PI\b", RegexOptions.CultureInvariant | RegexOptions.Compiled)]
    private static partial Regex ApiWithArticle();

    [GeneratedRegex(@"(?:\bvia\s+)?\bVMCP\b", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant | RegexOptions.Compiled)]
    private static partial Regex ViaMcpSlip();

    [GeneratedRegex(@"\b(parte|central|modelo|ferramenta)\s+de\s+A\b", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant | RegexOptions.Compiled)]
    private static partial Regex IaContextSlip();
}
