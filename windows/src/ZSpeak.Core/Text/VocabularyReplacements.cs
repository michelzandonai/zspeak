using System.Globalization;
using System.Text;
using ZSpeak.Core.Models;

namespace ZSpeak.Core.Text;

/// <summary>
/// Motor imutável de substituição de vocabulário em passagem única (sem cascata).
/// Suporta aliases, contexto (.global / .dev), matching insensível a acentos,
/// plural opcional "-s" preservando flexão e aliases explícitos com hífen/barra/ponto.
/// </summary>
public sealed class VocabularyReplacements
{
    private sealed record Rule(
        string FoldedPattern,
        string ReplacementTerm,
        bool IsExplicitAlias,
        bool AllowPunctuatedAlias,
        bool SupportsOptionalPlural,
        int Order);

    private readonly Rule[] _rules;
    private readonly Dictionary<char, List<Rule>> _rulesByFirstChar;
    private readonly HashSet<string> _protectedLowercaseTerms;

    public VocabularyReplacements(
        IEnumerable<VocabularyEntry> entries,
        IReadOnlySet<VocabularyEntryContext>? activeContexts = null)
    {
        var contexts = activeContexts ?? new HashSet<VocabularyEntryContext>
        {
            VocabularyEntryContext.Global,
            VocabularyEntryContext.Dev
        };

        var candidates = new List<Rule>();
        var lowercaseTerms = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var order = 0;

        foreach (var entry in entries)
        {
            if (!entry.IsEnabled || entry.DeletedAt is not null || !contexts.Contains(entry.Context))
            {
                continue;
            }

            var term = entry.Term.Trim();
            if (term.Length == 0)
            {
                continue;
            }

            // Preserva termos cujo início é minúsculo (ex.: zspeak, xcodebuild, sherpa-onnx)
            // contra capitalização automática indevida no início da frase.
            if (char.IsLower(term[0]))
            {
                lowercaseTerms.Add(term);
            }

            if (entry.Aliases is not null)
            {
                foreach (var rawAlias in entry.Aliases)
                {
                    var alias = rawAlias?.Trim() ?? string.Empty;
                    if (alias.Length == 0)
                    {
                        continue;
                    }

                    var folded = FoldKey(alias);
                    if (folded.Length == 0)
                    {
                        continue;
                    }

                    candidates.Add(new Rule(
                        FoldedPattern: folded,
                        ReplacementTerm: term,
                        IsExplicitAlias: true,
                        AllowPunctuatedAlias: HasExplicitPunctuation(alias),
                        SupportsOptionalPlural: CanAcceptOptionalPlural(folded),
                        Order: order++));
                }
            }

            // Inclui o próprio termo canônico para garantir normalização de caixa/grafia
            // no Windows (onde o sherpa-onnx não executa CTC rescoring como no macOS).
            var foldedTerm = FoldKey(term);
            if (foldedTerm.Length > 0)
            {
                candidates.Add(new Rule(
                    FoldedPattern: foldedTerm,
                    ReplacementTerm: term,
                    IsExplicitAlias: false,
                    AllowPunctuatedAlias: HasExplicitPunctuation(term),
                    SupportsOptionalPlural: CanAcceptOptionalPlural(foldedTerm),
                    Order: order++));
            }
        }

        // Na mesma posição vence o padrão mais longo; em empate, alias explícito vence termo próprio,
        // seguido da ordem de cadastro.
        candidates.Sort(static (a, b) =>
        {
            var len = b.FoldedPattern.Length.CompareTo(a.FoldedPattern.Length);
            if (len != 0) return len;
            var explicitCompare = b.IsExplicitAlias.CompareTo(a.IsExplicitAlias);
            if (explicitCompare != 0) return explicitCompare;
            return a.Order.CompareTo(b.Order);
        });

        var deduped = new List<Rule>(candidates.Count);
        var seenKeys = new HashSet<string>(StringComparer.Ordinal);
        foreach (var candidate in candidates)
        {
            if (seenKeys.Add(candidate.FoldedPattern))
            {
                deduped.Add(candidate);
            }
        }

        _rules = deduped.ToArray();
        _rulesByFirstChar = new Dictionary<char, List<Rule>>();
        foreach (var rule in _rules)
        {
            var first = rule.FoldedPattern[0];
            if (!_rulesByFirstChar.TryGetValue(first, out var bucket))
            {
                bucket = new List<Rule>();
                _rulesByFirstChar[first] = bucket;
            }
            bucket.Add(rule);
        }

        _protectedLowercaseTerms = lowercaseTerms;
    }

    /// <summary>
    /// Conjunto de termos ativos que começam com letra minúscula e não devem ser capitalizados.
    /// </summary>
    public IReadOnlySet<string> ProtectedLowercaseTerms => _protectedLowercaseTerms;

    /// <summary>
    /// Aplica as substituições em passagem única sobre <paramref name="text"/>.
    /// </summary>
    public string Apply(string text)
    {
        if (string.IsNullOrEmpty(text) || _rules.Length == 0)
        {
            return text;
        }

        var (folded, origStart, origEnd) = FoldWithIndexMap(text);
        if (folded.Length == 0)
        {
            return text;
        }

        var protectedSpans = TextLiteralProtection.GetProtectedSpans(text);
        StringBuilder? output = null;
        var origCursor = 0;
        var i = 0;

        while (i < folded.Length)
        {
            // Só tenta casar no início de uma fronteira de palavra.
            if (i > 0 && IsWordChar(folded[i - 1]))
            {
                i++;
                continue;
            }

            if (!_rulesByFirstChar.TryGetValue(folded[i], out var bucket))
            {
                i++;
                continue;
            }

            Rule? matchedRule = null;
            var matchedLen = 0;
            var matchedPlural = false;

            for (var r = 0; r < bucket.Count; r++)
            {
                var rule = bucket[r];
                var patLen = rule.FoldedPattern.Length;
                if (i + patLen > folded.Length)
                {
                    continue;
                }

                if (!folded.AsSpan(i, patLen).SequenceEqual(rule.FoldedPattern.AsSpan()))
                {
                    continue;
                }

                // Tenta primeiro match exato; se não houver fronteira, testa plural opcional "-s".
                var endPos = i + patLen;
                var isPlural = false;

                if (endPos < folded.Length && IsWordChar(folded[endPos]))
                {
                    if (rule.SupportsOptionalPlural
                        && folded[endPos] == 's'
                        && (endPos + 1 == folded.Length || !IsWordChar(folded[endPos + 1])))
                    {
                        endPos += 1;
                        isPlural = true;
                    }
                    else
                    {
                        continue;
                    }
                }

                var originalMatchStart = origStart[i];
                var originalMatchEnd = origEnd[endPos - 1];
                var originalMatchLength = originalMatchEnd - originalMatchStart;

                if (TextLiteralProtection.IsBlocked(
                    protectedSpans,
                    originalMatchStart,
                    originalMatchLength,
                    allowExplicitPunctuatedAlias: rule.AllowPunctuatedAlias))
                {
                    continue;
                }

                matchedRule = rule;
                matchedLen = endPos - i;
                matchedPlural = isPlural;
                break;
            }

            if (matchedRule is null)
            {
                i++;
                continue;
            }

            var matchOrigStart = origStart[i];
            var matchOrigEnd = origEnd[i + matchedLen - 1];
            var replacement = BuildReplacement(matchedRule.ReplacementTerm, matchedPlural);

            output ??= new StringBuilder(text.Length + 16);
            output.Append(text, origCursor, matchOrigStart - origCursor);
            output.Append(replacement);
            origCursor = matchOrigEnd;
            i += matchedLen;
        }

        if (output is null)
        {
            return text;
        }

        output.Append(text, origCursor, text.Length - origCursor);
        return output.ToString();
    }

    /// <summary>
    /// Normaliza texto para chave de comparação insensível a caixa e acentos.
    /// </summary>
    public static string FoldKey(string input)
    {
        if (string.IsNullOrWhiteSpace(input))
        {
            return string.Empty;
        }

        var normalized = input.Trim().Normalize(NormalizationForm.FormD);
        var builder = new StringBuilder(normalized.Length);
        var lastWasSpace = false;

        foreach (var ch in normalized)
        {
            if (CharUnicodeInfo.GetUnicodeCategory(ch) == UnicodeCategory.NonSpacingMark)
            {
                continue;
            }

            if (char.IsWhiteSpace(ch))
            {
                if (!lastWasSpace)
                {
                    builder.Append(' ');
                    lastWasSpace = true;
                }
                continue;
            }

            lastWasSpace = false;
            builder.Append(char.ToLowerInvariant(ch));
        }

        return builder.ToString();
    }

    private static string BuildReplacement(string term, bool plural)
    {
        if (!plural || term.EndsWith("s", StringComparison.OrdinalIgnoreCase))
        {
            return term;
        }

        return term + "s";
    }

    private static bool HasExplicitPunctuation(string value) =>
        value.IndexOfAny(['-', '/', '.']) >= 0;

    private static bool CanAcceptOptionalPlural(string foldedPattern) =>
        foldedPattern.Length >= 3
        && !foldedPattern.EndsWith('s')
        && char.IsLetter(foldedPattern[^1]);

    private static bool IsWordChar(char ch) =>
        char.IsLetterOrDigit(ch) || ch == '_';

    /// <summary>
    /// Constrói versão dobrada (sem acentos, minúscula) mantendo o mapeamento exato
    /// para os índices UTF-16 da string original, sem alterar caracteres fora do match.
    /// </summary>
    private static (string Folded, int[] OrigStart, int[] OrigEnd) FoldWithIndexMap(string text)
    {
        var foldedChars = new List<char>(text.Length);
        var starts = new List<int>(text.Length);
        var ends = new List<int>(text.Length);

        for (var idx = 0; idx < text.Length; idx++)
        {
            var ch = text[idx];
            var category = CharUnicodeInfo.GetUnicodeCategory(ch);
            if (category == UnicodeCategory.NonSpacingMark)
            {
                // Anexa marca combinante já decomposta ao último caractere base emitido.
                if (ends.Count > 0)
                {
                    ends[^1] = idx + 1;
                }
                continue;
            }

            var decomposed = ch.ToString().Normalize(NormalizationForm.FormD);
            foreach (var d in decomposed)
            {
                if (CharUnicodeInfo.GetUnicodeCategory(d) == UnicodeCategory.NonSpacingMark)
                {
                    continue;
                }

                foldedChars.Add(char.ToLowerInvariant(d));
                starts.Add(idx);
                ends.Add(idx + 1);
            }
        }

        return (new string(foldedChars.ToArray()), starts.ToArray(), ends.ToArray());
    }
}
