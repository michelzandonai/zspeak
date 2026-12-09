import Foundation

/// Trechos já escritos em sintaxe técnica, cujos caracteres têm significado.
enum TextLiteralProtection {
    /// Proteção ampla (usada em ITN e capitalização): cobre blocos/spans de código,
    /// URLs, caminhos, flags, snake_case e tokens compostos com `-`/`/`/`.`.
    private static let pattern = try! NSRegularExpression(pattern: #"""
        (?s:```.*?```)|`[^`\r\n]+`|
        (?<![\p{L}\p{M}\p{N}_])(?:
            [a-zA-Z][a-zA-Z0-9+.\-]*://[^\s<>"'`]*[^\s<>"'`.,;:!?)]
            |(?:~|\.{1,2})?[\\/][\p{L}\p{M}\p{N}_]+(?:[_.\\/@+=:\-]+[\p{L}\p{M}\p{N}_]+)*
            |--?[\p{L}][\p{L}\p{M}\p{N}_]*(?:[_.\\/@+=:\-]+[\p{L}\p{M}\p{N}_]+)*
            |[\p{L}\p{M}\p{N}]+(?:[_.\\/@+=:\-]+[\p{L}\p{M}\p{N}_]+)+
        )
        """#, options: .allowCommentsAndWhitespace)

    /// Proteção estrita (usada em `VocabularyReplacements` para permitir aliases
    /// explícitos com hífen/barra/ponto como `z-speak`, `anti-gravity`, `ci/cd`):
    /// protege sempre code fences, inline code, URLs, paths explícitos, flags e
    /// identificadores `snake_case` ou atribuições (`_`, `=`, `@`, `+`, `:`, `\`).
    private static let strictPattern = try! NSRegularExpression(pattern: #"""
        (?s:```.*?```)|`[^`\r\n]+`|
        (?<![\p{L}\p{M}\p{N}_])(?:
            [a-zA-Z][a-zA-Z0-9+.\-]*://[^\s<>"'`]*[^\s<>"'`.,;:!?)]
            |(?:~|\.{1,2})?[\\/][\p{L}\p{M}\p{N}_]+(?:[_.\\/@+=:\-]+[\p{L}\p{M}\p{N}_]+)*
            |--?[\p{L}][\p{L}\p{M}\p{N}_]*(?:[_.\\/@+=:\-]+[\p{L}\p{M}\p{N}_]+)*
            |_+[\p{L}\p{M}\p{N}]+(?:[_.\\/@+=:\-]+[\p{L}\p{M}\p{N}_]+)*
            |[\p{L}\p{M}\p{N}]+(?:[\-/.][\p{L}\p{M}\p{N}]+)*(?:[_=@+:\\]+[\p{L}\p{M}\p{N}_]+(?:[_.\\/@+=:\-]+[\p{L}\p{M}\p{N}_]+)*)+
        )
        """#, options: .allowCommentsAndWhitespace)

    static func ranges(in text: String) -> [NSRange] {
        pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).map(\.range)
    }

    static func strictTechnicalRanges(in text: String) -> [NSRange] {
        strictPattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).map(\.range)
    }
}
