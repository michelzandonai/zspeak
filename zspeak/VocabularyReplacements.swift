import Foundation

/// Plano imutável para aliases literais. Uma passagem sobre o texto original
/// impede que um termo recém-inserido vire alias de outra entrada.
struct VocabularyReplacements {

    /// Resultado de uma passagem de substituição com os ranges e termos inseridos,
    /// permitindo que `PTBRTextNormalizer.capitalizeSentenceStarts` preserve o casing
    /// de termos substituídos (ex.: `zspeak`, `macOS`, `xcodebuild`, `topP`).
    struct ReplacementOutcome: Equatable, Sendable {
        let text: String
        let replacedRanges: [NSRange]
        let replacedTerms: Set<String>
    }

    private struct Replacement {
        let term: String
        let priority: Int
        let allowsInlinePunctuation: Bool
        let allowsPluralSuffix: Bool
    }

    private struct ResolvedMatch {
        let outputText: String
        let allowsInlinePunctuation: Bool
    }

    private static let posixLocale = Locale(identifier: "en_US_POSIX")
    private static let inlinePunctuationCharacters = CharacterSet(charactersIn: "-/.")

    private let diacriticInsensitive: Bool
    private let matchPluralSuffix: Bool
    private let regex: NSRegularExpression?
    private let termsByAlias: [String: Replacement]
    private let unicodeRules: [(regex: NSRegularExpression, replacement: Replacement)]
    private let fallbackPatterns: [(pattern: String, replacement: Replacement)]

    init(
        entries: [VocabularyEntry],
        categories: Set<VocabularyEntryContext> = Set(VocabularyEntryContext.allCases),
        diacriticInsensitive: Bool = true,
        matchPluralSuffix: Bool = true
    ) {
        self.diacriticInsensitive = diacriticInsensitive
        self.matchPluralSuffix = matchPluralSuffix

        var pairs: [(alias: String, term: String, length: Int, order: Int)] = []
        for entry in entries where entry.isEnabled && categories.contains(entry.context) {
            let term = entry.term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty else { continue }
            for alias in entry.aliases {
                let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                pairs.append((trimmed, term, trimmed.count, pairs.count))
            }
        }
        // Na mesma posição vence o alias mais longo; em empate, a ordem da
        // lista. A varredura continua após o match sem reprocessar seu resultado.
        pairs.sort { $0.length == $1.length ? $0.order < $1.order : $0.length > $1.length }
        var replacements: [String: Replacement] = [:]
        var alternatives: [String] = []
        var seenPatterns: Set<Data> = []
        var unicodeRules: [(regex: NSRegularExpression, replacement: Replacement)] = []
        var fallbackPatterns: [(pattern: String, replacement: Replacement)] = []

        for (priority, pair) in pairs.enumerated() {
            let key = Self.lookupKey(pair.alias, diacriticInsensitive: diacriticInsensitive)
            let allowsPunct = pair.alias.rangeOfCharacter(from: Self.inlinePunctuationCharacters) != nil
            let allowsPlural = matchPluralSuffix && Self.canTakePluralSuffix(alias: pair.alias, term: pair.term)
            let replacement = replacements[key] ?? Replacement(
                term: pair.term,
                priority: priority,
                allowsInlinePunctuation: allowsPunct,
                allowsPluralSuffix: allowsPlural
            )
            replacements[key] = replacement
            // Formas canonicamente equivalentes podem ter bytes originais
            // distintos que o ICU não casa entre si. Preserva cada padrão
            // cadastrado, mas mantém o primeiro termo como vencedor da chave.
            let basePattern = Self.literalPattern(for: pair.alias, diacriticInsensitive: diacriticInsensitive)
            let pattern = allowsPlural ? "(?:\(basePattern))s?" : basePattern
            if seenPatterns.insert(Data(pattern.utf8)).inserted {
                alternatives.append(pattern)
                let anchored = "\\A(?:\(pattern))\\z"
                fallbackPatterns.append((anchored, replacement))
                // `unicodeRules` alimenta apenas `lookupExactReplacement`: usa `basePattern`
                // sem o `s?` opcional para não engolir o sufixo plural antes de `resolveReplacement`.
                let exactAnchored = "\\A(?:\(basePattern))\\z"
                if !pair.alias.utf8.allSatisfy({ $0 < 128 }),
                   let individual = try? NSRegularExpression(pattern: exactAnchored, options: [.caseInsensitive]) {
                    unicodeRules.append((individual, replacement))
                }
            }
        }
        termsByAlias = replacements
        self.unicodeRules = unicodeRules
        self.fallbackPatterns = fallbackPatterns
        guard !alternatives.isEmpty else {
            regex = nil
            return
        }

        // Marcas combinantes e conectores também pertencem à palavra:
        // "cafe" não pode cortar "cafe\u{301}", nem "posh" cortar "posh_name".
        let pattern = "(?<![\\p{L}\\p{N}\\p{M}\\p{Pc}])(?:\(alternatives.joined(separator: "|")))(?![\\p{L}\\p{N}\\p{M}\\p{Pc}])"
        regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    func apply(to text: String) -> String {
        applyWithMetadata(to: text).text
    }

    func applyWithMetadata(to text: String) -> ReplacementOutcome {
        guard !text.isEmpty, let regex else {
            return ReplacementOutcome(text: text, replacedRanges: [], replacedTerms: [])
        }
        let original = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: original.length))
        guard !matches.isEmpty else {
            return ReplacementOutcome(text: text, replacedRanges: [], replacedTerms: [])
        }

        var result = ""
        result.reserveCapacity(text.utf8.count)
        var resultUTF16Length = 0
        var replacedRanges: [NSRange] = []
        var replacedTerms: Set<String> = []
        var cursor = 0

        let strictLiterals = TextLiteralProtection.strictTechnicalRanges(in: text)
        let allLiterals = TextLiteralProtection.ranges(in: text)
        var strictIndex = 0
        var literalIndex = 0

        for match in matches {
            // 1. Nunca substitui dentro de literais técnicos estritos
            // (code fences, inline code, URLs, paths explícitos, flags e snake_case).
            while strictIndex < strictLiterals.count, NSMaxRange(strictLiterals[strictIndex]) <= match.range.location {
                strictIndex += 1
            }
            if strictIndex < strictLiterals.count, strictLiterals[strictIndex].location < NSMaxRange(match.range) {
                continue
            }

            let alias = original.substring(with: match.range)
            guard let resolved = resolveReplacement(for: alias) else { continue }

            // 2. Para compostos com hífen/barra/ponto fora de literais estritos
            // (ex.: `z-speak`, `anti-gravity`, `ci/cd`), só permite quando o alias
            // cadastrado contém explicitamente `-`/`/`/`.` e casa o token inteiro.
            while literalIndex < allLiterals.count, NSMaxRange(allLiterals[literalIndex]) <= match.range.location {
                literalIndex += 1
            }
            if literalIndex < allLiterals.count, allLiterals[literalIndex].location < NSMaxRange(match.range) {
                let overlapped = allLiterals[literalIndex]
                guard resolved.allowsInlinePunctuation, NSEqualRanges(match.range, overlapped) else {
                    continue
                }
            }

            let prefix = original.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            result += prefix
            resultUTF16Length += (prefix as NSString).length

            let insertedLength = (resolved.outputText as NSString).length
            replacedRanges.append(NSRange(location: resultUTF16Length, length: insertedLength))
            replacedTerms.insert(resolved.outputText)
            result += resolved.outputText
            resultUTF16Length += insertedLength
            cursor = NSMaxRange(match.range)
        }
        result += original.substring(from: cursor)
        return ReplacementOutcome(
            text: result,
            replacedRanges: replacedRanges,
            replacedTerms: replacedTerms
        )
    }

    private func resolveReplacement(for matchedAlias: String) -> ResolvedMatch? {
        if let exact = lookupExactReplacement(for: matchedAlias) {
            return ResolvedMatch(
                outputText: exact.term,
                allowsInlinePunctuation: exact.allowsInlinePunctuation
            )
        }

        // Suporte a plural opcional `-s` preservando flexão:
        // ex.: alias "medio request" -> "merge request" casa "médio requests" -> "merge requests".
        if matchPluralSuffix,
           let last = matchedAlias.last,
           last == "s" || last == "S",
           matchedAlias.count >= 5 {
            let singular = String(matchedAlias.dropLast())
            if let base = lookupExactReplacement(for: singular), base.allowsPluralSuffix {
                return ResolvedMatch(
                    outputText: base.term + "s",
                    allowsInlinePunctuation: base.allowsInlinePunctuation
                )
            }
        }

        // Caminho raro: resolve via fallback ICU quando Foundation diverge.
        let range = NSRange(location: 0, length: (matchedAlias as NSString).length)
        for rule in fallbackPatterns {
            guard let regex = try? NSRegularExpression(pattern: rule.pattern, options: [.caseInsensitive]),
                  regex.firstMatch(in: matchedAlias, range: range) != nil else { continue }
            let isPlural = rule.replacement.allowsPluralSuffix
                && (matchedAlias.last == "s" || matchedAlias.last == "S")
                && lookupExactReplacement(for: matchedAlias) == nil
            return ResolvedMatch(
                outputText: isPlural ? rule.replacement.term + "s" : rule.replacement.term,
                allowsInlinePunctuation: rule.replacement.allowsInlinePunctuation
            )
        }
        return nil
    }

    private func lookupExactReplacement(for alias: String) -> Replacement? {
        let cached = termsByAlias[Self.lookupKey(alias, diacriticInsensitive: diacriticInsensitive)]
        if !unicodeRules.isEmpty {
            let range = NSRange(location: 0, length: (alias as NSString).length)
            // Foundation e ICU divergem em algumas letras Unicode. Confere as
            // regras não ASCII anteriores à chave encontrada: um simples fallback
            // em cache miss perderia a prioridade em colisões como ᲀ / в / В.
            for rule in unicodeRules where rule.replacement.priority < (cached?.priority ?? Int.max) {
                if rule.regex.firstMatch(in: alias, range: range) != nil {
                    return rule.replacement
                }
            }
        }
        return cached
    }

    private static func canTakePluralSuffix(alias: String, term: String) -> Bool {
        guard alias.count >= 4 else { return false }
        guard let aliasLast = alias.last, aliasLast.isLetter,
              let termLast = term.last, termLast.isLetter else { return false }
        let blockedEndings: Set<Character> = ["s", "S", "x", "X", "z", "Z"]
        guard !blockedEndings.contains(aliasLast), !blockedEndings.contains(termLast) else {
            return false
        }
        let lastWord = alias.split(whereSeparator: { $0.isWhitespace }).last ?? Substring(alias)
        return lastWord.count >= 3
    }

    /// Case folding Unicode (com dobra opcional de diacríticos).
    private static func lookupKey(_ alias: String, diacriticInsensitive: Bool) -> String {
        let options: String.CompareOptions = diacriticInsensitive
            ? [.caseInsensitive, .diacriticInsensitive]
            : [.caseInsensitive]
        return alias.folding(options: options, locale: posixLocale)
            .precomposedStringWithCanonicalMapping
    }

    /// Padrão literal por caractere: quando `diacriticInsensitive` está ativo,
    /// letras latinas com diacríticos comuns casam formas acentuadas/sem acento
    /// e compostas/decompostas sem deixar marcas combinantes soltas.
    private static func literalPattern(for alias: String, diacriticInsensitive: Bool) -> String {
        if !diacriticInsensitive && alias.utf8.allSatisfy({ $0 < 128 }) {
            return NSRegularExpression.escapedPattern(for: alias)
        }
        return alias.map { character -> String in
            let original = String(character)
            if diacriticInsensitive {
                let folded = original.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: posixLocale)
                if let diacriticClass = latinDiacriticClass(forFolded: folded) {
                    return diacriticClass
                }
            }
            if original.utf8.allSatisfy({ $0 < 128 }) {
                return NSRegularExpression.escapedPattern(for: original)
            }
            let composed = original.precomposedStringWithCanonicalMapping
            let decomposed = original.decomposedStringWithCanonicalMapping
            var seen: Set<Data> = []
            let variants = [original, composed, decomposed].filter {
                seen.insert(Data($0.utf8)).inserted
            }.map { NSRegularExpression.escapedPattern(for: $0) }
            // Algumas letras (ex.: क़) são excluídas da recomposição Unicode:
            // NFC e NFD perdem os bytes originais, que ainda precisam casar.
            return variants.count == 1 ? variants[0] : "(?:\(variants.joined(separator: "|")))"
        }.joined()
    }

    private static func latinDiacriticClass(forFolded base: String) -> String? {
        switch base {
        case "a": return "[aàáâãäå]\\p{Mn}*"
        case "e": return "[eèéêë]\\p{Mn}*"
        case "i": return "[iìíîï]\\p{Mn}*"
        case "o": return "[oòóôõö]\\p{Mn}*"
        case "u": return "[uùúûü]\\p{Mn}*"
        case "c": return "[cç]\\p{Mn}*"
        case "n": return "[nñ]\\p{Mn}*"
        case "y": return "[yýÿ]\\p{Mn}*"
        default: return nil
        }
    }
}
