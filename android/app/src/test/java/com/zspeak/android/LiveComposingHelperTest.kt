package com.zspeak.android

import org.junit.Assert.assertEquals
import org.junit.Test

class LiveComposingHelperTest {
    @Test
    fun onlyTheOriginalVisibleEditorCanReceiveAResultAutomatically() {
        assertEquals(true, LiveComposingHelper.canInsertAutomatically(8, 8, visible = true))
        assertEquals(false, LiveComposingHelper.canInsertAutomatically(7, 8, visible = true))
        assertEquals(false, LiveComposingHelper.canInsertAutomatically(8, 8, visible = false))
        assertEquals(false, LiveComposingHelper.canInsertAutomatically(null, 8, visible = true))
    }


    @Test
    fun formatForInlineInsertHandlesSpacingAndPunctuation() {
        // Campo vazio ou whitespace/abertura antes do cursor não recebe espaço extra.
        assertEquals("olá mundo", LiveComposingHelper.formatForInlineInsert("  olá mundo  ", null))
        assertEquals("mundo", LiveComposingHelper.formatForInlineInsert("mundo", ' '))
        assertEquals("mundo", LiveComposingHelper.formatForInlineInsert("mundo", '\n'))
        assertEquals("mundo", LiveComposingHelper.formatForInlineInsert("mundo", '('))
        assertEquals("mundo", LiveComposingHelper.formatForInlineInsert("mundo", '['))

        // Após palavra ou pontuação já finalizada, prefixa um espaço.
        assertEquals(" mundo", LiveComposingHelper.formatForInlineInsert("mundo", 'á'))
        assertEquals(" Tudo bem", LiveComposingHelper.formatForInlineInsert("Tudo bem", '.'))

        // Pontuação de fechamento no início do ditado não recebe espaço antes.
        assertEquals(". Tudo bem", LiveComposingHelper.formatForInlineInsert(". Tudo bem", 'a'))
        assertEquals(", tudo bem", LiveComposingHelper.formatForInlineInsert(", tudo bem", 'a'))
        assertEquals("! Que bom", LiveComposingHelper.formatForInlineInsert("! Que bom", 'a'))
        assertEquals("? Sério", LiveComposingHelper.formatForInlineInsert("? Sério", 'a'))
        assertEquals(") fim", LiveComposingHelper.formatForInlineInsert(") fim", 'a'))
        assertEquals("] fim", LiveComposingHelper.formatForInlineInsert("] fim", 'a'))

        // Texto vazio ou só espaços retorna vazio.
        assertEquals("", LiveComposingHelper.formatForInlineInsert("   ", 'a'))
        assertEquals("", LiveComposingHelper.formatForInlineInsert("", null))
    }

    @Test
    fun keyboardLayoutModelProvidesPtBrQwertyShiftAndSymbols() {
        val lower = KeyboardLayoutModel.rowsFor(KeyboardLayer.LETTERS, ShiftState.OFF)
        assertEquals(listOf("q", "w", "e", "r", "t", "y", "u", "i", "o", "p"), lower[0])
        assertEquals(listOf("a", "s", "d", "f", "g", "h", "j", "k", "l", "ç"), lower[1])
        assertEquals(listOf("z", "x", "c", "v", "b", "n", "m"), lower[2])
        assertEquals("123", KeyboardLayoutModel.layerToggleLabel(KeyboardLayer.LETTERS))

        val onceUpper = KeyboardLayoutModel.rowsFor(KeyboardLayer.LETTERS, ShiftState.ONCE)
        assertEquals(listOf("Q", "W", "E", "R", "T", "Y", "U", "I", "O", "P"), onceUpper[0])
        assertEquals(listOf("A", "S", "D", "F", "G", "H", "J", "K", "L", "Ç"), onceUpper[1])
        assertEquals(listOf("Z", "X", "C", "V", "B", "N", "M"), onceUpper[2])

        val capsUpper = KeyboardLayoutModel.rowsFor(KeyboardLayer.LETTERS, ShiftState.CAPS_LOCK)
        assertEquals("Ç", capsUpper[1].last())

        val symbols = KeyboardLayoutModel.rowsFor(KeyboardLayer.SYMBOLS, ShiftState.ONCE)
        assertEquals(listOf("1", "2", "3", "4", "5", "6", "7", "8", "9", "0"), symbols[0])
        assertEquals(listOf("@", "#", "$", "%", "&", "-", "+", "(", ")", "/"), symbols[1])
        assertEquals(listOf("*", "\"", "'", ":", ";", "!", "?"), symbols[2])
        assertEquals("ABC", KeyboardLayoutModel.layerToggleLabel(KeyboardLayer.SYMBOLS))
    }
}
