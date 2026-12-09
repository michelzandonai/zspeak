package com.zspeak.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class VoiceRibbonMathTest {

    @Test
    fun nextSmoothedLevelAppliesAttackDecayAndClamping() {
        val noise = VoiceRibbonMath.nextSmoothedLevel(0.08f, 0.0f)
        assertEquals(0.0f, noise, 0.001f)

        val attack = VoiceRibbonMath.nextSmoothedLevel(0.55f, 0.0f)
        assertTrue("Ataque moderado sem saturar (0.18..0.45), obtido $attack", attack in 0.18f..0.45f)

        val decay = VoiceRibbonMath.nextSmoothedLevel(0.0f, 0.8f)
        assertTrue(decay > 0.5f && decay < 0.8f)

        assertEquals(1.0f, VoiceRibbonMath.nextSmoothedLevel(2.5f, 1.0f), 0.001f)
        assertEquals(0.0f, VoiceRibbonMath.nextSmoothedLevel(-1.0f, 0.0f), 0.001f)
    }

    @Test
    fun smoothedProfileAndEdgeEnvelopeKeepContinuousEnds() {
        val smoothed = VoiceRibbonMath.smoothedProfile(floatArrayOf(0.0f, 1.0f, 0.0f))
        assertEquals(0.56f, smoothed[1], 0.01f)

        assertEquals(0.0f, VoiceRibbonMath.edgeEnvelope(0.0f), 0.001f)
        assertEquals(1.0f, VoiceRibbonMath.edgeEnvelope(0.5f), 0.001f)
        assertEquals(0.0f, VoiceRibbonMath.edgeEnvelope(1.0f), 0.001f)
    }
}
