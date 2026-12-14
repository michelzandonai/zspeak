package com.zspeak.android

import java.util.Locale

enum class KeyboardLayer {
    LETTERS,
    SYMBOLS,
}

enum class ShiftState {
    OFF,
    ONCE,
    CAPS_LOCK,
}

/** Regras puras de formatação para inserção inline via `setComposingText` / `commitText`. */
object LiveComposingHelper {

    /** Um resultado atrasado nunca deve ir automaticamente para outro campo de texto. */
    fun canInsertAutomatically(
        originalEditor: Long?,
        currentEditor: Long,
        visible: Boolean,
    ): Boolean = visible && originalEditor != null && originalEditor == currentEditor

    private val OPENING_CHARS_WITHOUT_SPACE = setOf(
        '(', '[', '{', '<', '"', '\'', '“', '‘', '/', '-', '—', '#',
    )

    private val CLOSING_PUNCTUATION = setOf(
        '.', ',', '!', '?', ';', ':', ')', ']', '}',
    )

    /**
     * Faz trim do texto transcrito e decide se precisa prefixar espaço antes de inserir
     * no cursor atual, evitando espaço após início de campo, whitespace, abertura de
     * parênteses/aspas ou antes de pontuação de fechamento.
     */
    fun formatForInlineInsert(rawText: String, charBeforeCursor: Char?): String {
        val trimmed = rawText.trim()
        if (trimmed.isEmpty()) return ""

        val needsLeadingSpace = charBeforeCursor != null &&
            !charBeforeCursor.isWhitespace() &&
            charBeforeCursor !in OPENING_CHARS_WITHOUT_SPACE &&
            trimmed.first() !in CLOSING_PUNCTUATION

        return if (needsLeadingSpace) " $trimmed" else trimmed
    }
}

/** Modelo de camadas e rótulos do teclado QWERTY PT-BR (com `ç`) e símbolos `123`. */
object KeyboardLayoutModel {

    private val PT_BR: Locale = Locale.forLanguageTag("pt-BR")

    private val lettersRows: List<List<String>> = listOf(
        listOf("q", "w", "e", "r", "t", "y", "u", "i", "o", "p"),
        listOf("a", "s", "d", "f", "g", "h", "j", "k", "l", "ç"),
        listOf("z", "x", "c", "v", "b", "n", "m"),
    )

    private val symbolsRows: List<List<String>> = listOf(
        listOf("1", "2", "3", "4", "5", "6", "7", "8", "9", "0"),
        listOf("@", "#", "$", "%", "&", "-", "+", "(", ")", "/"),
        listOf("*", "\"", "'", ":", ";", "!", "?"),
    )

    fun rowsFor(layer: KeyboardLayer, shiftState: ShiftState = ShiftState.OFF): List<List<String>> {
        return when (layer) {
            KeyboardLayer.LETTERS -> {
                val upper = shiftState != ShiftState.OFF
                lettersRows.map { row ->
                    if (upper) row.map { it.uppercase(PT_BR) } else row
                }
            }
            KeyboardLayer.SYMBOLS -> symbolsRows
        }
    }

    fun layerToggleLabel(layer: KeyboardLayer): String = when (layer) {
        KeyboardLayer.LETTERS -> "123"
        KeyboardLayer.SYMBOLS -> "ABC"
    }
}
