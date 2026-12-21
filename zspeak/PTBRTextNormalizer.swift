import Foundation

/// Configuração do pós-processamento de texto (ITN + capitalização).
/// Persistida em UserDefaults:
///   defaults write com.zspeak.app textNormalizationEnabled -bool false
enum TextNormalizationSettings {
    static let enabledKey = "textNormalizationEnabled"

    static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: enabledKey) != nil else { return true }
        return defaults.bool(forKey: enabledKey)
    }
}

/// Inverse Text Normalization (ITN) determinística para PT-BR.
///
/// Converte números falados em forma escrita — o Parakeet devolve "oito mil e
/// oitenta" onde o dev quer "8080". Regras de PRECISÃO primeiro: converte
/// apenas quando a composição por extenso é inequivocamente um número ditado;
/// prosa natural ("dois amigos", "te falei mil vezes") fica intacta.
///
/// Regras:
/// - Composições multi-palavra ("vinte e três", "dois mil e vinte e seis",
///   "cento e cinquenta") sempre convertem → "23", "2026", "150".
/// - Palavra única converte só quando é número "forte": 10–19, dezenas
///   (vinte…noventa) e centenas exatas (duzentos…novecentos). Unidades (0–9),
///   "cem", "mil" e "milhão" isoladas NÃO convertem — uso retórico comum.
/// - Contextos destravam a conversão de palavras fracas:
///   · "<n> por cento"      → "N%"       (inclui "cem por cento" → "100%")
///   · "<n> vírgula <n...>" → "N,M"      ("três vírgula quatorze" → "3,14")
///   · "<n 1..31> de <mês>" → "N de mês" ("três de julho" → "3 de julho")
/// - Milhões/bilhões exatos ficam na forma mista padrão: "2 milhões".
/// - Capitalização de início de frase é OPCIONAL (desligada quando o destino é
///   app de dev — "git status" não pode virar "Git status" no terminal).
enum PTBRTextNormalizer {

    struct Options {
        var convertNumbers = true
        var capitalizeSentences = false
        var cleanSpeechArtifacts = true
        /// Ranges protegidos (em UTF-16 sobre o texto de entrada) para não sofrerem
        /// capitalização (ex.: spans substituídos pelo `VocabularyStore`).
        var protectedRanges: [NSRange] = []
        /// Tokens cujo casing inicial deve ser preservado em `capitalizeSentenceStarts`
        /// (ex.: termos lowercase/mixed-case do vocabulário customizado).
        var protectedTokens: Set<String> = []

        init(
            convertNumbers: Bool = true,
            capitalizeSentences: Bool = false,
            cleanSpeechArtifacts: Bool = true,
            protectedRanges: [NSRange] = [],
            protectedTokens: Set<String> = []
        ) {
            self.convertNumbers = convertNumbers
            self.capitalizeSentences = capitalizeSentences
            self.cleanSpeechArtifacts = cleanSpeechArtifacts
            self.protectedRanges = protectedRanges
            self.protectedTokens = protectedTokens
        }
    }

    static func normalize(_ text: String, options: Options = Options()) -> String {
        guard !text.isEmpty else { return text }

        // Extrai tokens dos ranges protegidos antes de transformações que possam
        // alterar o tamanho da string, preservando a proteção até a capitalização.
        var effectiveProtectedTokens = options.protectedTokens
        if !options.protectedRanges.isEmpty {
            let ns = text as NSString
            for range in options.protectedRanges
            where range.location >= 0 && NSMaxRange(range) <= ns.length {
                let snippet = ns.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
                if !snippet.isEmpty {
                    effectiveProtectedTokens.insert(snippet)
                }
            }
        }

        var result = text
        if options.cleanSpeechArtifacts {
            result = cleanDeterministicArtifacts(in: result)
        }
        if options.convertNumbers {
            result = convertSpokenNumbers(in: result)
        }
        if options.capitalizeSentences {
            let validRanges = (result == text) ? options.protectedRanges : []
            result = capitalizeSentenceStarts(
                in: result,
                protectedRanges: validRanges,
                protectedTokens: effectiveProtectedTokens
            )
        }
        return result
    }

    // MARK: - Limpeza determinística instantânea

    private static let spuriousPeriodStutterMid = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}])(o|a|os|as|no|na|nos|nas|de|do|da|dos|das|em|para|pra|com|que|um|uma|por|ao|aos|e)\.[ \t]+\1(?:\.(?=[ \t]+[\p{L}\p{N}]))?(?![\p{L}\p{N}])"#,
        options: .caseInsensitive
    )
    private static let spuriousPeriodStutterEnd = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}])(o|a|os|as|no|na|nos|nas|de|do|da|dos|das|em|para|pra|com|que|um|uma|por|ao|aos|e)\.[ \t]+\1\.(?=[ \t]*\z)"#,
        options: .caseInsensitive
    )
    private static let repeatedFunctionWord = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}])(a|o|as|os|de|do|da|dos|das|em|no|na|nos|nas|para|pra|pro|com|por|que|se|um|uma|e|ou|mas|eu|ele|ela|isso|esse|essa|aqui|ao|aos)[ \t]+\1(?![\p{L}\p{N}])"#,
        options: .caseInsensitive
    )
    private static let malformedPunctuationRules: [(regex: NSRegularExpression, template: String)] = [
        (try! NSRegularExpression(pattern: #"[ \t]+([,.;!?])"#), "$1"),
        (try! NSRegularExpression(pattern: #"[ \t]+:(?![()/\-DPp])"#), ":"),
        (try! NSRegularExpression(pattern: #",[ \t]*,+"#), ","),
        (try! NSRegularExpression(pattern: #"\.+\?"#), "?"),
        (try! NSRegularExpression(pattern: #"\?\."#), "?"),
        (try! NSRegularExpression(pattern: #"\.+!"#), "!"),
        (try! NSRegularExpression(pattern: #"!\."#), "!"),
        (try! NSRegularExpression(pattern: #",[ \t]*\?"#), "?"),
        (try! NSRegularExpression(pattern: #",[ \t]*!"#), "!"),
        (try! NSRegularExpression(pattern: #",\."#), "."),
        (try! NSRegularExpression(pattern: #"\.,"#), ","),
        (try! NSRegularExpression(pattern: #"(?<!\.)\.\.(?!\.)"#), "."),
    ]
    private static let feminineArticlePI = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}])(a|na|da|uma|pela|essa|esta|aquela|sua|nossa)[ \t]+pi(?![\p{L}\p{N}])"#,
        options: .caseInsensitive
    )
    private static let vmcpAcronym = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}])vmcp(?![\p{L}\p{N}])"#,
        options: .caseInsensitive
    )
    private static let anchoredDeAI = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}])([Pp]arte|[Cc]entral|[Mm]odelo|[Mm]odelos|[Aa]gente|[Aa]gentes|[Ff]erramenta|[Ff]erramentas|[Cc]amada|[Ss]erviço|[Ss]erviços|[Rr]ecurso|[Rr]ecursos)[ \t]+de[ \t]+A(?![\p{L}\p{N}])"#
    )

    /// Limpeza determinística sem latência aplicada fora de literais técnicos:
    /// gaguejos literais (`A A`, `de de`, `o. O`, `no. No.`), pontuação malformada
    /// (`.?`, `?.`, `..`) e siglas curtas com artigo (`a/na PI` → `API`, `VMCP` → `via MCP`,
    /// `parte/central de A` → `parte/central de IA`).
    static func cleanDeterministicArtifacts(in text: String) -> String {
        guard !text.isEmpty else { return text }

        let literals = TextLiteralProtection.ranges(in: text)
        if literals.isEmpty {
            return cleanPlainSegment(text)
        }

        var output = ""
        output.reserveCapacity(text.count)
        var start = text.startIndex
        for literal in literals {
            guard let range = Range(literal, in: text) else { continue }
            if start < range.lowerBound {
                output += cleanPlainSegment(String(text[start..<range.lowerBound]))
            }
            output += text[range]
            start = range.upperBound
        }
        if start < text.endIndex {
            output += cleanPlainSegment(String(text[start...]))
        }
        return output
    }

    private static func cleanPlainSegment(_ segment: String) -> String {
        guard !segment.isEmpty else { return segment }
        var s = segment

        // 1. Gaguejos com ponto espúrio (`o. O`, `no. No.`).
        s = replaceAll(in: s, regex: spuriousPeriodStutterMid, template: "$1")
        s = replaceAll(in: s, regex: spuriousPeriodStutterEnd, template: "$1.")

        // 2. Gaguejos literais de palavras funcionais (`A A`, `de de`, `do do`, `para para`, `nos nos`).
        for _ in 0..<2 {
            let next = replaceAll(in: s, regex: repeatedFunctionWord, template: "$1")
            if next == s { break }
            s = next
        }

        // 3. Pontuação malformada (`.?`, `?.`, `.!`, `..`).
        for rule in malformedPunctuationRules {
            s = replaceAll(in: s, regex: rule.regex, template: rule.template)
        }

        // 4. Siglas curtas comprovadas em PT-BR (`a/na PI`, `VMCP`, `parte/central de A`).
        s = replaceAll(in: s, regex: feminineArticlePI, template: "$1 API")
        s = replaceAll(in: s, regex: vmcpAcronym, template: "via MCP")
        s = replaceAll(in: s, regex: anchoredDeAI, template: "$1 de IA")

        return s
    }

    private static func replaceAll(in text: String, regex: NSRegularExpression, template: String) -> String {
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    // MARK: - Léxico numérico

    private enum NumberWordKind {
        case unit(Int)         // um..nove (e zero)
        case teen(Int)         // dez..dezenove
        case ten(Int)          // vinte..noventa
        case hundredExact      // cem (terminal, não compõe com "e")
        case hundred(Int)      // cento, duzentos..novecentos
        case scale(Int)        // mil, milhão, bilhão
    }

    private static let numberWords: [String: NumberWordKind] = [
        "zero": .unit(0),
        "um": .unit(1), "uma": .unit(1),
        "dois": .unit(2), "duas": .unit(2),
        "tres": .unit(3), "três": .unit(3),
        "quatro": .unit(4), "cinco": .unit(5), "seis": .unit(6),
        "sete": .unit(7), "oito": .unit(8), "nove": .unit(9),
        "dez": .teen(10), "onze": .teen(11), "doze": .teen(12), "treze": .teen(13),
        "quatorze": .teen(14), "catorze": .teen(14), "quinze": .teen(15),
        "dezesseis": .teen(16), "dezessete": .teen(17), "dezoito": .teen(18),
        "dezenove": .teen(19),
        "vinte": .ten(20), "trinta": .ten(30), "quarenta": .ten(40),
        "cinquenta": .ten(50), "sessenta": .ten(60), "setenta": .ten(70),
        "oitenta": .ten(80), "noventa": .ten(90),
        "cem": .hundredExact,
        "cento": .hundred(100),
        "duzentos": .hundred(200), "duzentas": .hundred(200),
        "trezentos": .hundred(300), "trezentas": .hundred(300),
        "quatrocentos": .hundred(400), "quatrocentas": .hundred(400),
        "quinhentos": .hundred(500), "quinhentas": .hundred(500),
        "seiscentos": .hundred(600), "seiscentas": .hundred(600),
        "setecentos": .hundred(700), "setecentas": .hundred(700),
        "oitocentos": .hundred(800), "oitocentas": .hundred(800),
        "novecentos": .hundred(900), "novecentas": .hundred(900),
        "mil": .scale(1_000),
        "milhao": .scale(1_000_000), "milhão": .scale(1_000_000),
        "milhoes": .scale(1_000_000), "milhões": .scale(1_000_000),
        "bilhao": .scale(1_000_000_000), "bilhão": .scale(1_000_000_000),
        "bilhoes": .scale(1_000_000_000), "bilhões": .scale(1_000_000_000),
    ]

    private static let monthNames: Set<String> = [
        "janeiro", "fevereiro", "março", "marco", "abril", "maio", "junho",
        "julho", "agosto", "setembro", "outubro", "novembro", "dezembro",
    ]

    // MARK: - Tokenização

    private struct Token {
        let text: String
        let isWord: Bool  // letras/dígitos (inclui acentos); resto é separador
    }

    private static func tokenize(_ text: Substring) -> [Token] {
        var tokens: [Token] = []
        var current = ""
        var currentIsWord: Bool?

        for char in text {
            let isWord = char.isLetter || char.isNumber
            if currentIsWord == isWord {
                current.append(char)
            } else {
                if let kind = currentIsWord {
                    tokens.append(Token(text: current, isWord: kind))
                }
                current = String(char)
                currentIsWord = isWord
            }
        }
        if let kind = currentIsWord, !current.isEmpty {
            tokens.append(Token(text: current, isWord: kind))
        }
        return tokens
    }

    /// Separador aceitável DENTRO de um span numérico: só whitespace.
    /// Vírgula/ponto quebram o span ("vinte, e três" não compõe).
    private static func isSpanSeparator(_ token: Token) -> Bool {
        !token.isWord && token.text.allSatisfy { $0 == " " || $0 == "\u{00A0}" }
    }

    // MARK: - Parser de composição

    private struct ParsedNumber {
        let value: Int
        /// Quantidade de palavras-número consumidas (sem contar "e").
        let numberWordCount: Int
        /// Índice (em tokens) do primeiro token APÓS o span.
        let endIndex: Int
        /// Palavra única que originou o span (quando numberWordCount == 1).
        let singleKind: NumberWordKind?
    }

    /// Consome a composição numérica mais longa VÁLIDA a partir de `start`
    /// (que deve ser uma palavra-número). Gramática PT-BR: centenas → dezenas
    /// → unidades ligadas por "e", escalas em ordem decrescente. "e" só é
    /// consumido quando o token seguinte continua a composição — "entre um e
    /// dois" não vira "3".
    private static func parseNumber(tokens: [Token], start: Int) -> ParsedNumber? {
        var total = 0
        var current = 0
        // Menor categoria já usada no grupo corrente: 4=nenhuma, 3=centena,
        // 2=dezena/teen, 1=unidade. Componente novo precisa de categoria menor.
        var openCategory = 4
        var lastScale = Int.max
        var wordCount = 0
        var singleKind: NumberWordKind?
        var index = start
        var lastValidEnd = start

        func category(of kind: NumberWordKind) -> Int {
            switch kind {
            case .unit: return 1
            case .teen, .ten: return 2
            case .hundred, .hundredExact: return 3
            case .scale: return 0  // tratado à parte
            }
        }

        while index < tokens.count {
            let token = tokens[index]
            guard token.isWord, let kind = numberWords[token.text.lowercased()] else { break }

            // `break` dentro do switch sairia só do switch — o flag garante que
            // um componente rejeitado encerre o span sem ser contado.
            var applied = false
            switch kind {
            case .scale(let magnitude):
                // Escala precisa ser decrescente ("mil" depois de "milhão");
                // "milhão"/"bilhão" exigem coeficiente explícito; "mil" aceita
                // implícito ("mil e quinhentos" = 1500) só no início do span.
                if magnitude < lastScale,
                   !(current == 0 && magnitude >= 1_000_000),
                   !(current == 0 && wordCount > 0) {
                    total += max(current, 1) * magnitude
                    current = 0
                    openCategory = 4
                    lastScale = magnitude
                    applied = true
                }

            case .hundredExact:
                // "cem" fecha o grupo: nada compõe depois (composto usa "cento").
                if openCategory == 4 {
                    current += 100
                    openCategory = 0
                    applied = true
                }

            case .hundred(let value):
                if openCategory > 3 {
                    current += value
                    openCategory = 3
                    applied = true
                }

            case .teen(let value):
                if openCategory > 2 {
                    current += value
                    openCategory = 1  // teen encerra dezena+unidade
                    applied = true
                }

            case .ten(let value):
                if openCategory > 2 {
                    current += value
                    openCategory = 2
                    applied = true
                }

            case .unit(let value):
                // "zero" só participa sozinho ("vinte e zero" não existe)
                if openCategory > 1, !(value == 0 && wordCount > 0) {
                    current += value
                    openCategory = 1
                    applied = true
                }
            }

            guard applied else { break }

            wordCount += 1
            singleKind = wordCount == 1 ? kind : nil
            index += 1
            lastValidEnd = index

            // Tenta consumir " e " + próxima palavra-número que CONTINUE a
            // composição; senão, o span termina aqui.
            var lookahead = index
            while lookahead < tokens.count, isSpanSeparator(tokens[lookahead]) {
                lookahead += 1
            }
            guard lookahead < tokens.count,
                  tokens[lookahead].isWord,
                  tokens[lookahead].text.lowercased() == "e" else {
                // Sem "e": composição pode continuar direto (ex.: "dois mil")
                var direct = index
                while direct < tokens.count, isSpanSeparator(tokens[direct]) {
                    direct += 1
                }
                if direct < tokens.count, direct > index,
                   tokens[direct].isWord,
                   let nextKind = numberWords[tokens[direct].text.lowercased()],
                   canContinue(after: openCategory, lastScale: lastScale, current: current, next: nextKind) {
                    index = direct
                    continue
                }
                break
            }
            var afterE = lookahead + 1
            while afterE < tokens.count, isSpanSeparator(tokens[afterE]) {
                afterE += 1
            }
            guard afterE < tokens.count,
                  tokens[afterE].isWord,
                  let nextKind = numberWords[tokens[afterE].text.lowercased()],
                  canContinue(after: openCategory, lastScale: lastScale, current: current, next: nextKind, viaE: true) else {
                break
            }
            index = afterE
        }

        guard wordCount > 0 else { return nil }

        // "cento" pendurado sem continuação não é número
        if wordCount == 1, case .hundred(100)? = singleKind { return nil }

        let value = total + current
        guard value > 0 || (wordCount == 1 && isZero(singleKind)) else { return nil }

        return ParsedNumber(
            value: value,
            numberWordCount: wordCount,
            endIndex: lastValidEnd,
            singleKind: singleKind
        )
    }

    private static func isZero(_ kind: NumberWordKind?) -> Bool {
        if case .unit(0)? = kind { return true }
        return false
    }

    /// O próximo componente pode continuar a composição corrente?
    private static func canContinue(
        after openCategory: Int,
        lastScale: Int,
        current: Int,
        next: NumberWordKind,
        viaE: Bool = false
    ) -> Bool {
        switch next {
        case .scale(let magnitude):
            // "dois mil", "trezentos e cinquenta mil": escala nova menor que a
            // anterior e com coeficiente acumulado. Via "e" não se liga escala
            // ("vinte e mil" não existe).
            return !viaE && magnitude < lastScale && current > 0
        case .hundredExact:
            // "dois mil e cem" — "cem" só abre grupo novo após escala
            return openCategory == 4
        case .hundred:
            // Centena só abre grupo novo (depois de escala): "dois mil e duzentos"
            return openCategory == 4
        case .teen, .ten:
            return openCategory > 2
        case .unit(let value):
            // A unidade exige "e": "vinte uma vez" e "mil uma vezes" não
            // podem consumir o artigo "uma" como parte do número anterior.
            return viaE && openCategory > 1 && value != 0
        }
    }

    // MARK: - Conversão

    private static let portPrefix = try! NSRegularExpression(
        pattern: #"\bporta(?:[ \t]+(?:tcp|udp|do[ \t]+servidor))?(?:[ \t]+é)?(?:[ \t]*:[ \t]*|[ \t]+)\z"#,
        options: .caseInsensitive
    )
    private static let currencySuffix = try! NSRegularExpression(
        pattern: #"\A[ \t]+(?:reais|real|dólares|dólar|euros?|r\$|us\$)(?!\p{L})"#,
        options: .caseInsensitive
    )

    /// O Ultra pode escrever um número de porta com agrupamento de milhares.
    /// Só altera um token numérico inteiro sob indicação explícita de porta.
    private static func ungroupedPort(_ literal: Substring, after plainText: Substring, before rest: Substring) -> String? {
        guard let first = literal.utf8.first, (49...57).contains(first), (5...6).contains(literal.utf8.count) else { return nil }
        let groups = literal.split(separator: ".", omittingEmptySubsequences: false)
        guard groups.count == 2, (1...2).contains(groups[0].count), groups[1].count == 3,
              groups.allSatisfy({ isWrittenDigits(String($0)) }),
              let port = Int(groups.joined()), (1...65_535).contains(port) else { return nil }

        let prefix = String(plainText.suffix(64))
        guard portPrefix.firstMatch(in: prefix, range: NSRange(prefix.startIndex..., in: prefix)) != nil else { return nil }
        let suffix = String(rest.prefix(24))
        guard currencySuffix.firstMatch(in: suffix, range: NSRange(suffix.startIndex..., in: suffix)) == nil else { return nil }
        return String(port)
    }

    private static func convertSpokenNumbers(in text: String) -> String {
        var tokens: [Token] = []
        var start = text.startIndex
        for literal in TextLiteralProtection.ranges(in: text) {
            guard let range = Range(literal, in: text) else { continue }
            let plainText = text[start..<range.lowerBound]
            tokens.append(contentsOf: tokenize(plainText))
            let original = text[range]
            let value = ungroupedPort(original, after: plainText, before: text[range.upperBound...]) ?? String(original)
            tokens.append(Token(text: value, isWord: false))
            start = range.upperBound
        }
        tokens.append(contentsOf: tokenize(text[start...]))
        guard !tokens.isEmpty else { return text }

        var output = ""
        var index = 0

        while index < tokens.count {
            let token = tokens[index]

            // Versões com "ponto" começando por dígito ou palavra-número
            // (ex.: "um ponto zero ponto sete" → "1.0.7", "versão dois ponto cinco" → "versão 2.5").
            if token.isWord,
               isWrittenDigits(token.text) || numberWords[token.text.lowercased()] != nil,
               let version = parseDotVersion(tokens: tokens, start: index) {
                output += version.rendered
                index = version.endIndex
                continue
            }

            // Dígitos já escritos: tenta sequência ancorada (ex.: "porta 80 80" → "porta 8080")
            // antes de avaliar contexto "% / vírgula / moeda".
            if token.isWord, isWrittenDigits(token.text) {
                if let sequence = parseAnchoredDigitSequence(tokens: tokens, start: index) {
                    output += sequence.rendered
                    index = sequence.endIndex
                    continue
                }
                let consumed = renderDigitContext(
                    tokens: tokens, index: index, into: &output
                )
                index = consumed
                continue
            }

            guard token.isWord,
                  numberWords[token.text.lowercased()] != nil,
                  let parsed = parseNumber(tokens: tokens, start: index) else {
                output += token.text
                index += 1
                continue
            }

            // Portas e códigos dígito-a-dígito ancorados por contexto
            // (ex.: "porta oito zero oito zero" → "porta 8080", "erro quatro zero quatro" → "erro 404").
            if parsed.numberWordCount == 1,
               let sequence = parseAnchoredDigitSequence(tokens: tokens, start: index) {
                output += sequence.rendered
                index = sequence.endIndex
                continue
            }

            // Decide se o span converte (ou se contexto destrava)
            let context = spanContext(tokens: tokens, startIndex: index, parsed: parsed)
            if shouldConvert(parsed, context: context) {
                index = render(parsed, context: context, tokens: tokens, into: &output)
            } else {
                // Emite o span como estava (texto original, token a token)
                for spanIndex in index..<parsed.endIndex {
                    output += tokens[spanIndex].text
                }
                index = parsed.endIndex
            }
        }

        return output
    }

    // MARK: - ITN ancorado por contexto (versões, portas/códigos, moeda)

    private static let versionAnchorWords: Set<String> = [
        "versão", "versao", "v", "release", "tag", "build",
        "swift", "ios", "macos", "python", "node", "xcode", "parakeet", "fluidaudio",
        "android", "windows", "linux", "ubuntu", "debian",
        "docker", "kubernetes", "postgres", "postgresql", "redis", "nginx",
        "react", "next", "nextjs", "vite", "typescript", "javascript", "rust",
        "go", "golang", "java", "kotlin", "dotnet", "cuda", "mlx", "qwen",
        "whisper", "api", "sdk", "cli", "firmware", "kernel", "branch", "pr",
    ]

    private static let digitCodeAnchorWords: Set<String> = [
        "porta", "erro", "status", "código", "codigo", "http", "https",
    ]

    private static let digitCodeBridgeWords: Set<String> = [
        "tcp", "udp", "http", "https", "é", "e", "do", "da", "de", "servidor", "code", "número", "numero", "erro",
    ]

    private static let singularRealAllowedFollowers: Set<String> = [
        "e", "de", "por", "para", "pra", "em", "no", "na", "ou", "com",
        "cada", "a", "ao", "mais", "menos", "mas", "que", "se", "só", "so", "até", "ate",
    ]

    private static func previousMeaningfulWord(in tokens: [Token], before start: Int) -> String? {
        var cursor = start - 1
        while cursor >= 0 {
            let token = tokens[cursor]
            if token.isWord {
                return token.text.lowercased()
            }
            if token.text.contains("\n") || token.text.contains(".") || token.text.contains("!") || token.text.contains("?") || token.text.contains(";") {
                return nil
            }
            cursor -= 1
        }
        return nil
    }

    private static func hasDigitCodeAnchor(in tokens: [Token], before start: Int) -> Bool {
        var cursor = start - 1
        var wordsChecked = 0
        while cursor >= 0 && wordsChecked < 4 {
            let token = tokens[cursor]
            if !token.isWord {
                if token.text.contains("\n") || token.text.contains(".") || token.text.contains("!") || token.text.contains("?") || token.text.contains(";") {
                    return false
                }
                cursor -= 1
                continue
            }
            let word = token.text.lowercased()
            if digitCodeAnchorWords.contains(word) {
                return true
            }
            if digitCodeBridgeWords.contains(word) {
                wordsChecked += 1
                cursor -= 1
                continue
            }
            return false
        }
        return false
    }

    /// Converte versões faladas com "ponto":
    /// - 3+ segmentos sempre convertem ("um ponto zero ponto sete" → "1.0.7").
    /// - 2 segmentos convertem quando ancorados ("versão dois ponto cinco" → "versão 2.5").
    private static func parseDotVersion(
        tokens: [Token],
        start: Int
    ) -> (rendered: String, endIndex: Int)? {
        guard let first = parseVersionSegment(tokens: tokens, start: start) else { return nil }
        var segments = [first.text]
        var cursor = first.endIndex

        while true {
            var sep = cursor
            while sep < tokens.count, isSpanSeparator(tokens[sep]) { sep += 1 }
            guard sep < tokens.count, tokens[sep].isWord,
                  tokens[sep].text.lowercased() == "ponto" else { break }
            var next = sep + 1
            while next < tokens.count, isSpanSeparator(tokens[next]) { next += 1 }
            guard next < tokens.count,
                  let segment = parseVersionSegment(tokens: tokens, start: next) else { break }
            segments.append(segment.text)
            cursor = segment.endIndex
        }

        if segments.count >= 3 {
            return (segments.joined(separator: "."), cursor)
        }
        if segments.count == 2,
           let anchor = previousMeaningfulWord(in: tokens, before: start),
           versionAnchorWords.contains(anchor) {
            return (segments.joined(separator: "."), cursor)
        }
        return nil
    }

    private static func parseVersionSegment(
        tokens: [Token],
        start: Int
    ) -> (text: String, endIndex: Int)? {
        let token = tokens[start]
        guard token.isWord else { return nil }
        if isWrittenDigits(token.text), token.text.count <= 4 {
            return (token.text, start + 1)
        }
        guard numberWords[token.text.lowercased()] != nil,
              let parsed = parseNumber(tokens: tokens, start: start),
              parsed.value >= 0, parsed.value < 1_000 else { return nil }
        return (String(parsed.value), parsed.endIndex)
    }

    /// Converte sequências dígito-a-dígito ancoradas por porta/erro/status/código
    /// (ex.: "porta oito zero oito zero" → "porta 8080", "erro quatro zero quatro" → "erro 404").
    private static func parseAnchoredDigitSequence(
        tokens: [Token],
        start: Int
    ) -> (rendered: String, endIndex: Int)? {
        guard hasDigitCodeAnchor(in: tokens, before: start) else { return nil }

        var parts: [String] = []
        var cursor = start
        while cursor < tokens.count {
            let token = tokens[cursor]
            guard token.isWord else { break }
            let nextIndex: Int
            if isWrittenDigits(token.text), token.text.count <= 2 {
                parts.append(token.text)
                nextIndex = cursor + 1
            } else if let kind = numberWords[token.text.lowercased()] {
                switch kind {
                case .unit(let value):
                    parts.append(String(value))
                    nextIndex = cursor + 1
                case .teen(let value), .ten(let value):
                    parts.append(String(value))
                    nextIndex = cursor + 1
                default:
                    nextIndex = cursor
                }
                if nextIndex == cursor { break }
            } else {
                break
            }

            var lookahead = nextIndex
            while lookahead < tokens.count, isSpanSeparator(tokens[lookahead]) {
                lookahead += 1
            }
            if lookahead < tokens.count, lookahead > nextIndex, tokens[lookahead].isWord,
               (isWrittenDigits(tokens[lookahead].text) && tokens[lookahead].text.count <= 2)
                || isDigitSequenceWord(tokens[lookahead].text.lowercased()) {
                cursor = lookahead
            } else {
                cursor = nextIndex
                break
            }
        }

        guard parts.count >= 2 else { return nil }
        let rendered = parts.joined()
        guard (2...6).contains(rendered.count) else { return nil }
        return (rendered, cursor)
    }

    private static func isDigitSequenceWord(_ lower: String) -> Bool {
        guard let kind = numberWords[lower] else { return false }
        switch kind {
        case .unit, .teen, .ten: return true
        default: return false
        }
    }

    private enum CurrencySymbol: String {
        case brl = "R$"
        case usd = "US$"
        case eur = "€"
    }

    private enum SpanContext {
        case none
        /// "por cento" logo após o span (índice do 1º token após "cento")
        case percent(endIndex: Int)
        /// "vírgula" + números após o span (fração, moeda opcional e índice pós-fração)
        case decimal(fraction: String, percent: Bool, currency: CurrencySymbol?, endIndex: Int)
        /// "de <mês>" logo após o span
        case dateDay
        /// "<n> reais|dólares|euros" (opcionalmente "e <c> centavos|cents")
        case currency(symbol: CurrencySymbol, cents: Int?, endIndex: Int)
    }

    private static func spanContext(
        tokens: [Token],
        startIndex: Int,
        parsed: ParsedNumber?
    ) -> SpanContext {
        let endIndex = parsed?.endIndex ?? (startIndex + 1)
        var index = endIndex
        while index < tokens.count, isSpanSeparator(tokens[index]) { index += 1 }
        guard index < tokens.count, tokens[index].isWord else { return .none }

        let word = tokens[index].text.lowercased()

        // "<n> por cento"
        if word == "por" {
            var next = index + 1
            while next < tokens.count, isSpanSeparator(tokens[next]) { next += 1 }
            if next < tokens.count, tokens[next].isWord,
               tokens[next].text.lowercased() == "cento" {
                return .percent(endIndex: next + 1)
            }
            return .none
        }

        // "<n> vírgula <n...>"
        if word == "vírgula" || word == "virgula" {
            var fraction = ""
            var cursor = index + 1
            while true {
                var next = cursor
                while next < tokens.count, isSpanSeparator(tokens[next]) { next += 1 }
                guard next < tokens.count, tokens[next].isWord else { break }
                let fractionToken = tokens[next]
                if isWrittenDigits(fractionToken.text) {
                    // Fração já escrita é texto: Int apagaria zeros iniciais
                    // ("05" → "5") e rejeitaria precisão além de Int.max.
                    fraction += fractionToken.text
                    cursor = next + 1
                    continue
                }
                guard numberWords[fractionToken.text.lowercased()] != nil,
                      let part = parseNumber(tokens: tokens, start: next),
                      part.value < 1_000 else { break }
                // "zero cinco" → "05": zero contribui como dígito literal
                if part.value == 0 {
                    fraction += "0"
                } else {
                    fraction += String(part.value)
                }
                cursor = part.endIndex
            }
            guard !fraction.isEmpty else { return .none }
            if let endIndex = percentEndIndex(tokens: tokens, after: cursor) {
                return .decimal(fraction: fraction, percent: true, currency: nil, endIndex: endIndex)
            }
            if let currency = currencyWord(tokens: tokens, after: cursor) {
                return .decimal(fraction: fraction, percent: false, currency: currency.symbol, endIndex: currency.endIndex)
            }
            return .decimal(fraction: fraction, percent: false, currency: nil, endIndex: cursor)
        }

        // "<n 1..31> de <mês>"
        if word == "de" {
            var next = index + 1
            while next < tokens.count, isSpanSeparator(tokens[next]) { next += 1 }
            if next < tokens.count, tokens[next].isWord,
               monthNames.contains(tokens[next].text.lowercased()) {
                return .dateDay
            }
            return .none
        }

        // "<n> reais|dólares|euros" / "um real|dólar|euro" (conservador para evitar adjetivo "real")
        if let parsed, let currency = currencyMatch(for: word) {
            let firstWord = tokens[startIndex].text.lowercased()
            if currency.isSingular {
                guard parsed.value == 1, firstWord == "um" else { return .none }
                if currency.symbol == .brl, !isValidSingularRealFollower(tokens: tokens, after: index + 1) {
                    return .none
                }
            } else {
                // Rejeita gênero feminino ("uma reais", "duas dólares", "uma euros").
                guard firstWord != "uma", firstWord != "duas" else { return .none }
                // Valores em milhões/bilhões usam "de reais/dólares/euros".
                guard parsed.value < 1_000_000 else { return .none }
            }
            if let cents = parseCentsSuffix(tokens: tokens, after: index + 1, allowEnglishCents: currency.symbol == .usd) {
                return .currency(symbol: currency.symbol, cents: cents.value, endIndex: cents.endIndex)
            }
            return .currency(symbol: currency.symbol, cents: nil, endIndex: index + 1)
        }

        return .none
    }

    private static func currencyMatch(for lowerWord: String) -> (symbol: CurrencySymbol, isSingular: Bool)? {
        switch lowerWord {
        case "real": return (.brl, true)
        case "reais": return (.brl, false)
        case "dólar", "dolar": return (.usd, true)
        case "dólares", "dolares": return (.usd, false)
        case "euro": return (.eur, true)
        case "euros": return (.eur, false)
        default: return nil
        }
    }

    private static func currencyWord(tokens: [Token], after start: Int) -> (symbol: CurrencySymbol, endIndex: Int)? {
        var index = start
        while index < tokens.count, isSpanSeparator(tokens[index]) { index += 1 }
        guard index < tokens.count, tokens[index].isWord,
              let match = currencyMatch(for: tokens[index].text.lowercased()) else { return nil }
        return (match.symbol, index + 1)
    }

    private static func paddedCurrencyFraction(_ fraction: String) -> String {
        fraction.count == 1 ? fraction + "0" : fraction
    }

    private static func isValidSingularRealFollower(tokens: [Token], after start: Int) -> Bool {
        var index = start
        while index < tokens.count, isSpanSeparator(tokens[index]) { index += 1 }
        guard index < tokens.count else { return true }
        let next = tokens[index]
        if !next.isWord { return true }
        return singularRealAllowedFollowers.contains(next.text.lowercased())
    }

    private static func parseCentsSuffix(
        tokens: [Token],
        after start: Int,
        allowEnglishCents: Bool = false
    ) -> (value: Int, endIndex: Int)? {
        var index = start
        while index < tokens.count, isSpanSeparator(tokens[index]) { index += 1 }
        guard index < tokens.count, tokens[index].isWord,
              tokens[index].text.lowercased() == "e" else { return nil }
        index += 1
        while index < tokens.count, isSpanSeparator(tokens[index]) { index += 1 }
        guard index < tokens.count, tokens[index].isWord else { return nil }

        let centsValue: Int
        let afterValue: Int
        if isWrittenDigits(tokens[index].text), let v = Int(tokens[index].text), (1...99).contains(v) {
            centsValue = v
            afterValue = index + 1
        } else if numberWords[tokens[index].text.lowercased()] != nil,
                  let parsed = parseNumber(tokens: tokens, start: index),
                  (1...99).contains(parsed.value) {
            centsValue = parsed.value
            afterValue = parsed.endIndex
        } else {
            return nil
        }

        var centIdx = afterValue
        while centIdx < tokens.count, isSpanSeparator(tokens[centIdx]) { centIdx += 1 }
        guard centIdx < tokens.count, tokens[centIdx].isWord else { return nil }
        let centWord = tokens[centIdx].text.lowercased()
        let isValidCentWord = centWord == "centavos" || centWord == "centavo"
            || (allowEnglishCents && (centWord == "cents" || centWord == "cent"))
        guard isValidCentWord else { return nil }
        return (centsValue, centIdx + 1)
    }

    private static func percentEndIndex(tokens: [Token], after start: Int) -> Int? {
        var index = start
        while index < tokens.count, isSpanSeparator(tokens[index]) { index += 1 }
        guard index < tokens.count, tokens[index].isWord,
              tokens[index].text.lowercased() == "por" else { return nil }
        index += 1
        while index < tokens.count, isSpanSeparator(tokens[index]) { index += 1 }
        guard index < tokens.count, tokens[index].isWord,
              tokens[index].text.lowercased() == "cento" else { return nil }
        return index + 1
    }

    private static func shouldConvert(_ parsed: ParsedNumber, context: SpanContext) -> Bool {
        // Contexto explícito de número ditado destrava qualquer span
        switch context {
        case .percent, .decimal, .currency:
            return true
        case .dateDay:
            return parsed.value >= 1 && parsed.value <= 31
        case .none:
            break
        }

        if parsed.numberWordCount >= 2 { return true }

        // Palavra única: só números "fortes" (uso retórico improvável)
        switch parsed.singleKind {
        case .teen, .ten:
            return true
        case .hundred(let value):
            return value >= 200  // duzentos..novecentos ("cento" já foi vetado)
        case .unit, .hundredExact, .scale, .none:
            return false
        }
    }

    /// Emite o span convertido (+ sufixo de contexto) e devolve o índice do
    /// próximo token a processar.
    private static func render(
        _ parsed: ParsedNumber,
        context: SpanContext,
        tokens: [Token],
        into output: inout String
    ) -> Int {
        switch context {
        case .percent(let endIndex):
            output += "\(parsed.value)%"
            return endIndex
        case .decimal(let fraction, let percent, let currency, let endIndex):
            if let currency {
                output += "\(currency.rawValue) \(parsed.value),\(paddedCurrencyFraction(fraction))"
            } else {
                output += "\(parsed.value),\(fraction)\(percent ? "%" : "")"
            }
            return endIndex
        case .currency(let symbol, let cents, let endIndex):
            if let cents {
                output += "\(symbol.rawValue) \(formatted(parsed.value)),\(String(format: "%02d", cents))"
            } else {
                output += "\(symbol.rawValue) \(formatted(parsed.value))"
            }
            return endIndex
        case .dateDay, .none:
            output += formatted(parsed.value)
            return parsed.endIndex
        }
    }

    /// Reconhece dígitos sem interpretar seu valor: zeros e precisão são
    /// informação da transcrição, inclusive em identificadores e decimais.
    private static func isWrittenDigits(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
    }

    /// Contexto de %/vírgula para números que o ASR já emitiu em dígitos
    /// ("50 por cento" → "50%"). Devolve o índice do próximo token.
    private static func renderDigitContext(
        tokens: [Token],
        index: Int,
        into output: inout String
    ) -> Int {
        let digits = tokens[index].text
        switch spanContext(tokens: tokens, startIndex: index, parsed: nil) {
        case .percent(let endIndex):
            output += "\(digits)%"
            return endIndex
        case .decimal(let fraction, let percent, let currency, let endIndex):
            if let currency {
                output += "\(currency.rawValue) \(digits),\(paddedCurrencyFraction(fraction))"
            } else {
                output += "\(digits),\(fraction)\(percent ? "%" : "")"
            }
            return endIndex
        case .currency, .dateDay, .none:
            output += tokens[index].text
            return index + 1
        }
    }

    /// Milhões/bilhões exatos ficam na forma mista padrão de escrita.
    private static func formatted(_ value: Int) -> String {
        if value >= 1_000_000_000, value % 1_000_000_000 == 0 {
            let coefficient = value / 1_000_000_000
            return "\(coefficient) \(coefficient == 1 ? "bilhão" : "bilhões")"
        }
        if value >= 1_000_000, value % 1_000_000 == 0 {
            let coefficient = value / 1_000_000
            return "\(coefficient) \(coefficient == 1 ? "milhão" : "milhões")"
        }
        return String(value)
    }

    // MARK: - Capitalização

    /// Termos técnicos/marcas cuja inicial minúscula é intencional e nunca deve
    /// ser capitalizada no início de frase.
    static let protectedLowercaseTerms: Set<String> = [
        "zspeak", "xcodebuild", "ffmpeg", "pyannote", "kubectl",
        "swiftc", "swiftlint", "xcodegen", "esbuild", "webpack",
        "vite", "pnpm", "npx", "uvicorn", "gunicorn",
        "systemd", "launchd", "launchctl", "osascript", "sqlite3",
        "psql", "pg_ctl", "initdb", "nginx",
        "npm", "yarn", "bun", "nvm", "docker", "podman", "helm", "terraform",
        "curl", "wget", "grep", "ripgrep", "awk", "sed", "jq", "yq",
        "pytest", "vitest", "jest", "playwright", "cypress", "eslint", "prettier",
        "ruff", "mypy", "cargo", "rustc", "rustup", "dotnet", "gradle", "maven",
        "redis", "mongosh", "mysqld", "tmux", "ssh", "scp", "rsync", "crontab",
        "sysctl", "xcrun", "spm", "ollama", "mlx",
    ]

    /// Maiúscula no início do texto e após pontuação final de frase.
    /// Protege literais técnicos, tokens mixed-case (`macOS`, `iPhone`, `topP`),
    /// termos lowercase conhecidos (`zspeak`, `xcodebuild`) e ranges/tokens
    /// vindos do vocabulário customizado.
    /// NÃO usar quando o destino é app de dev — comandos ditados ("git status")
    /// não podem ganhar maiúscula.
    static func capitalizeSentenceStarts(
        in text: String,
        protectedRanges: [NSRange] = [],
        protectedTokens: Set<String> = []
    ) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var capitalizeNext = true
        var pendingBoundary = false

        let combinedProtectedRanges = mergeProtectedRanges(
            TextLiteralProtection.ranges(in: text) + protectedRanges,
            in: text
        )
        var protectedIterator = combinedProtectedRanges.makeIterator()
        var currentProtected = protectedIterator.next()

        var index = text.startIndex
        while index < text.endIndex {
            while let range = currentProtected, range.upperBound <= index {
                currentProtected = protectedIterator.next()
            }
            if let range = currentProtected, range.lowerBound == index {
                result += text[range]
                index = range.upperBound
                currentProtected = protectedIterator.next()
                capitalizeNext = false
                pendingBoundary = false
                continue
            }

            let char = text[index]
            if capitalizeNext, char.isLetter {
                if let matchedProtected = matchingProtectedPhrase(in: text, from: index, protectedTokens: protectedTokens) {
                    result += text[index..<matchedProtected]
                    index = matchedProtected
                    capitalizeNext = false
                    pendingBoundary = false
                    continue
                }
                let wordEnd = wordEndIndex(in: text, from: index)
                let word = String(text[index..<wordEnd])
                if shouldPreserveInitialLowercase(word: word, protectedTokens: protectedTokens) {
                    result += word
                    index = wordEnd
                    capitalizeNext = false
                    pendingBoundary = false
                    continue
                }
                text.formIndex(after: &index)
                result += String(char).uppercased()
                capitalizeNext = false
                pendingBoundary = false
                continue
            }

            text.formIndex(after: &index)
            if char.isLetter || char.isNumber {
                capitalizeNext = false
                pendingBoundary = false
            } else if char == "\n" {
                // Quebra de linha inicia frase mesmo sem espaço depois
                capitalizeNext = true
                pendingBoundary = false
            } else if char == "." || char == "!" || char == "?" || char == "…" {
                pendingBoundary = true
            } else if pendingBoundary, char.isWhitespace {
                capitalizeNext = true
                pendingBoundary = false
            }
            result.append(char)
        }
        return result
    }

    private static func wordEndIndex(in text: String, from start: String.Index) -> String.Index {
        var cursor = start
        while cursor < text.endIndex {
            let ch = text[cursor]
            guard ch.isLetter || ch.isNumber else { break }
            text.formIndex(after: &cursor)
        }
        return cursor
    }

    private static func matchingProtectedPhrase(
        in text: String,
        from start: String.Index,
        protectedTokens: Set<String>
    ) -> String.Index? {
        guard !protectedTokens.isEmpty else { return nil }
        let slice = text[start...]
        var bestEnd: String.Index?
        for token in protectedTokens where token.contains(where: { $0.isWhitespace }) {
            guard slice.hasPrefix(token) else { continue }
            let end = text.index(start, offsetBy: token.count)
            if end == text.endIndex || !(text[end].isLetter || text[end].isNumber) {
                if bestEnd == nil || end > bestEnd! {
                    bestEnd = end
                }
            }
        }
        return bestEnd
    }

    private static func shouldPreserveInitialLowercase(
        word: String,
        protectedTokens: Set<String>
    ) -> Bool {
        guard let first = word.first, first.isLowercase else { return false }
        // Mixed-case começando em minúscula: macOS, iPhone, iPad, topP, camelCase
        if word.dropFirst().contains(where: { $0.isUppercase }) {
            return true
        }
        if protectedLowercaseTerms.contains(word) {
            return true
        }
        if protectedTokens.contains(word) {
            return true
        }
        return false
    }

    private static func mergeProtectedRanges(
        _ nsRanges: [NSRange],
        in text: String
    ) -> [Range<String.Index>] {
        let converted = nsRanges
            .compactMap { Range($0, in: text) }
            .filter { !$0.isEmpty }
            .sorted { $0.lowerBound < $1.lowerBound }
        guard !converted.isEmpty else { return [] }
        var merged: [Range<String.Index>] = [converted[0]]
        for next in converted.dropFirst() {
            if let last = merged.last, next.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, next.upperBound)
            } else {
                merged.append(next)
            }
        }
        return merged
    }
}
