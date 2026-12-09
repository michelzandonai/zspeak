import Foundation

/// Contexto em que uma entrada de vocabulário participa do biasing e das
/// substituições. Permite restringir termos a certos tipos de app em foco —
/// ex.: jargão git só quando ditando em terminal/IDE, sem risco de "sequestrar"
/// prosa normal em e-mail ou chat.
enum VocabularyEntryContext: String, Codable, CaseIterable, Sendable {
    /// Participa em qualquer app (default; comportamento histórico).
    case global
    /// Participa apenas quando o app em foco é de desenvolvimento
    /// (terminal, IDE, editor de código — ver `FocusedAppContext`).
    case dev

    var label: String {
        switch self {
        case .global: return "Global"
        case .dev: return "Apps de dev"
        }
    }
}

/// Entrada de vocabulário customizado para context biasing no decoder
struct VocabularyEntry: Identifiable, Codable {
    var id: UUID
    var term: String        // texto correto (ex: "Claude Code")
    var aliases: [String]   // variações/erros comuns (ex: ["cloud code"])
    /// Peso mantido para compatibilidade com JSON/Cloud Sync e UI.
    /// O rescorer CTC do FluidAudio 0.18.3 não lê `CustomVocabularyTerm.weight`;
    /// aqui o peso modula de forma conservadora o `minSimilarity` por termo em
    /// `VocabularyBiasingProfile.perTermMinSimilarity(for:)`.
    var weight: Float
    var isEnabled: Bool     // toggle individual
    var context: VocabularyEntryContext  // onde a entrada participa
    var createdAt: Date
    var updatedAt: Date
    var deletedAt: Date?

    init(
        id: UUID = UUID(),
        term: String,
        aliases: [String] = [],
        weight: Float = 10.0,
        isEnabled: Bool = true,
        context: VocabularyEntryContext = .global,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        deletedAt: Date? = nil
    ) {
        self.id = id
        self.term = term
        self.aliases = aliases
        self.weight = weight
        self.isEnabled = isEnabled
        self.context = context
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }

    // Decodificação tolerante: vocabulary.json de instalações antigas não tem
    // `context` nem timestamps de sincronização.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        term = try container.decode(String.self, forKey: .term)
        aliases = try container.decode([String].self, forKey: .aliases)
        weight = try container.decode(Float.self, forKey: .weight)
        isEnabled = try container.decode(Bool.self, forKey: .isEnabled)
        if let raw = try container.decodeIfPresent(String.self, forKey: .context),
           let parsed = VocabularyEntryContext(rawValue: raw) {
            context = parsed
        } else {
            context = .global
        }
        let created = container.decodeCloudDateIfPresent(forKey: .createdAt) ?? Date()
        createdAt = created
        updatedAt = container.decodeCloudDateIfPresent(forKey: .updatedAt) ?? created
        deletedAt = container.decodeCloudDateIfPresent(forKey: .deletedAt)
    }
}

/// Alerta emitido quando um termo `.global` tem alto risco de sequestrar
/// palavras comuns do português no rescoring CTC em inglês.
struct VocabularyCollisionWarning: Equatable, Sendable {
    let term: String
    let collidingPTBRWords: [String]
    let reason: String
}

/// Guarda anti-colisão PT-BR para o vocabulário customizado e o rescorer CTC em inglês.
///
/// O modelo auxiliar `parakeet-ctc-110m-coreml` é treinado apenas em ASCII/inglês:
/// - palavras com acento viram `<unk>` e distorcem o score CTC;
/// - termos curtos em `.global` sem proteção sequestram palavras frequentes em PT-BR
///   (ex.: `main` → `mais`, `paste` → `parte`/`pasta`, `prompt` → `pronto`,
///   `remote` → `remover`/`remoto`, `Microphone` → `microfone`).
enum PTBRVocabularyGuard {

    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    /// Stopwords e palavras funcionais de altíssima frequência em PT-BR (normalizadas sem acento).
    static let ptbrStopwords: Set<String> = [
        "a", "o", "as", "os", "um", "uma", "uns", "umas",
        "de", "do", "da", "dos", "das", "em", "no", "na", "nos", "nas",
        "por", "pelo", "pela", "pelos", "pelas", "para", "pra", "pro", "pros", "pras",
        "com", "sem", "sob", "sobre", "entre", "ate", "desde", "apos", "ante",
        "que", "quem", "qual", "quais", "onde", "quando", "como", "porque", "se",
        "mas", "mais", "menos", "muito", "muita", "muitos", "muitas", "pouco", "pouca",
        "todo", "toda", "todos", "todas", "tudo", "nada", "algo", "alguem", "ninguem",
        "cada", "outro", "outra", "outros", "outras", "mesmo", "mesma", "proprio", "propria",
        "esse", "essa", "esses", "essas", "este", "esta", "estes", "estas",
        "isso", "isto", "aquele", "aquela", "aquilo",
        "eu", "tu", "ele", "ela", "eles", "elas", "voce", "voces", "vos",
        "meu", "minha", "meus", "minhas", "seu", "sua", "seus", "suas", "nosso", "nossa",
        "nao", "sim", "ja", "ainda", "sempre", "nunca", "tambem", "so", "apenas",
        "bem", "mal", "aqui", "ali", "la", "agora", "depois", "antes", "hoje", "ontem", "amanha",
        "entao", "assim", "pois", "nem", "ou", "ao", "aos", "ta", "ne",
        "ser", "estar", "ter", "haver", "ir", "vir", "fazer", "ver", "dar",
        "poder", "querer", "saber", "dizer", "falar", "ficar", "deixar", "passar",
        "chegar", "parecer", "voltar", "continuar", "precisar", "usar", "colocar",
        "tirar", "pegar", "abrir", "fechar", "olhar", "achar", "pensar", "tentar",
        "vamos", "pode", "podem", "estao", "estava", "foi", "foram", "era", "eram",
        "sao", "tem", "tinha", "vai", "vou", "faz", "fez", "disse", "fica", "ficou",
    ]

    /// Palavras comuns de conteúdo em PT-BR com histórico comprovado de colisão
    /// com jargão técnico em inglês no CTC rescorer.
    static let commonPTBRCollisionWords: Set<String> = ptbrStopwords.union([
        "parte", "partes", "pasta", "pastas", "pronto", "pronta", "prontos",
        "remover", "remoto", "remota", "microfone", "notificacao", "notificacoes",
        "inadimplencia", "casa", "caso", "caixa", "tempo", "nome", "tipo", "jeito",
        "forma", "modo", "lado", "ponto", "linha", "texto", "lista", "tela", "botao",
        "campo", "valor", "dados", "codigo", "arquivo", "projeto", "sistema", "usuario",
        "conta", "plano", "teste", "erro", "versao", "modelo", "audio", "video",
        "voz", "fala", "som", "hora", "dia", "vez", "ano", "coisa", "gente", "pessoa",
        "trabalho", "ideia", "frente", "fundo", "meio", "fim", "inicio", "comeco", "final",
        "novo", "nova", "velho", "velha", "bom", "boa", "grande", "pequeno",
        "facil", "dificil", "certo", "certa", "errado", "melhor", "pior", "maior", "menor",
        "primeiro", "ultimo", "geral", "normal", "simples", "rapido", "lento",
        "alto", "baixo", "claro", "escuro", "aberto", "fechado", "ativo", "inativo",
        "limpo", "sujo", "forte", "fraco", "cheio", "vazio", "igual", "diferente",
    ])

    /// Colisões fonéticas conhecidas observadas em transcrições reais PT-BR
    /// que podem ficar pouco abaixo do limiar genérico de edição.
    private static let knownPhoneticCollisions: [String: [String]] = [
        "main": ["mais"],
        "paste": ["parte", "pasta"],
        "prompt": ["pronto"],
        "prompts": ["pronto", "prontos"],
        "remote": ["remoto", "remover"],
        "microphone": ["microfone"],
        "notarizacao": ["notificacao"],
        "latencia": ["inadimplencia"],
        "diarizacao": ["notificacao"],
    ]

    /// Normaliza texto para comparação case-insensitive e diacritic-insensitive.
    static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: posixLocale)
    }

    /// Indica se o texto contém acentos PT-BR ou caracteres fora de ASCII.
    /// O tokenizador BPE do `parakeet-ctc-110m-coreml` é estritamente ASCII
    /// e converte acentos em `<unk>`, corrompendo o score CTC.
    static func containsDiacriticsOrNonASCII(_ text: String) -> Bool {
        !text.utf8.allSatisfy { $0 < 128 }
    }

    /// Verifica se uma palavra (ignorando pontuação nas bordas) é stopword PT-BR.
    static func isPTBRStopword(_ word: String) -> Bool {
        let stripped = stripEdgePunctuation(word)
        guard !stripped.isEmpty else { return false }
        return ptbrStopwords.contains(normalized(stripped))
    }

    /// Verifica se um termo é elegível para entrar no contexto do CTC inglês.
    static func isEligibleForEnglishCTC(term: String) -> Bool {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 3 else { return false }
        guard !containsDiacriticsOrNonASCII(trimmed) else { return false }
        if isPTBRStopword(trimmed) { return false }
        return true
    }

    /// Verifica se um trecho transcrito (palavra ou span curto) deve ser protegido
    /// contra substituição pelo CTC inglês (contém acentos PT-BR ou é stopword/palavra protegida PT-BR).
    static func shouldExcludeSpanFromEnglishCTC(_ phrase: String) -> Bool {
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        if containsDiacriticsOrNonASCII(trimmed) { return true }

        let words = trimmed
            .split(whereSeparator: { $0.isWhitespace })
            .map { stripEdgePunctuation(String($0)) }
            .filter { !$0.isEmpty }
        guard !words.isEmpty else { return true }

        if words.count == 1 {
            let norm = normalized(words[0])
            return commonPTBRCollisionWords.contains(norm)
        }
        // Para spans multi-palavra, bloqueia apenas se TODAS as palavras forem stopwords PT-BR.
        return words.allSatisfy { ptbrStopwords.contains(normalized($0)) }
    }

    /// Avalia risco de colisão de um termo `.global` com palavras comuns em PT-BR.
    /// Entradas `.dev` retornam `nil` porque já ficam restritas a IDEs/terminais/apps de IA.
    static func globalCollisionWarning(
        forTerm term: String,
        aliases: [String] = [],
        context: VocabularyEntryContext = .global
    ) -> VocabularyCollisionWarning? {
        guard context == .global else { return nil }
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Termos multi-palavra raramente sequestram uma stopword isolada no CTC.
        let termWords = trimmed.split(whereSeparator: { $0.isWhitespace })
        guard termWords.count == 1 else { return nil }

        let norm = normalized(trimmed)
        guard norm.count >= 3 else { return nil }

        var matches: [String] = []
        if let known = knownPhoneticCollisions[norm] {
            matches.append(contentsOf: known)
        }
        if commonPTBRCollisionWords.contains(norm), !matches.contains(norm) {
            matches.append(norm)
        }

        if norm.count >= 4 {
            let normFirst = norm.first
            for candidate in commonPTBRCollisionWords where candidate.count >= 4 {
                if abs(candidate.count - norm.count) > 2 { continue }
                let sim = levenshteinSimilarity(norm, candidate)
                let threshold: Float = (candidate.first == normFirst) ? 0.72 : 0.78
                if sim >= threshold, !matches.contains(candidate) {
                    matches.append(candidate)
                }
            }
        }

        guard !matches.isEmpty else { return nil }
        let sortedMatches = matches.sorted()
        let list = sortedMatches.prefix(3).joined(separator: ", ")
        let reason = "Termo global '\(trimmed)' colide com palavras comuns em PT-BR (\(list)). Prefira escopo 'Apps de dev' ou um termo composto."
        return VocabularyCollisionWarning(
            term: trimmed,
            collidingPTBRWords: sortedMatches,
            reason: reason
        )
    }

    /// Similaridade normalizada por distância de Levenshtein em `[0, 1]`.
    static func levenshteinSimilarity(_ lhs: String, _ rhs: String) -> Float {
        let a = Array(lhs)
        let b = Array(rhs)
        let maxLen = max(a.count, b.count)
        guard maxLen > 0 else { return 1.0 }
        if a == b { return 1.0 }

        var prev = Array(0...b.count)
        var curr = [Int](repeating: 0, count: b.count + 1)

        for i in 1...a.count {
            curr[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                curr[j] = min(
                    prev[j] + 1,
                    curr[j - 1] + 1,
                    prev[j - 1] + cost
                )
            }
            swap(&prev, &curr)
        }

        return 1.0 - Float(prev[b.count]) / Float(maxLen)
    }

    private static func stripEdgePunctuation(_ word: String) -> String {
        word.trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.symbols))
    }
}
