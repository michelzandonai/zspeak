package com.zspeak.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class FloatingOverlayMathTest {

    @Test
    fun formatElapsedFormatsMinutesAndHoursWithClamp() {
        assertEquals("00:00", FloatingOverlayMath.formatElapsed(-100L))
        assertEquals("00:00", FloatingOverlayMath.formatElapsed(0L))
        assertEquals("00:09", FloatingOverlayMath.formatElapsed(9_500L))
        assertEquals("01:05", FloatingOverlayMath.formatElapsed(65_000L))
        assertEquals("1:01:05", FloatingOverlayMath.formatElapsed(3_665_000L))
    }

    @Test
    fun snapToEdgeChoosesNearestHorizontalSideWithMargin() {
        val left = FloatingOverlayMath.snapToEdgeX(
            currentX = 120,
            viewWidth = 200,
            screenWidth = 1080,
            marginPx = 24,
        )
        assertEquals(24 to false, left)

        val right = FloatingOverlayMath.snapToEdgeX(
            currentX = 620,
            viewWidth = 200,
            screenWidth = 1080,
            marginPx = 24,
        )
        assertEquals(856 to true, right)
    }

    @Test
    fun clampYAndComputeRatioStayWithinSafeBounds() {
        assertEquals(
            80,
            FloatingOverlayMath.clampY(
                rawY = -40,
                viewHeight = 100,
                screenHeight = 2400,
                topMarginPx = 80,
                bottomMarginPx = 80,
            ),
        )
        assertEquals(
            2220,
            FloatingOverlayMath.clampY(
                rawY = 2350,
                viewHeight = 100,
                screenHeight = 2400,
                topMarginPx = 80,
                bottomMarginPx = 80,
            ),
        )
        assertEquals(0.08f, FloatingOverlayMath.computeYRatio(y = 0, screenHeight = 2400), 0.0001f)
        assertEquals(0.50f, FloatingOverlayMath.computeYRatio(y = 1200, screenHeight = 2400), 0.0001f)
        assertEquals(0.85f, FloatingOverlayMath.computeYRatio(y = 2300, screenHeight = 2400), 0.0001f)
    }

    @Test
    fun isDragMovementDistinguishesTapFromDrag() {
        assertFalse(FloatingOverlayMath.isDragMovement(dx = 4f, dy = 6f, touchSlopPx = 12f))
        assertTrue(FloatingOverlayMath.isDragMovement(dx = 15f, dy = 0f, touchSlopPx = 12f))
        assertTrue(FloatingOverlayMath.isDragMovement(dx = 9f, dy = 9f, touchSlopPx = 12f))
    }
}
