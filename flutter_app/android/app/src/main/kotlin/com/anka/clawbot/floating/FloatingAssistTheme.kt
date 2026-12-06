package com.anka.clawbot

import android.animation.Animator
import android.animation.AnimatorListenerAdapter
import android.animation.ValueAnimator
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.res.Configuration
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PixelFormat
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.SystemClock
import android.text.InputType
import android.text.TextUtils
import android.util.Log
import android.util.TypedValue
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.view.WindowInsets
import android.view.WindowManager
import android.view.animation.DecelerateInterpolator
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.ScrollView
import android.widget.TextView
import kotlin.math.abs
import kotlin.math.roundToInt

internal data class Palette(
    val isDark: Boolean,
    val surface: Int,
    val surfaceAlt: Int,
    val border: Int,
    val text: Int,
    val mutedText: Int,
    val accent: Int,
    val accentSecondary: Int,
    val accentSoft: Int,
    val onAccent: Int,
    val errorBg: Int,
    val errorText: Int,
    val successText: Int,
)


// ── Theme & Metrics Helpers ───────────────────────────────────

internal fun FloatingAssistService.dp(value: Int): Int =
    TypedValue.applyDimension(
        TypedValue.COMPLEX_UNIT_DIP,
        value.toFloat(),
        resources.displayMetrics,
    ).roundToInt()

internal fun FloatingAssistService.dpF(value: Float): Float =
    TypedValue.applyDimension(
        TypedValue.COMPLEX_UNIT_DIP,
        value,
        resources.displayMetrics,
    )

internal fun FloatingAssistService.displaySize(): Pair<Int, Int> {
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
        val bounds = wm.currentWindowMetrics.bounds
        return bounds.width() to bounds.height()
    }
    val dm = resources.displayMetrics
    return dm.widthPixels to dm.heightPixels
}

internal fun FloatingAssistService.safeVerticalInsets(): Pair<Int, Int> {
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
        val insets = wm.currentWindowMetrics.windowInsets.getInsetsIgnoringVisibility(
            WindowInsets.Type.systemBars(),
        )
        return insets.top.coerceAtLeast(dp(24)) to insets.bottom.coerceAtLeast(dp(18))
    }
    return dp(32) to dp(24)
}

internal fun FloatingAssistService.currentPalette(): Palette {
    val sysDark = (resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) ==
        Configuration.UI_MODE_NIGHT_YES
    val isDark = when (FloatingAssistService.cachedThemeMode) {
        "light" -> false
        "dark" -> true
        else -> sysDark
    }
    val isGraphite = FloatingAssistService.cachedThemeAccent == "graphite"
    return if (isDark) {
        Palette(
            isDark = true,
            surface = if (isGraphite) Color.parseColor("#171A20") else Color.parseColor("#161B26"),
            surfaceAlt = if (isGraphite) Color.parseColor("#20242D") else Color.parseColor("#1E2534"),
            border = if (isGraphite) Color.parseColor("#2B313D") else Color.parseColor("#273144"),
            text = Color.parseColor("#F1F5F9"),
            mutedText = Color.parseColor("#94A3B8"),
            accent = if (isGraphite) Color.parseColor("#94A3B8") else Color.parseColor("#3B82F6"),
            accentSecondary = if (isGraphite) Color.parseColor("#475569") else Color.parseColor("#0EA5E9"),
            accentSoft = if (isGraphite) Color.parseColor("#2A303C") else Color.parseColor("#1E2F4D"),
            onAccent = Color.WHITE,
            errorBg = Color.parseColor("#3B1B1E"),
            errorText = Color.parseColor("#FCA5A5"),
            successText = Color.parseColor("#4ADE80"),
        )
    } else {
        Palette(
            isDark = false,
            surface = Color.parseColor("#FFFFFF"),
            surfaceAlt = if (isGraphite) Color.parseColor("#EEF0F3") else Color.parseColor("#EFF3F8"),
            border = if (isGraphite) Color.parseColor("#DCE0E6") else Color.parseColor("#DCE4F0"),
            text = Color.parseColor("#0F172A"),
            mutedText = Color.parseColor("#64748B"),
            accent = if (isGraphite) Color.parseColor("#334155") else Color.parseColor("#2563EB"),
            accentSecondary = if (isGraphite) Color.parseColor("#64748B") else Color.parseColor("#0EA5E9"),
            accentSoft = if (isGraphite) Color.parseColor("#E8ECEF") else Color.parseColor("#E6F0FF"),
            onAccent = Color.WHITE,
            errorBg = Color.parseColor("#FEF2F2"),
            errorText = Color.parseColor("#B91C1C"),
            successText = Color.parseColor("#16A34A"),
        )
    }
}

internal fun FloatingAssistService.onHostForegroundChanged(foreground: Boolean) {
    mainHandler.post {
        if (foreground && longCaptureActive) {
            if (hasCapturedScreenContext()) {
                requestStopLongCaptureAndSummarize()
            } else {
                cancelLongCaptureWithoutSummary()
            }
        }
        if (foreground && menuRoot != null) {
            closeMenu()
        }
        updateBallVisibilityForHost()
    }
}

internal fun FloatingAssistService.updateBallVisibilityForHost() {
    val bv = ballView ?: return
    if (longCaptureActive) {
        bv.visibility = View.INVISIBLE
        return
    }
    val hide = FloatingAssistLogic.shouldHideBall(
        hostAppForeground = FloatingAssistService.hostAppForeground,
        hasOverlayCardOpen = panelRoot != null || menuRoot != null,
    )
    if (hide) {
        cancelPeek()
        snapAnimator?.cancel()
        snapAnimator = null
        isPeeking = false
        ballCircle?.animate()?.cancel()
        ballCircle?.alpha = 1f
        val lp = ballLp
        if (lp != null) {
            val (screenW, _) = displaySize()
            lp.x = FloatingAssistLogic.edgeX(
                left = dockedLeft,
                ballSize = dp(46),
                screenW = screenW,
                margin = dp(10),
                peek = false,
            )
            safeUpdateViewLayout(bv, lp)
        }
        bv.visibility = View.GONE
        return
    }
    bv.visibility = View.VISIBLE
    if (panelRoot == null && menuRoot == null) {
        schedulePeek()
    }
}

internal fun FloatingAssistService.refreshAppearance() {
    mainHandler.post {
        val p = currentPalette()
        ballCircle?.background = buildBallBackground(p)
        panelModelBadge?.text = FloatingAssistService.cachedModelLabel.ifBlank { "ClawChat" }
    }
}


internal class ClawSparkMarkView(context: Context) : View(context) {
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.WHITE
        style = Paint.Style.FILL
    }
    private val path = Path()

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        val w = width.toFloat()
        val h = height.toFloat()
        if (w <= 0f || h <= 0f) return
        val cx = w * 0.47f
        val cy = h * 0.52f
        val r = minOf(w, h) * 0.28f
        val inner = r * 0.28f

        path.reset()
        path.moveTo(cx, cy - r)
        path.quadTo(cx + inner * 0.35f, cy - inner * 0.35f, cx + r, cy)
        path.quadTo(cx + inner * 0.35f, cy + inner * 0.35f, cx, cy + r)
        path.quadTo(cx - inner * 0.35f, cy + inner * 0.35f, cx - r, cy)
        path.quadTo(cx - inner * 0.35f, cy - inner * 0.35f, cx, cy - r)
        path.close()
        canvas.drawPath(path, paint)

        // Secondary crisp accent sparkle dot in upper-right
        canvas.drawCircle(
            w * 0.72f,
            h * 0.29f,
            minOf(w, h) * 0.065f,
            paint,
        )
    }
}
