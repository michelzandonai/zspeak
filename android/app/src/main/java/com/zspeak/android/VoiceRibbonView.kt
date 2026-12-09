package com.zspeak.android

import android.animation.ValueAnimator
import android.content.Context
import android.graphics.Canvas
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Shader
import android.util.AttributeSet
import android.util.TypedValue
import android.view.View
import android.view.animation.LinearInterpolator
import kotlin.math.PI
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.sin

/** Funções matemáticas puras da fita luminosa de voz (espelha a estética do WaveformView do Mac). */
object VoiceRibbonMath {

    fun nextSmoothedLevel(rawRms: Float, previous: Float): Float {
        val clamped = rawRms.coerceIn(0f, 1f)
        val gate = 0.10f
        val normalized = if (clamped <= gate) {
            0f
        } else {
            val rescaled = (clamped - gate) / (1f - gate)
            rescaled.pow(1.15f)
        }
        val alpha = if (normalized >= previous) 0.50f else 0.26f
        return (previous + (normalized - previous) * alpha).coerceIn(0f, 1f)
    }

    fun smoothedProfile(samples: FloatArray): FloatArray {
        if (samples.size < 3) return samples.copyOf()
        val out = FloatArray(samples.size)
        out[0] = samples[0]
        out[samples.lastIndex] = samples[samples.lastIndex]
        for (i in 1 until samples.lastIndex) {
            out[i] = (samples[i - 1] * 0.22f + samples[i] * 0.56f + samples[i + 1] * 0.22f).coerceIn(0f, 1f)
        }
        return out
    }

    fun edgeEnvelope(normalizedX: Float): Float {
        val x = normalizedX.coerceIn(0f, 1f)
        return sin(PI * x.toDouble()).toFloat().coerceAtLeast(0f).pow(0.6f)
    }
}

/** Equalizador vertical em barras brancas estilo Claude movido pelo RMS real do microfone. */
class VoiceRibbonView @JvmOverloads constructor(
    context: Context,
    attrs: AttributeSet? = null,
    defStyleAttr: Int = 0,
) : View(context, attrs, defStyleAttr) {

    private val barCount = 34
    private val history = FloatArray(barCount)

    @Volatile
    private var latestRawLevel: Float = 0f
    private var smoothedLevel: Float = 0f
    private var active = false

    private val barPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
    }
    private val barRect = RectF()
    private val density = context.resources.displayMetrics.density

    private val tickRunnable = object : Runnable {
        override fun run() {
            if (!active) return
            advanceSample()
            invalidate()
            postDelayed(this, SAMPLE_PERIOD_MS)
        }
    }

    fun pushAudioLevel(rms: Float) {
        latestRawLevel = rms.coerceIn(0f, 1f)
    }

    fun setActive(shouldAnimate: Boolean) {
        if (active == shouldAnimate) return
        active = shouldAnimate
        removeCallbacks(tickRunnable)
        if (shouldAnimate) {
            history.fill(0f)
            smoothedLevel = 0f
            latestRawLevel = 0f
            post(tickRunnable)
        } else {
            history.fill(0f)
            smoothedLevel = 0f
            latestRawLevel = 0f
            invalidate()
        }
    }

    override fun onDetachedFromWindow() {
        active = false
        removeCallbacks(tickRunnable)
        super.onDetachedFromWindow()
    }

    private fun advanceSample() {
        smoothedLevel = VoiceRibbonMath.nextSmoothedLevel(latestRawLevel, smoothedLevel)
        for (i in 0 until barCount - 1) {
            history[i] = history[i + 1]
        }
        history[barCount - 1] = smoothedLevel
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        val w = width.toFloat()
        val h = height.toFloat()
        if (w <= 12f || h <= 4f) return

        val profile = VoiceRibbonMath.smoothedProfile(history)
        val barWidth = max(2.2f * density, 2.5f)
        val radius = barWidth / 2f
        val totalBarsWidth = barCount * barWidth
        val spacing = max(1.5f * density, (w - totalBarsWidth) / max(1, barCount - 1).toFloat())
        val centerY = h / 2f
        val minBarHeight = max(barWidth, 2.5f * density)
        val maxBarHeight = max(minBarHeight, h - 2f * density)

        for (i in 0 until barCount) {
            val level = profile[i].coerceIn(0f, 1f)
            val normX = i.toFloat() / max(1, barCount - 1).toFloat()
            val envelope = 0.65f + 0.35f * VoiceRibbonMath.edgeEnvelope(normX)
            val normalized = min(1f, level * envelope)
            val barHeight = minBarHeight + (maxBarHeight - minBarHeight) * normalized
            val x = i * (barWidth + spacing)
            val top = centerY - barHeight / 2f
            val alpha = if (level > 0.04f) ((0.62f + 0.38f * normalized) * 255).toInt() else 107
            barPaint.color = (alpha.coerceIn(70, 255) shl 24) or 0xFFFFFF
            barRect.set(x, top, x + barWidth, top + barHeight)
            canvas.drawRoundRect(barRect, radius, radius, barPaint)
        }
    }

    companion object {
        private const val SAMPLE_PERIOD_MS = 45L
    }
}

/** Fio fino animado exibido logo abaixo da barra superior durante transcrição/prévia. */
class LoadingHairlineView @JvmOverloads constructor(
    context: Context,
    attrs: AttributeSet? = null,
    defStyleAttr: Int = 0,
) : View(context, attrs, defStyleAttr) {

    private var loading = false
    private var progress = 0f
    private var animator: ValueAnimator? = null

    private val basePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
        color = 0x2638BDF8
    }

    private val beamPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
    }

    fun setLoading(shouldLoad: Boolean) {
        if (loading == shouldLoad) return
        loading = shouldLoad
        animator?.cancel()
        animator = null
        if (shouldLoad) {
            progress = 0f
            animator = ValueAnimator.ofFloat(0f, 1f).apply {
                duration = 1100L
                repeatCount = ValueAnimator.INFINITE
                repeatMode = ValueAnimator.RESTART
                interpolator = LinearInterpolator()
                addUpdateListener { valueAnimator ->
                    progress = valueAnimator.animatedValue as Float
                    invalidate()
                }
                start()
            }
        } else {
            progress = 0f
            invalidate()
        }
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val defaultHeightPx = TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_DIP,
            2.5f,
            resources.displayMetrics,
        ).toInt().coerceAtLeast(1)
        val width = resolveSize(suggestedMinimumWidth, widthMeasureSpec)
        val height = resolveSize(defaultHeightPx, heightMeasureSpec)
        setMeasuredDimension(width, height)
    }

    override fun onDetachedFromWindow() {
        loading = false
        animator?.cancel()
        animator = null
        invalidate()
        super.onDetachedFromWindow()
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        if (!loading) return
        val w = width.toFloat()
        val h = height.toFloat()
        if (w <= 0f || h <= 0f) return

        val radius = h / 2f
        canvas.drawRoundRect(0f, 0f, w, h, radius, radius, basePaint)

        val beamWidth = max(w * 0.38f, 24f)
        val startX = -beamWidth + (w + beamWidth) * progress
        val endX = startX + beamWidth
        beamPaint.shader = LinearGradient(
            startX,
            0f,
            endX,
            0f,
            intArrayOf(
                0x003B82F6,
                0xFF3B82F6.toInt(),
                0xFF7DD3FC.toInt(),
                0xFF3B82F6.toInt(),
                0x003B82F6,
            ),
            floatArrayOf(0f, 0.25f, 0.5f, 0.75f, 1f),
            Shader.TileMode.CLAMP,
        )
        canvas.drawRoundRect(0f, 0f, w, h, radius, radius, beamPaint)
    }
}
