import Foundation

/// Modelos locais de transcrição (ASR) suportados no macOS.
enum ASRModelOption: String, CaseIterable, Identifiable, Codable, Sendable {
    /// Padrão rápido em Core ML / Apple Neural Engine via FluidAudio (~55 ms).
    case parakeetUltra = "parakeet-ultra"
    /// Alta precisão em português com termos técnicos em inglês + vocabulário por contexto via MLX Swift.
    case qwen3ASR1_7B = "qwen3-asr-1.7b"

    static let selectedModelDefaultsKey = "selectedASRModelID"
    static let defaultModel: ASRModelOption = .parakeetUltra

    /// Repositório Hugging Face oficial quantizado em 8-bit (Apache-2.0) usado no macOS.
    /// A torre de áudio permanece em precisão total e o decodificador textual roda em 8-bit (~2,47 GB).
    static let qwen3ASR1_7BRepoID = "mlx-community/Qwen3-ASR-1.7B-8bit"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .parakeetUltra:
            return "Parakeet Ultra"
        case .qwen3ASR1_7B:
            return "Qwen3-ASR 1.7B"
        }
    }

    var shortName: String {
        switch self {
        case .parakeetUltra:
            return "Parakeet Ultra"
        case .qwen3ASR1_7B:
            return "Qwen3-ASR 1.7B"
        }
    }

    var menuTitle: String {
        switch self {
        case .parakeetUltra:
            return "Parakeet Ultra (Rápido)"
        case .qwen3ASR1_7B:
            return "Qwen3-ASR 1.7B (Precisão)"
        }
    }

    var engineLabel: String {
        switch self {
        case .parakeetUltra:
            return "FluidAudio (CoreML / ANE)"
        case .qwen3ASR1_7B:
            return "MLX Swift (Metal GPU)"
        }
    }

    var sizeLabel: String {
        switch self {
        case .parakeetUltra:
            return "~630 MB"
        case .qwen3ASR1_7B:
            return "~2,47 GB"
        }
    }

    var subtitle: String {
        switch self {
        case .parakeetUltra:
            return "Rápido (~55 ms) · Core ML / ANE · \(sizeLabel)"
        case .qwen3ASR1_7B:
            return "Alta precisão PT-BR + código · vocabulário por contexto · \(sizeLabel)"
        }
    }

    var requiresExplicitDownload: Bool {
        switch self {
        case .parakeetUltra:
            return false
        case .qwen3ASR1_7B:
            return true
        }
    }

    var huggingFaceRepoID: String? {
        switch self {
        case .parakeetUltra:
            return nil
        case .qwen3ASR1_7B:
            return Self.qwen3ASR1_7BRepoID
        }
    }

    /// Indica se o modelo participa de commits incrementais da prévia ao vivo.
    /// No Qwen3-ASR 1.7B, a prévia rápida ainda pode rodar no Parakeet enquanto o
    /// texto final é sempre transcrito pelo Qwen3-ASR 1.7B com o vocabulário ativo.
    var supportsIncrementalLiveCommit: Bool {
        switch self {
        case .parakeetUltra:
            return true
        case .qwen3ASR1_7B:
            return false
        }
    }

    static func storedSelection(userDefaults: UserDefaults = .standard) -> ASRModelOption {
        guard let raw = userDefaults.string(forKey: selectedModelDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              let option = ASRModelOption(rawValue: raw)
        else {
            return defaultModel
        }
        return option
    }

    static func saveSelection(_ option: ASRModelOption, userDefaults: UserDefaults = .standard) {
        userDefaults.set(option.rawValue, forKey: selectedModelDefaultsKey)
    }
}

/// Estado de ciclo de vida de um modelo ASR opcional baixado sob demanda (ex.: Qwen3-ASR 1.7B).
enum ASRModelState: Sendable, Equatable {
    case notDownloaded
    case downloading(progress: Double)
    case downloaded
    case loading
    case ready
    case error(String)

    var isUsableOrDownloaded: Bool {
        switch self {
        case .downloaded, .loading, .ready:
            return true
        case .notDownloaded, .downloading, .error:
            return false
        }
    }
}

/// Constrói o contexto textual (glossário) passado ao system prompt do Qwen3-ASR.
///
/// Mantém o prompt compacto, determinístico e imune a injeção de tokens especiais
/// do template ChatML do Qwen3-ASR (`<|im_start|>`, `<|im_end|>`, `<|audio_pad|>` etc.).
enum Qwen3ASRContextBuilder {
    static let maxTerms = 80
    static let maxCharacters = 1_200

    private static let forbiddenMarkers: [String] = [
        "<|im_start|>",
        "<|im_end|>",
        "<|audio_start|>",
        "<|audio_end|>",
        "<|audio_pad|>",
        "<asr_text>",
    ]

    /// Formata a lista de termos do vocabulário ativo para orientar grafia e termos técnicos.
    /// Retorna string vazia quando não há termos válidos.
    static func buildContext(
        vocabularyTerms: [String],
        maxTerms: Int = Self.maxTerms,
        maxCharacters: Int = Self.maxCharacters
    ) -> String {
        guard maxTerms > 0, maxCharacters > 0 else { return "" }

        var seen = Set<String>()
        var selected: [String] = []
        let prefix = "Glossário de termos e nomes próprios (use exatamente esta grafia quando falados): "
        var currentLength = prefix.count

        for rawTerm in vocabularyTerms {
            guard let clean = sanitizeTerm(rawTerm) else { continue }
            let dedupeKey = clean.lowercased()
            guard seen.insert(dedupeKey).inserted else { continue }

            let additionLength = selected.isEmpty ? clean.count : clean.count + 2
            if currentLength + additionLength > maxCharacters {
                break
            }

            selected.append(clean)
            currentLength += additionLength

            if selected.count >= maxTerms {
                break
            }
        }

        guard !selected.isEmpty else { return "" }
        return prefix + selected.joined(separator: ", ") + "."
    }

    static func sanitizeTerm(_ raw: String) -> String? {
        var working = raw
        for marker in forbiddenMarkers {
            working = working.replacingOccurrences(of: marker, with: " ", options: .caseInsensitive)
        }

        let scalars = working.unicodeScalars.map { scalar -> Unicode.Scalar in
            if CharacterSet.newlines.contains(scalar) || CharacterSet.controlCharacters.contains(scalar) {
                return " "
            }
            return scalar
        }

        let collapsed = String(String.UnicodeScalarView(scalars))
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ",;"))

        return collapsed.isEmpty ? nil : collapsed
    }
}
