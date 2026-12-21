import Foundation

/// Trechos já escritos em sintaxe técnica, cujos caracteres têm significado.
public enum IOSTextLiteralProtection {
    private static let pattern = try! NSRegularExpression(pattern: #"""
        (?s:```.*?```)|`[^`\r\n]+`|
        (?<![\p{L}\p{M}\p{N}_])(?:
            [a-zA-Z][a-zA-Z0-9+.\-]*://[^\s<>"'`]*[^\s<>"'`.,;:!?)]
            |(?:~|\.{1,2})?[\\/][\p{L}\p{M}\p{N}_]+(?:[_.\\/@+=:\-]+[\p{L}\p{M}\p{N}_]+)*
            |--?[\p{L}][\p{L}\p{M}\p{N}_]*(?:[_.\\/@+=:\-]+[\p{L}\p{M}\p{N}_]+)*
            |[\p{L}\p{M}\p{N}]+(?:[_.\\/@+=:\-]+[\p{L}\p{M}\p{N}_]+)+
        )
        """#, options: .allowCommentsAndWhitespace)

    public static func ranges(in text: String) -> [NSRange] {
        pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).map(\.range)
    }
}

/// Inverse Text Normalization (ITN) determinística para PT-BR no iPhone.
public enum IOSPTBRTextNormalizer {
    public struct Options: Sendable, Equatable {
        public var convertNumbers: Bool
        public var capitalizeSentences: Bool
        public var cleanSpeechArtifacts: Bool
        public var protectedLowercaseTerms: Set<String>

        public init(
            convertNumbers: Bool = true,
            capitalizeSentences: Bool = true,
            cleanSpeechArtifacts: Bool = true,
            protectedLowercaseTerms: Set<String> = []
        ) {
            self.convertNumbers = convertNumbers
            self.capitalizeSentences = capitalizeSentences
            self.cleanSpeechArtifacts = cleanSpeechArtifacts
            self.protectedLowercaseTerms = protectedLowercaseTerms
        }
    }

    public static func normalize(_ text: String, options: Options = Options()) -> String {
        guard !text.isEmpty else { return text }
        var result = text
        if options.cleanSpeechArtifacts {
            result = cleanDeterministicArtifacts(in: result)
        }
        if options.convertNumbers {
            result = convertSpokenNumbers(in: result)
        }
        if options.capitalizeSentences {
            result = capitalizeSentenceStarts(in: result, protectedLowercaseTerms: options.protectedLowercaseTerms)
        }
        return result
    }

    // MARK: - Limpeza determinística (fora de literais técnicos)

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
        pattern: #"(?<![\p{L}\p{N}])(?:via[ \t]+)?vmcp(?![\p{L}\p{N}])"#,
        options: .caseInsensitive
    )
    private static let anchoredDeAI = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}])([Pp]arte|[Cc]entral|[Mm]odelo|[Mm]odelos|[Aa]gente|[Aa]gentes|[Ff]erramenta|[Ff]erramentas|[Cc]amada|[Ss]erviço|[Ss]erviços|[Rr]ecurso|[Rr]ecursos)[ \t]+de[ \t]+A(?![\p{L}\p{N}])"#
    )
    private static let olamundoRegex = try! NSRegularExpression(
        pattern: #"\bolamundo\b"#,
        options: .caseInsensitive
    )
    private static let technicalAliasRules: [(regex: NSRegularExpression, template: String)] = [
        (try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}])pulo request(?![\p{L}\p{N}])"#, options: .caseInsensitive), "pull request"),
        (try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}])postgre sql(?![\p{L}\p{N}])"#, options: .caseInsensitive), "PostgreSQL"),
        (try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}])postgresql(?![\p{L}\p{N}])"#, options: .caseInsensitive), "PostgreSQL"),
        (try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}])kubernetes(?![\p{L}\p{N}])"#, options: .caseInsensitive), "Kubernetes"),
        (try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}])redis(?![\p{L}\p{N}])"#, options: .caseInsensitive), "Redis"),
    ]

    public static let defaultProtectedLowercaseTerms: Set<String> = [
        "zspeak", "xcodebuild", "ffmpeg", "pyannote", "kubectl",
        "swiftc", "swiftlint", "xcodegen", "esbuild", "webpack",
        "vite", "pnpm", "npx", "npm", "git", "curl", "ssh",
        "docker", "cache", "dotnet", "sherpa-onnx",
        "uvicorn", "gunicorn", "systemd", "launchd", "launchctl",
        "osascript", "sqlite3", "psql", "pg_ctl", "initdb", "nginx",
    ]

    public static func cleanDeterministicArtifacts(in text: String) -> String {
        guard !text.isEmpty else { return text }
        let literals = IOSTextLiteralProtection.ranges(in: text)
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
        s = replaceAll(in: s, regex: spuriousPeriodStutterMid, template: "$1")
        s = replaceAll(in: s, regex: spuriousPeriodStutterEnd, template: "$1.")
        for _ in 0..<2 {
            let next = replaceAll(in: s, regex: repeatedFunctionWord, template: "$1")
            if next == s { break }
            s = next
        }
        for rule in malformedPunctuationRules {
            s = replaceAll(in: s, regex: rule.regex, template: rule.template)
        }
        s = replaceAll(in: s, regex: feminineArticlePI, template: "$1 API")
        s = replaceAll(in: s, regex: vmcpAcronym, template: "via MCP")
        s = replaceAll(in: s, regex: anchoredDeAI, template: "$1 de IA")
        s = replaceAll(in: s, regex: olamundoRegex, template: "Olá mundo")
        for rule in technicalAliasRules {
            s = replaceAll(in: s, regex: rule.regex, template: rule.template)
        }
        return s
    }

    private static func replaceAll(in text: String, regex: NSRegularExpression, template: String) -> String {
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    // MARK: - Léxico numérico

    private enum NumberWordKind {
        case unit(Int)
        case teen(Int)
        case ten(Int)
        case hundredExact
        case hundred(Int)
        case scale(Int)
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
        let isWord: Bool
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

    private static func isSpanSeparator(_ token: Token) -> Bool {
        !token.isWord && token.text.allSatisfy { $0 == " " || $0 == "\u{00A0}" }
    }

    // MARK: - Parser de composição

    private struct ParsedNumber {
        let value: Int
        let numberWordCount: Int
        let endIndex: Int
        let singleKind: NumberWordKind?
    }

    private static func parseNumber(tokens: [Token], start: Int) -> ParsedNumber? {
        var total = 0
        var current = 0
        var openCategory = 4
        var lastScale = Int.max
        var wordCount = 0
        var singleKind: NumberWordKind?
        var index = start
        var lastValidEnd = start

        while index < tokens.count {
            let token = tokens[index]
            guard token.isWord, let kind = numberWords[token.text.lowercased()] else { break }

            var applied = false
            switch kind {
            case .scale(let magnitude):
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
                    openCategory = 1
                    applied = true
                }

            case .ten(let value):
                if openCategory > 2 {
                    current += value
                    openCategory = 2
                    applied = true
                }

            case .unit(let value):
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

            var lookahead = index
            while lookahead < tokens.count, isSpanSeparator(tokens[lookahead]) {
                lookahead += 1
            }
            guard lookahead < tokens.count,
                  tokens[lookahead].isWord,
                  tokens[lookahead].text.lowercased() == "e" else {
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

    private static func canContinue(
        after openCategory: Int,
        lastScale: Int,
        current: Int,
        next: NumberWordKind,
        viaE: Bool = false
    ) -> Bool {
        switch next {
        case .scale(let magnitude):
            return !viaE && magnitude < lastScale && current > 0
        case .hundredExact:
            return openCategory == 4
        case .hundred:
            return openCategory == 4
        case .teen, .ten:
            return openCategory > 2
        case .unit(let value):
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
        for literal in IOSTextLiteralProtection.ranges(in: text) {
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

            if token.isWord, isWrittenDigits(token.text) {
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

            let context = spanContext(tokens: tokens, endIndex: parsed.endIndex)
            if shouldConvert(parsed, context: context) {
                index = render(parsed, context: context, into: &output)
            } else {
                for spanIndex in index..<parsed.endIndex {
                    output += tokens[spanIndex].text
                }
                index = parsed.endIndex
            }
        }

        return output
    }

    private enum SpanContext {
        case none
        case percent(endIndex: Int)
        case decimal(fraction: String, percent: Bool, endIndex: Int)
        case dateDay
    }

    private static func spanContext(tokens: [Token], endIndex: Int) -> SpanContext {
        var index = endIndex
        while index < tokens.count, isSpanSeparator(tokens[index]) { index += 1 }
        guard index < tokens.count, tokens[index].isWord else { return .none }

        let word = tokens[index].text.lowercased()

        if word == "por" {
            var next = index + 1
            while next < tokens.count, isSpanSeparator(tokens[next]) { next += 1 }
            if next < tokens.count, tokens[next].isWord,
               tokens[next].text.lowercased() == "cento" {
                return .percent(endIndex: next + 1)
            }
            return .none
        }

        if word == "vírgula" || word == "virgula" {
            var fraction = ""
            var cursor = index + 1
            while true {
                var next = cursor
                while next < tokens.count, isSpanSeparator(tokens[next]) { next += 1 }
                guard next < tokens.count, tokens[next].isWord else { break }
                let fractionToken = tokens[next]
                if isWrittenDigits(fractionToken.text) {
                    fraction += fractionToken.text
                    cursor = next + 1
                    continue
                }
                guard numberWords[fractionToken.text.lowercased()] != nil,
                      let part = parseNumber(tokens: tokens, start: next),
                      part.value < 100 else { break }
                if part.value == 0 {
                    fraction += "0"
                } else {
                    fraction += String(part.value)
                }
                cursor = part.endIndex
            }
            guard !fraction.isEmpty else { return .none }
            if let endIndex = percentEndIndex(tokens: tokens, after: cursor) {
                return .decimal(fraction: fraction, percent: true, endIndex: endIndex)
            }
            return .decimal(fraction: fraction, percent: false, endIndex: cursor)
        }

        if word == "de" {
            var next = index + 1
            while next < tokens.count, isSpanSeparator(tokens[next]) { next += 1 }
            if next < tokens.count, tokens[next].isWord,
               monthNames.contains(tokens[next].text.lowercased()) {
                return .dateDay
            }
            return .none
        }

        return .none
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
        switch context {
        case .percent, .decimal:
            return true
        case .dateDay:
            return parsed.value >= 1 && parsed.value <= 31
        case .none:
            break
        }

        if parsed.numberWordCount >= 2 { return true }

        switch parsed.singleKind {
        case .teen, .ten:
            return true
        case .hundred(let value):
            return value >= 200
        case .unit, .hundredExact, .scale, .none:
            return false
        }
    }

    private static func render(
        _ parsed: ParsedNumber,
        context: SpanContext,
        into output: inout String
    ) -> Int {
        switch context {
        case .percent(let endIndex):
            output += "\(parsed.value)%"
            return endIndex
        case .decimal(let fraction, let percent, let endIndex):
            output += "\(parsed.value),\(fraction)\(percent ? "%" : "")"
            return endIndex
        case .dateDay, .none:
            output += formatted(parsed.value)
            return parsed.endIndex
        }
    }

    private static func isWrittenDigits(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
    }

    private static func renderDigitContext(
        tokens: [Token],
        index: Int,
        into output: inout String
    ) -> Int {
        let digits = tokens[index].text
        switch spanContext(tokens: tokens, endIndex: index + 1) {
        case .percent(let endIndex):
            output += "\(digits)%"
            return endIndex
        case .decimal(let fraction, let percent, let endIndex):
            output += "\(digits),\(fraction)\(percent ? "%" : "")"
            return endIndex
        case .dateDay, .none:
            output += tokens[index].text
            return index + 1
        }
    }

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

    public static func capitalizeSentenceStarts(
        in text: String,
        protectedLowercaseTerms: Set<String> = []
    ) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var capitalizeNext = true
        var pendingBoundary = false
        let normalizedExtraTerms = Set(protectedLowercaseTerms.map { $0.lowercased() })

        var literals = IOSTextLiteralProtection.ranges(in: text).lazy.compactMap { Range($0, in: text) }.makeIterator()
        var literal = literals.next()
        var index = text.startIndex
        while index < text.endIndex {
            if let range = literal, range.lowerBound == index {
                result += text[range]
                index = range.upperBound
                literal = literals.next()
                capitalizeNext = false
                pendingBoundary = false
                continue
            }
            let char = text[index]
            if capitalizeNext, char.isLetter {
                let tokenEnd = findTokenEnd(in: text, from: index)
                let token = String(text[index..<tokenEnd])
                if shouldPreserveTokenCasing(token, extraLowercaseTerms: normalizedExtraTerms) {
                    result += token
                } else {
                    result += String(char).uppercased()
                    if let nextIdx = token.index(token.startIndex, offsetBy: 1, limitedBy: token.endIndex) {
                        result += token[nextIdx...]
                    }
                }
                index = tokenEnd
                capitalizeNext = false
                pendingBoundary = false
                continue
            }
            text.formIndex(after: &index)
            if char.isLetter || char.isNumber {
                capitalizeNext = false
                pendingBoundary = false
            } else if char == "\n" {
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

    private static func findTokenEnd(in text: String, from start: String.Index) -> String.Index {
        var end = start
        while end < text.endIndex {
            let ch = text[end]
            guard ch.isLetter || ch.isNumber || ch == "-" || ch == "_" else { break }
            text.formIndex(after: &end)
        }
        return end
    }

    private static func shouldPreserveTokenCasing(_ token: String, extraLowercaseTerms: Set<String>) -> Bool {
        guard let first = token.first else { return false }
        if first.isLowercase, token.dropFirst().contains(where: { $0.isUppercase }) {
            return true
        }
        let lower = token.lowercased()
        return defaultProtectedLowercaseTerms.contains(lower) || extraLowercaseTerms.contains(lower)
    }
}
