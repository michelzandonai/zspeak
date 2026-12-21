package com.zspeak.android

import java.util.Locale

internal data class ProtectedSpan(
    val start: Int,
    val length: Int,
    val isHardLiteral: Boolean,
) {
    val end: Int get() = start + length
}

/**
 * Identifica trechos em sintaxe técnica (blocos de código, backticks, URLs, caminhos,
 * flags CLI, identificadores snake_case e compostos pontuados) para evitar corrupção.
 */
internal object AndroidTextLiteralProtection {
    private val hardLiteralPattern = Regex(
        """(?s:```.*?```)|`[^`\r\n]+`|(?<![\p{L}\p{M}\p{N}_])(?:[a-zA-Z][a-zA-Z0-9+.\-]*://[^\s<>"'`]*[^\s<>"'`.,;:!?)]|[a-zA-Z]:\\[^\s<>"'`]+|(?:~|\.{1,2})?[\\/][\p{L}\p{M}\p{N}_]+(?:[_.\\/@+=:\-]+[\p{L}\p{M}\p{N}_]+)*|--?[\p{L}][\p{L}\p{M}\p{N}_]*(?:[_.\\/@+=:\-]+[\p{L}\p{M}\p{N}_]+)*|[\p{L}\p{M}\p{N}]+(?:_[\p{L}\p{M}\p{N}\-]+)+)""",
    )

    private val punctuatedCompoundPattern = Regex(
        """(?<![\p{L}\p{M}\p{N}_])[\p{L}\p{M}\p{N}]+(?:[.\-\\/@+=:]+[\p{L}\p{M}\p{N}]+)+""",
    )

    fun getProtectedSpans(text: String): List<ProtectedSpan> {
        if (text.isEmpty()) return emptyList()
        val hardMatches = hardLiteralPattern.findAll(text).toList()
        val compoundMatches = punctuatedCompoundPattern.findAll(text).toList()
        if (hardMatches.isEmpty() && compoundMatches.isEmpty()) return emptyList()

        val spans = ArrayList<ProtectedSpan>(hardMatches.size + compoundMatches.size)
        for (match in hardMatches) {
            val len = match.range.last - match.range.first + 1
            if (len > 0) {
                spans.add(ProtectedSpan(match.range.first, len, isHardLiteral = true))
            }
        }
        for (match in compoundMatches) {
            val start = match.range.first
            val end = match.range.last + 1
            if (end <= start) continue
            val overlapsHard = spans.any { existing ->
                existing.isHardLiteral && existing.start < end && start < existing.end
            }
            if (!overlapsHard) {
                spans.add(ProtectedSpan(start, end - start, isHardLiteral = false))
            }
        }
        spans.sortWith(compareBy<ProtectedSpan> { it.start }.thenByDescending { it.length })
        return spans
    }

    fun isBlocked(
        spans: List<ProtectedSpan>,
        start: Int,
        length: Int,
        allowExplicitPunctuatedAlias: Boolean,
    ): Boolean {
        val end = start + length
        for (span in spans) {
            if (span.start >= end) break
            if (start < span.end && (span.isHardLiteral || !allowExplicitPunctuatedAlias)) {
                return true
            }
        }
        return false
    }
}

/**
 * Normalização PT-BR leve e determinística para Android, em paridade com macOS/iOS/Windows.
 */
object AndroidPTBRTextNormalizer {
    private val ptBrLocale = Locale("pt", "BR")

    private val whitespaceRegex = Regex("""\s+""")
    private val olamundoRegex = Regex("""\bolamundo\b""", RegexOption.IGNORE_CASE)
    private val malformedQuestionRegex = Regex("""\.\?""")
    private val literalStutterRegex = Regex(
        """\b(a|de|do|da|dos|das|no|na|nos|nas|para|que|o|os)\s+\1\b""",
        RegexOption.IGNORE_CASE,
    )
    private val apiWithArticleRegex = Regex("""\b(a|na|da|pela)\s+PI\b""")
    private val viaMcpSlipRegex = Regex("""(?:\bvia\s+)?\bVMCP\b""", RegexOption.IGNORE_CASE)
    private val iaContextSlipRegex = Regex(
        """\b(parte|central|modelo|ferramenta)\s+de\s+A\b""",
        RegexOption.IGNORE_CASE,
    )

    private val technicalAliases: List<Pair<Regex, String>> = listOf(
        word("pulo request") to "pull request",
        word("postgre sql") to "PostgreSQL",
        word("postgresql") to "PostgreSQL",
        word("kubernetes") to "Kubernetes",
        word("redis") to "Redis",
    )

    private val defaultProtectedLowercaseTerms: Set<String> = setOf(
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
        "cache",
    )

    fun normalize(
        text: String,
        capitalizeSentences: Boolean = true,
        protectedLowercaseTerms: Set<String> = emptySet(),
    ): String {
        val trimmed = text.trim()
        if (trimmed.isEmpty()) return ""

        var result = whitespaceRegex.replace(trimmed, " ")
        result = transformOutsideLiterals(result) { segment ->
            var s = cleanPlainArtifacts(segment)
            s = olamundoRegex.replace(s, "Olá mundo")
            for ((pattern, replacement) in technicalAliases) {
                s = pattern.replace(s, replacement)
            }
            s
        }
        if (!capitalizeSentences || result.isEmpty()) {
            return result
        }
        return capitalizeSentenceStarts(result, protectedLowercaseTerms)
    }

    internal fun cleanDeterministicArtifacts(text: String): String {
        if (text.isEmpty()) return text
        return transformOutsideLiterals(text, ::cleanPlainArtifacts)
    }

    private fun cleanPlainArtifacts(text: String): String {
        if (text.isEmpty()) return text
        var result = malformedQuestionRegex.replace(text, "?")
        result = literalStutterRegex.replace(result, "$1")
        result = apiWithArticleRegex.replace(result, "$1 API")
        result = viaMcpSlipRegex.replace(result, "via MCP")
        result = iaContextSlipRegex.replace(result, "$1 de IA")
        return result
    }

    private fun transformOutsideLiterals(text: String, transform: (String) -> String): String {
        val spans = AndroidTextLiteralProtection.getProtectedSpans(text)
        if (spans.isEmpty()) return transform(text)

        val builder = StringBuilder(text.length)
        var cursor = 0
        for (span in spans) {
            if (span.end <= cursor) continue
            val start = maxOf(span.start, cursor)
            if (cursor < start) {
                builder.append(transform(text.substring(cursor, start)))
            }
            builder.append(text, start, span.end)
            cursor = span.end
        }
        if (cursor < text.length) {
            builder.append(transform(text.substring(cursor)))
        }
        return builder.toString()
    }

    private fun capitalizeSentenceStarts(
        text: String,
        extraLowercaseTerms: Set<String>,
    ): String {
        val spans = AndroidTextLiteralProtection.getProtectedSpans(text)
        var spanIndex = 0
        val builder = StringBuilder(text.length)
        var capitalizeNext = true
        var pendingBoundary = false
        var i = 0

        while (i < text.length) {
            while (spanIndex < spans.size && spans[spanIndex].end <= i) {
                spanIndex++
            }
            if (spanIndex < spans.size && spans[spanIndex].start == i) {
                val span = spans[spanIndex]
                builder.append(text, span.start, span.end)
                i = span.end
                capitalizeNext = false
                pendingBoundary = false
                continue
            }

            val ch = text[i]
            if (capitalizeNext && ch.isLetter()) {
                val tokenEnd = findTokenEnd(text, i)
                val token = text.substring(i, tokenEnd)
                if (shouldPreserveTokenCasing(token, extraLowercaseTerms)) {
                    builder.append(token)
                } else {
                    builder.append(ch.toString().uppercase(ptBrLocale))
                    if (token.length > 1) {
                        builder.append(token, 1, token.length)
                    }
                }
                i = tokenEnd
                capitalizeNext = false
                pendingBoundary = false
                continue
            }

            when {
                ch.isLetterOrDigit() -> {
                    capitalizeNext = false
                    pendingBoundary = false
                }
                ch == '\n' -> {
                    capitalizeNext = true
                    pendingBoundary = false
                }
                ch == '.' || ch == '!' || ch == '?' || ch == '…' -> {
                    pendingBoundary = true
                }
                pendingBoundary && ch.isWhitespace() -> {
                    capitalizeNext = true
                    pendingBoundary = false
                }
            }

            builder.append(ch)
            i++
        }

        return builder.toString()
    }

    private fun findTokenEnd(text: String, start: Int): Int {
        var end = start
        while (end < text.length && (text[end].isLetterOrDigit() || text[end] == '-' || text[end] == '_')) {
            end++
        }
        return end
    }

    private fun shouldPreserveTokenCasing(token: String, extraLowercaseTerms: Set<String>): Boolean {
        if (token.isEmpty()) return false
        if (token[0].isLowerCase() && token.drop(1).any { it.isUpperCase() }) {
            return true
        }
        val lower = token.lowercase(Locale.ROOT)
        return lower in defaultProtectedLowercaseTerms ||
            extraLowercaseTerms.any { it.equals(token, ignoreCase = true) }
    }

    private fun word(value: String): Regex = Regex(
        """(?<![\p{L}\p{N}])${Regex.escape(value)}(?![\p{L}\p{N}])""",
        RegexOption.IGNORE_CASE,
    )
}
