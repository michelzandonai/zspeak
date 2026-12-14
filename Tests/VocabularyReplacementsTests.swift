import Foundation
import Testing
@testable import zspeak

@Suite("VocabularyReplacements - fidelidade e passagem única")
struct VocabularyReplacementsTests {
    @Test("O índice latino e o plano Unicode preservam texto, acentos, prioridades, plurais e ranges")
    func indexedMatchesAgreeWithUnicodePlan() {
        let entries = [
            VocabularyEntry(term: "merge request", aliases: ["médio request"]),
            VocabularyEntry(term: "mesclagens", aliases: ["medio requests"]),
            VocabularyEntry(term: "Codex", aliases: ["códex"]),
            VocabularyEntry(term: "zspeak", aliases: ["z-speak", "z speak"]),
            VocabularyEntry(term: "ANT", aliases: ["z"]),
            VocabularyEntry(term: "Coffee", aliases: ["cafe"]),
            VocabularyEntry(term: "Colisão", aliases: ["CAFÉ"]),
            VocabularyEntry(term: "C++", aliases: ["c++"]),
            VocabularyEntry(term: "Crédito", aliases: ["cartão"]),
            VocabularyEntry(term: "prévia", aliases: ["preview"]),
            VocabularyEntry(term: "atalho", aliases: ["tecla"], context: .dev)
        ]
        let inputs = [
            "MÉDIO REQUEST médio requests medio requests. MEDIO REQUESTS.",
            "Cartão cartao CAFÉ CAFÉs. cafe cafes COdEX, z-speak z speak z!",
            "préviews previews PREVIEWS café Café café. c++ C++ C++x",
            "z-speak.dev foo_z-speak foo.cafe www.cafe.com --cafe ./cafe cafe-z cafe",
            "cafe\u{301} 🧑🏽‍💻 CAFÉ café MÉDIO REQUESTS, `cafe` https://cafe.app",
            "Алиас CAFÉ. café & c++ — コード. z SPEAK",
            "tecla TECLAS! cartão? 1cartão cartão2 _cartão cartão_",
        ]
        for plural in [true, false] {
            for categories: Set<VocabularyEntryContext> in [[.global], [.global, .dev]] {
                let indexed = VocabularyReplacements(entries: entries, categories: categories, matchPluralSuffix: plural)
                let reference = VocabularyReplacements(
                    entries: entries, categories: categories, matchPluralSuffix: plural, useLatinIndex: false
                )
                for input in inputs {
                    let current = indexed.applyWithMetadata(to: input)
                    let expected = reference.applyWithMetadata(to: input)
                    #expect(current == expected, "Divergência no texto \(input)")
                    #expect(current.text.utf8.elementsEqual(expected.text.utf8))
                }
            }
        }
    }

    @Test("Corpus reproduz falhas antigas e exige as saídas corrigidas")
    func regressionCorpus() {
        for row in TextPostProcessingRegressionCorpus.vocabulary {
            let baseline = VocabularyReplacementReference(entries: row.entries).apply(to: row.input)
            // No modo exato (sem dobra de acentos), reproduz o corpus histórico 1:1.
            let actual = VocabularyReplacements(
                entries: row.entries,
                diacriticInsensitive: false,
                matchPluralSuffix: false
            ).apply(to: row.input)
            #expect(baseline != row.expected, "\(row.name) precisa reproduzir o defeito anterior")
            #expect(actual == row.expected, "\(row.name): \(actual)")
        }
    }

    @Test("Alias longo vence na mesma posição e colisões respeitam ordem cadastrada")
    func priorityAndConflicts() {
        let entries = [
            VocabularyEntry(term: "short", aliases: ["foo"]),
            VocabularyEntry(term: "long", aliases: ["foo bar"]),
            VocabularyEntry(term: "ignored", aliases: ["FOO BAR"])
        ]
        #expect(VocabularyReplacements(entries: entries).apply(to: "foo bar foo") == "long short")
    }

    @Test("Aliases sobrepostos usam o primeiro início e não reinterpretam o resultado")
    func overlappingAliases() {
        let entries = [
            VocabularyEntry(term: "first", aliases: ["foo bar"]),
            VocabularyEntry(term: "second", aliases: ["bar baz qux"])
        ]
        #expect(VocabularyReplacements(entries: entries).apply(to: "foo bar baz qux") == "first baz qux")
    }

    @Test("Símbolos e templates são literais, inclusive barras e cifrões")
    func literalSymbols() {
        let entries = [
            VocabularyEntry(term: ".NET", aliases: [".net"]),
            VocabularyEntry(term: "C++", aliases: ["c++"]),
            VocabularyEntry(term: "$1\\path", aliases: ["dollar path"]),
            VocabularyEntry(term: "@State", aliases: ["@state"])
        ]
        let input = "🧑🏽‍💻 .net, c++, dollar path @state c++x test_net"
        let expected = "🧑🏽‍💻 .NET, C++, $1\\path @State c++x test_net"
        #expect(VocabularyReplacements(entries: entries).apply(to: input) == expected)
    }

    @Test("Aliases em prosa funcionam e preservam os mesmos tokens dentro de código")
    func preservesTechnicalLiterals() {
        let plan = VocabularyReplacements(entries: [VocabularyEntry(term: "Codex", aliases: ["códex"])])
        let input = "`códex` https://códex.exemplo.com ./códex --códex=a códex, 😀 códex"
        #expect(plan.apply(to: input) == "`códex` https://códex.exemplo.com ./códex --códex=a Codex, 😀 Codex")
    }

    @Test("Case folding e acentos não alteram bytes fora dos matches")
    func unicodeBytesAndCaseFolding() {
        let entries = [VocabularyEntry(term: "Street", aliases: ["straße"]),
                       VocabularyEntry(term: "Codex", aliases: ["co\u{301}dex"])]
        let input = "cafe\u{301}\tSTRASSE\nCÓDEX 🧑🏽‍💻"
        let expected = "cafe\u{301}\tStreet\nCodex 🧑🏽‍💻"
        let output = VocabularyReplacements(entries: entries).apply(to: input)
        #expect(output.utf8.elementsEqual(expected.utf8))
    }

    @Test("Exclusões de composição Unicode preservam o alias original e suas formas canônicas")
    func unicodeCompositionExclusions() {
        for alias in ["\u{0958}", "\u{1F71}"] {
            let entries = [VocabularyEntry(term: "Matched", aliases: [alias])]
            let plan = VocabularyReplacements(entries: entries)
            for input in [alias, alias.uppercased(), alias.lowercased(),
                          alias.precomposedStringWithCanonicalMapping,
                          alias.decomposedStringWithCanonicalMapping] {
                #expect(plan.apply(to: input) == "Matched")
            }
            // A deduplicação canônica não pode apagar a forma original
            // explicitamente cadastrada depois da forma normalizada.
            let normalized = alias.decomposedStringWithCanonicalMapping
            let duplicated = [VocabularyEntry(term: "First", aliases: [normalized]),
                              VocabularyEntry(term: "Second", aliases: [alias])]
            let duplicatedPlan = VocabularyReplacements(entries: duplicated)
            #expect(duplicatedPlan.apply(to: alias) == "First")
            #expect(duplicatedPlan.apply(to: normalized) == "First")
        }
    }

    @Test("Case folding ICU preserva matches e prioridade quando Foundation diverge")
    func unicodeCaseFoldingPriority() {
        for scalar in 0x1C80...0x1C88 {
            let alias = String(Unicode.Scalar(scalar)!)
            let uppercase = alias.uppercased()
            let entries = [VocabularyEntry(term: "First", aliases: [alias])]
            #expect(VocabularyReplacements(entries: entries).apply(to: uppercase) == "First")
            for aliases in [[alias, uppercase.lowercased()], [uppercase.lowercased(), alias]] {
                let colliding = [VocabularyEntry(term: "First", aliases: [aliases[0]]),
                                 VocabularyEntry(term: "Second", aliases: [aliases[1]])]
                let plan = VocabularyReplacements(entries: colliding)
                for input in [alias, uppercase, uppercase.lowercased()] {
                    #expect(plan.apply(to: input) == "First")
                }
            }
        }
        let distinct = [VocabularyEntry(term: "Dotless", aliases: ["ı"]),
                        VocabularyEntry(term: "Latin", aliases: ["i"])]
        #expect(VocabularyReplacements(entries: distinct).apply(to: "I ı") == "Latin Dotless")
    }

    @Test("Planos vazios, desabilitados ou fora da categoria preservam texto")
    func emptyAndFilteredPlans() {
        let entries = [VocabularyEntry(term: "one", aliases: ["foo"], isEnabled: false),
                       VocabularyEntry(term: "two", aliases: ["bar"], context: .dev),
                       VocabularyEntry(term: " ", aliases: ["baz"]),
                       VocabularyEntry(term: "three", aliases: [" ", ""])]
        #expect(VocabularyReplacements(entries: []).apply(to: "foo bar baz") == "foo bar baz")
        #expect(VocabularyReplacements(entries: entries, categories: [.global]).apply(to: "foo bar baz") == "foo bar baz")
        #expect(VocabularyReplacements(entries: entries).apply(to: "") == "")
    }

    @Test("Aliases explícitos com hífen, barra ou ponto substituem fora de literais estritos")
    func explicitPunctuatedAliasesWorkOutsideStrictLiterals() {
        let entries = [
            VocabularyEntry(term: "zspeak", aliases: ["z-speak"]),
            VocabularyEntry(term: "Antigravity", aliases: ["anti-gravity"]),
            VocabularyEntry(term: "CI/CD", aliases: ["ci/cd"]),
            VocabularyEntry(term: "Package.swift", aliases: ["package.swift"]),
        ]
        let plan = VocabularyReplacements(entries: entries)

        let prose = "Testar z-speak: abrir anti-gravity com ci/cd em package.swift"
        #expect(plan.apply(to: prose) == "Testar zspeak: abrir Antigravity com CI/CD em Package.swift")

        // Literais técnicos estritos (code, URL, path, flag, snake_case) e sub-matches continuam protegidos
        let protected = "`z-speak` https://z-speak.dev ./z-speak --z-speak foo_z-speak a-z-speak"
        #expect(plan.apply(to: protected) == protected)
    }

    @Test("Matching diacritic-insensitive e plural opcional -s preservam flexão sem marca solta")
    func diacriticInsensitiveAndPluralMatching() {
        let entries = [
            VocabularyEntry(term: "merge request", aliases: ["médio request"]),
            VocabularyEntry(term: "Codex", aliases: ["códex"]),
            VocabularyEntry(term: "Coffee", aliases: ["cafe"]),
        ]
        let plan = VocabularyReplacements(entries: entries)

        #expect(plan.apply(to: "abrir medio request e médio request") == "abrir merge request e merge request")
        #expect(plan.apply(to: "revisar dois medio requests e MÉDIO REQUESTS") == "revisar dois merge requests e merge requests")
        #expect(plan.apply(to: "usar codex e códex") == "usar Codex e Codex")
        // Combining mark decomposto é consumido junto com a letra (sem acento solto)
        #expect(plan.apply(to: "cafe\u{301} cafe") == "Coffee Coffee")
    }

    @Test("applyWithMetadata expõe ranges e termos substituídos para proteger a capitalização")
    func applyWithMetadataProtectsReplacedCasing() {
        let entries = [
            VocabularyEntry(term: "zspeak", aliases: ["z-speak"]),
            VocabularyEntry(term: "macOS", aliases: ["mac os"]),
        ]
        let outcome = VocabularyReplacements(entries: entries).applyWithMetadata(to: "z-speak roda bem. mac os também.")
        #expect(outcome.text == "zspeak roda bem. macOS também.")
        #expect(outcome.replacedTerms == ["zspeak", "macOS"])
        #expect(outcome.replacedRanges.count == 2)

        let normalized = PTBRTextNormalizer.normalize(
            outcome.text,
            options: .init(
                convertNumbers: false,
                capitalizeSentences: true,
                protectedRanges: outcome.replacedRanges,
                protectedTokens: outcome.replacedTerms
            )
        )
        #expect(normalized == "zspeak roda bem. macOS também.")
    }
}
