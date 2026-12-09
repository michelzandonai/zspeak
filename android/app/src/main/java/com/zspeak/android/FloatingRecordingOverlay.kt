package com.zspeak.android

import android.animation.ValueAnimator
import android.content.Context
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import android.util.TypedValue
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.WindowManager
import android.view.animation.DecelerateInterpolator
import android.widget.LinearLayout
import android.widget.TextView
import kotlin.math.hypot

/** Funções puras de formatação e posicionamento do ícone flutuante de gravação. */
object FloatingOverlayMath {

    fun formatElapsed(elapsedMs: Long): String {
        val totalSeconds = (elapsedMs.coerceAtLeast(0L) / 1000L).toInt()
        val hours = totalSeconds / 3600
        val minutes = (totalSeconds % 3600) / 60
        val seconds = totalSeconds % 60
        return if (hours > 0) {
            String.format("%d:%02d:%02d", hours, minutes, seconds)
        } else {
            String.format("%02d:%02d", minutes, seconds)
        }
    }

    fun snapToEdgeX(
        currentX: Int,
        viewWidth: Int,
        screenWidth: Int,
        marginPx: Int,
    ): Pair<Int, Boolean> {
        val safeWidth = viewWidth.coerceAtLeast(1)
        val maxLeft = (screenWidth - safeWidth - marginPx).coerceAtLeast(marginPx)
        val center = currentX + safeWidth / 2
        val snapRight = center >= screenWidth / 2
        val targetX = if (snapRight) maxLeft else marginPx
        return targetX to snapRight
    }

    fun clampY(
        rawY: Int,
        viewHeight: Int,
        screenHeight: Int,
        topMarginPx: Int,
        bottomMarginPx: Int,
    ): Int {
        val maxY = (screenHeight - viewHeight.coerceAtLeast(1) - bottomMarginPx).coerceAtLeast(topMarginPx)
        return rawY.coerceIn(topMarginPx, maxY)
    }

    fun computeYRatio(y: Int, screenHeight: Int): Float {
        if (screenHeight <= 0) return 0.38f
        return (y.toFloat() / screenHeight.toFloat()).coerceIn(0.08f, 0.85f)
    }

    fun isDragMovement(dx: Float, dy: Float, touchSlopPx: Float): Boolean {
        return hypot(dx.toDouble(), dy.toDouble()) > touchSlopPx.toDouble()
    }
}

/**
 * Pílula flutuante arrastável exibida sobre outros apps enquanto a gravação continua com o
 * teclado minimizado. Mostra o ponto vermelho pulsante e o cronômetro ao vivo; um toque tenta
 * reabrir o teclado.
 */
class FloatingRecordingOverlay(
    private val context: Context,
    private val onTapRestore: () -> Unit,
    private val onPositionSaved: (snapRight: Boolean, yRatio: Float) -> Unit,
) {
    private val windowManager = context.getSystemService(Context.WINDOW_SERVICE) as? WindowManager
    private val mainHandler = Handler(Looper.getMainLooper())
    private val touchSlopPx = ViewConfiguration.get(context).scaledTouchSlop.toFloat().coerceAtLeast(8f)

    private var containerView: LinearLayout? = null
    private var dotView: View? = null
    private var timerTextView: TextView? = null
    private var layoutParams: WindowManager.LayoutParams? = null
    private var pulseAnimator: ValueAnimator? = null
    private var snapAnimator: ValueAnimator? = null
    private var startedElapsedMs: Long = 0L
    private var isShowing = false

    private val timerTickRunnable = object : Runnable {
        override fun run() {
            if (!isShowing) return
            updateTimerText()
            mainHandler.postDelayed(this, TIMER_REFRESH_MS)
        }
    }

    fun show(startedElapsedMs: Long, snapRight: Boolean, yRatio: Float): Boolean {
        if (!Settings.canDrawOverlays(context)) return false
        val wm = windowManager ?: return false

        this.startedElapsedMs = startedElapsedMs
        if (isShowing && containerView != null) {
            updateTimerText()
            return true
        }

        val view = buildView()
        val metrics = context.resources.displayMetrics
        val screenWidth = metrics.widthPixels
        val screenHeight = metrics.heightPixels
        val marginPx = dpToPx(12)
        val topMarginPx = dpToPx(48)
        val bottomMarginPx = dpToPx(48)

        view.measure(
            View.MeasureSpec.makeMeasureSpec(screenWidth, View.MeasureSpec.AT_MOST),
            View.MeasureSpec.makeMeasureSpec(screenHeight, View.MeasureSpec.AT_MOST),
        )
        val measuredW = view.measuredWidth.coerceAtLeast(dpToPx(92))
        val measuredH = view.measuredHeight.coerceAtLeast(dpToPx(40))

        val initialX = if (snapRight) {
            (screenWidth - measuredW - marginPx).coerceAtLeast(marginPx)
        } else {
            marginPx
        }
        val initialY = FloatingOverlayMath.clampY(
            rawY = (screenHeight * yRatio).toInt(),
            viewHeight = measuredH,
            screenHeight = screenHeight,
            topMarginPx = topMarginPx,
            bottomMarginPx = bottomMarginPx,
        )

        val windowType = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
        } else {
            @Suppress("DEPRECATION")
            WindowManager.LayoutParams.TYPE_PHONE
        }

        val params = WindowManager.LayoutParams(
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.WRAP_CONTENT,
            windowType,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            x = initialX
            y = initialY
        }

        val attached = runCatching {
            wm.addView(view, params)
            true
        }.getOrDefault(false)

        if (!attached) {
            return false
        }

        containerView = view
        layoutParams = params
        isShowing = true
        updateTimerText()
        startPulseAnimation()
        mainHandler.removeCallbacks(timerTickRunnable)
        mainHandler.postDelayed(timerTickRunnable, TIMER_REFRESH_MS)
        return true
    }

    fun hide() {
        isShowing = false
        mainHandler.removeCallbacks(timerTickRunnable)
        pulseAnimator?.cancel()
        pulseAnimator = null
        snapAnimator?.cancel()
        snapAnimator = null

        val view = containerView
        containerView = null
        dotView = null
        timerTextView = null
        layoutParams = null

        if (view != null) {
            runCatching {
                windowManager?.removeViewImmediate(view)
            }.onFailure {
                runCatching { windowManager?.removeView(view) }
            }
        }
    }

    private fun buildView(): LinearLayout {
        val pillBg = GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            cornerRadius = dpToPx(20).toFloat()
            setColor(Color.parseColor("#EB181A20"))
            setStroke(dpToPx(1), Color.parseColor("#80EF4444"))
        }

        val dotBg = GradientDrawable().apply {
            shape = GradientDrawable.OVAL
            setColor(Color.parseColor("#EF4444"))
        }

        val dot = View(context).apply {
            background = dotBg
            layoutParams = LinearLayout.LayoutParams(dpToPx(9), dpToPx(9)).apply {
                marginEnd = dpToPx(7)
            }
        }

        val timer = TextView(context).apply {
            text = "00:00"
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            typeface = Typeface.MONOSPACE
            setTypeface(typeface, Typeface.BOLD)
            includeFontPadding = false
        }

        val container = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = pillBg
            elevation = dpToPx(8).toFloat()
            minimumHeight = dpToPx(40)
            setPadding(dpToPx(12), dpToPx(8), dpToPx(12), dpToPx(8))
            contentDescription = "Gravação ativa do zspeak. Toque para voltar ao teclado ou arraste para mover."
            addView(dot)
            addView(timer)
        }

        attachDragAndTapListener(container)
        dotView = dot
        timerTextView = timer
        return container
    }

    private fun attachDragAndTapListener(view: View) {
        var downRawX = 0f
        var downRawY = 0f
        var startX = 0
        var startY = 0
        var isDragging = false

        view.setOnTouchListener { target, event ->
            val params = layoutParams ?: return@setOnTouchListener false
            val wm = windowManager ?: return@setOnTouchListener false
            val metrics = context.resources.displayMetrics
            val screenWidth = metrics.widthPixels
            val screenHeight = metrics.heightPixels
            val viewWidth = target.width.coerceAtLeast(dpToPx(92))
            val viewHeight = target.height.coerceAtLeast(dpToPx(40))
            val marginPx = dpToPx(10)
            val topMarginPx = dpToPx(36)
            val bottomMarginPx = dpToPx(36)

            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    snapAnimator?.cancel()
                    downRawX = event.rawX
                    downRawY = event.rawY
                    startX = params.x
                    startY = params.y
                    isDragging = false
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = event.rawX - downRawX
                    val dy = event.rawY - downRawY
                    if (!isDragging && FloatingOverlayMath.isDragMovement(dx, dy, touchSlopPx)) {
                        isDragging = true
                    }
                    if (isDragging) {
                        val maxLeft = (screenWidth - viewWidth - marginPx).coerceAtLeast(marginPx)
                        params.x = (startX + dx.toInt()).coerceIn(marginPx, maxLeft)
                        params.y = FloatingOverlayMath.clampY(
                            rawY = startY + dy.toInt(),
                            viewHeight = viewHeight,
                            screenHeight = screenHeight,
                            topMarginPx = topMarginPx,
                            bottomMarginPx = bottomMarginPx,
                        )
                        runCatching { wm.updateViewLayout(target, params) }
                    }
                    true
                }
                MotionEvent.ACTION_UP -> {
                    if (isDragging) {
                        val (targetX, snappedRight) = FloatingOverlayMath.snapToEdgeX(
                            currentX = params.x,
                            viewWidth = viewWidth,
                            screenWidth = screenWidth,
                            marginPx = dpToPx(12),
                        )
                        val yRatio = FloatingOverlayMath.computeYRatio(params.y, screenHeight)
                        onPositionSaved(snappedRight, yRatio)
                        animateSnapX(target, params, targetX)
                    } else {
                        onTapRestore()
                    }
                    true
                }
                MotionEvent.ACTION_CANCEL -> {
                    true
                }
                else -> false
            }
        }
    }

    private fun animateSnapX(
        target: View,
        params: WindowManager.LayoutParams,
        targetX: Int,
    ) {
        val wm = windowManager ?: return
        val fromX = params.x
        if (fromX == targetX) return
        snapAnimator?.cancel()
        snapAnimator = ValueAnimator.ofInt(fromX, targetX).apply {
            duration = 180L
            interpolator = DecelerateInterpolator()
            addUpdateListener { anim ->
                if (!isShowing) return@addUpdateListener
                params.x = anim.animatedValue as Int
                runCatching { wm.updateViewLayout(target, params) }
            }
            start()
        }
    }

    private fun startPulseAnimation() {
        val dot = dotView ?: return
        pulseAnimator?.cancel()
        pulseAnimator = ValueAnimator.ofFloat(0.35f, 1.0f).apply {
            duration = 700L
            repeatCount = ValueAnimator.INFINITE
            repeatMode = ValueAnimator.REVERSE
            addUpdateListener { anim ->
                dot.alpha = anim.animatedValue as Float
            }
            start()
        }
    }

    private fun updateTimerText() {
        val elapsed = SystemClock.elapsedRealtime() - startedElapsedMs
        timerTextView?.text = FloatingOverlayMath.formatElapsed(elapsed)
    }

    private fun dpToPx(dp: Int): Int {
        return TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_DIP,
            dp.toFloat(),
            context.resources.displayMetrics,
        ).toInt()
    }

    companion object {
        private const val TIMER_REFRESH_MS = 500L
    }
}
