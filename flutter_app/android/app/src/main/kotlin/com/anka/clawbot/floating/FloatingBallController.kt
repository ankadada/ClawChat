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

// ── Floating Ball View & Gesture Physics ──────────────────────

internal fun FloatingAssistService.buildBallBackground(p: Palette): GradientDrawable {
    return GradientDrawable(
        GradientDrawable.Orientation.TL_BR,
        intArrayOf(p.accent, p.accentSecondary),
    ).apply {
        shape = GradientDrawable.OVAL
        setStroke(dp(1), Color.argb(145, 255, 255, 255))
    }
}

internal fun FloatingAssistService.showBall() {
    if (!FloatingAssistService.hasOverlayPermission(this) || ballView != null) return
    val p = currentPalette()
    val ballSize = dp(46)
    val (screenW, screenH) = displaySize()
    val (topInset, bottomInset) = safeVerticalInsets()

    val circle = FrameLayout(this).apply {
        background = buildBallBackground(p)
        elevation = dpF(6f)
        addView(
            ClawSparkMarkView(this@showBall),
            FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT,
            ),
        )
    }
    val container = FrameLayout(this).apply {
        clipChildren = false
        clipToPadding = false
        contentDescription = "ClawChat 悬浮助手"
        addView(
            circle,
            FrameLayout.LayoutParams(ballSize, ballSize),
        )
    }

    val initX = FloatingAssistLogic.edgeX(
        left = dockedLeft,
        ballSize = ballSize,
        screenW = screenW,
        margin = dp(10),
        peek = false,
    )
    val initY = FloatingAssistLogic.clampY(
        y = (screenH * 0.42f).roundToInt(),
        ballSize = ballSize,
        screenH = screenH,
        topInset = topInset,
        bottomInset = bottomInset,
    )

    val lp = WindowManager.LayoutParams(
        ballSize,
        ballSize,
        WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
        WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
            WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS or
            WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
        PixelFormat.TRANSLUCENT,
    ).apply {
        gravity = Gravity.TOP or Gravity.START
        x = initX
        y = initY
    }

    attachBallTouchListener(container, circle, lp, ballSize)

    try {
        wm.addView(container, lp)
        ballView = container
        ballCircle = circle
        ballLp = lp
        schedulePeek()
    } catch (e: Exception) {
        Log.w(FloatingAssistService.TAG, "Unable to add floating ball overlay: ${e.message}")
        stopSelf()
    }
}

internal fun FloatingAssistService.attachBallTouchListener(
    container: FrameLayout,
    circle: FrameLayout,
    lp: WindowManager.LayoutParams,
    ballSize: Int,
) {
    var downRawX = 0f
    var downRawY = 0f
    var startX = 0
    var startY = 0
    var dragging = false
    var suppressMenuToggleOnUp = false

    container.setOnTouchListener { _, event ->
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                cancelPeek()
                snapAnimator?.cancel()
                val elapsedSinceOutsideClose = if (menuClosedByOutsideAtMs > 0L) {
                    SystemClock.uptimeMillis() - menuClosedByOutsideAtMs
                } else {
                    Long.MAX_VALUE
                }
                suppressMenuToggleOnUp = FloatingAssistLogic.shouldSuppressMenuReopenOnTap(
                    menuOpenOnDown = menuRoot != null,
                    elapsedSinceOutsideCloseMs = elapsedSinceOutsideClose,
                )
                if (isPeeking) {
                    isPeeking = false
                    circle.animate().alpha(1f).setDuration(110).start()
                }
                circle.animate().scaleX(0.92f).scaleY(0.92f).setDuration(80).start()
                downRawX = event.rawX
                downRawY = event.rawY
                startX = lp.x
                startY = lp.y
                dragging = false
                inDismissTarget = false
                true
            }
            MotionEvent.ACTION_MOVE -> {
                val dx = event.rawX - downRawX
                val dy = event.rawY - downRawY
                if (!dragging && (abs(dx) > touchSlop || abs(dy) > touchSlop)) {
                    dragging = true
                    suppressMenuToggleOnUp = false
                    closeMenu()
                    showDismissTarget()
                }
                if (dragging) {
                    val (screenW, screenH) = displaySize()
                    val (topInset, bottomInset) = safeVerticalInsets()
                    lp.x = (startX + dx).roundToInt()
                        .coerceIn(-ballSize / 2, screenW - ballSize / 2)
                    lp.y = FloatingAssistLogic.clampY(
                        y = (startY + dy).roundToInt(),
                        ballSize = ballSize,
                        screenH = screenH,
                        topInset = topInset,
                        bottomInset = bottomInset / 2,
                    )
                    safeUpdateViewLayout(container, lp)
                    updateDismissHover(
                        ballCenterX = lp.x + ballSize / 2f,
                        ballCenterY = lp.y + ballSize / 2f,
                        screenW = screenW,
                        screenH = screenH,
                        bottomInset = bottomInset,
                    )
                }
                true
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                circle.animate().scaleX(1f).scaleY(1f).setDuration(110).start()
                val shouldDismiss = dragging && inDismissTarget && event.actionMasked == MotionEvent.ACTION_UP
                hideDismissTarget(immediate = false)
                if (shouldDismiss) {
                    notifyDartStoppedByUser()
                    stopSelf()
                    return@setOnTouchListener true
                }
                if (dragging) {
                    val (screenW, screenH) = displaySize()
                    val (topInset, bottomInset) = safeVerticalInsets()
                    dockedLeft = FloatingAssistLogic.dockLeft(lp.x, ballSize, screenW)
                    val targetX = FloatingAssistLogic.edgeX(
                        left = dockedLeft,
                        ballSize = ballSize,
                        screenW = screenW,
                        margin = dp(10),
                        peek = false,
                    )
                    val targetY = FloatingAssistLogic.clampY(
                        y = lp.y,
                        ballSize = ballSize,
                        screenH = screenH,
                        topInset = topInset,
                        bottomInset = bottomInset,
                    )
                    animateBallTo(lp, container, targetX, targetY) {
                        schedulePeek()
                    }
                } else if (event.actionMasked == MotionEvent.ACTION_UP) {
                    if (suppressMenuToggleOnUp) {
                        suppressMenuToggleOnUp = false
                        menuClosedByOutsideAtMs = 0L
                        closeMenu()
                        val (screenW, screenH) = displaySize()
                        val (topInset, bottomInset) = safeVerticalInsets()
                        val targetX = FloatingAssistLogic.edgeX(
                            left = dockedLeft,
                            ballSize = ballSize,
                            screenW = screenW,
                            margin = dp(10),
                            peek = false,
                        )
                        val targetY = FloatingAssistLogic.clampY(
                            y = lp.y,
                            ballSize = ballSize,
                            screenH = screenH,
                            topInset = topInset,
                            bottomInset = bottomInset,
                        )
                        animateBallTo(lp, container, targetX, targetY) {
                            schedulePeek()
                        }
                    } else {
                        handleBallTap()
                    }
                } else {
                    // ACTION_CANCEL (e.g. system edge-back gesture interrupted tap):
                    // snap cleanly back to resting edge and re-arm auto-peek.
                    suppressMenuToggleOnUp = false
                    val (screenW, screenH) = displaySize()
                    val (topInset, bottomInset) = safeVerticalInsets()
                    val targetX = FloatingAssistLogic.edgeX(
                        left = dockedLeft,
                        ballSize = ballSize,
                        screenW = screenW,
                        margin = dp(10),
                        peek = false,
                    )
                    val targetY = FloatingAssistLogic.clampY(
                        y = lp.y,
                        ballSize = ballSize,
                        screenH = screenH,
                        topInset = topInset,
                        bottomInset = bottomInset,
                    )
                    animateBallTo(lp, container, targetX, targetY) {
                        schedulePeek()
                    }
                }
                true
            }
            else -> false
        }
    }
}

internal fun FloatingAssistService.handleBallTap() {
    val lp = ballLp ?: return
    val bv = ballView ?: return
    val ballSize = dp(46)
    val (screenW, _) = displaySize()
    val targetX = FloatingAssistLogic.edgeX(
        left = dockedLeft,
        ballSize = ballSize,
        screenW = screenW,
        margin = dp(10),
        peek = false,
    )
    if (lp.x != targetX) {
        animateBallTo(lp, bv, targetX, lp.y) {
            toggleMenu()
        }
    } else {
        toggleMenu()
    }
}

internal fun FloatingAssistService.animateBallTo(
    lp: WindowManager.LayoutParams,
    view: View,
    targetX: Int,
    targetY: Int,
    onEnd: (() -> Unit)? = null,
) {
    snapAnimator?.cancel()
    val fromX = lp.x
    val fromY = lp.y
    if (fromX == targetX && fromY == targetY) {
        onEnd?.invoke()
        return
    }
    var cancelled = false
    snapAnimator = ValueAnimator.ofFloat(0f, 1f).apply {
        duration = 210L
        interpolator = DecelerateInterpolator(1.6f)
        addUpdateListener { anim ->
            val t = anim.animatedValue as Float
            lp.x = (fromX + (targetX - fromX) * t).roundToInt()
            lp.y = (fromY + (targetY - fromY) * t).roundToInt()
            safeUpdateViewLayout(view, lp)
        }
        addListener(object : AnimatorListenerAdapter() {
            override fun onAnimationCancel(animation: Animator) {
                cancelled = true
            }

            override fun onAnimationEnd(animation: Animator) {
                if (!cancelled) {
                    lp.x = targetX
                    lp.y = targetY
                    safeUpdateViewLayout(view, lp)
                    onEnd?.invoke()
                }
            }
        })
        start()
    }
}

internal fun FloatingAssistService.schedulePeek() {
    cancelPeek()
    if (menuRoot != null || panelRoot != null) return
    mainHandler.postDelayed(peekRunnable, FloatingAssistLogic.PEEK_DELAY_MS)
}

internal fun FloatingAssistService.cancelPeek() {
    mainHandler.removeCallbacks(peekRunnable)
}

internal fun FloatingAssistService.animateBallPeek(peek: Boolean) {
    if (menuRoot != null || panelRoot != null) return
    val lp = ballLp ?: return
    val bv = ballView ?: return
    val circle = ballCircle ?: return
    val ballSize = dp(46)
    val (screenW, _) = displaySize()
    isPeeking = peek
    val targetX = FloatingAssistLogic.edgeX(
        left = dockedLeft,
        ballSize = ballSize,
        screenW = screenW,
        margin = dp(10),
        peek = peek,
    )
    circle.animate().alpha(if (peek) 0.62f else 1f).setDuration(200).start()
    animateBallTo(lp, bv, targetX, lp.y)
}

// ── Bottom Dismiss Target (✕) ─────────────────────────────────

internal fun FloatingAssistService.showDismissTarget() {
    if (dismissContainer != null) return
    val (_, bottomInset) = safeVerticalInsets()
    val circleSize = dp(56)
    val label = TextView(this).apply {
        text = "✕"
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 20f)
        setTextColor(Color.WHITE)
        gravity = Gravity.CENTER
        typeface = Typeface.DEFAULT_BOLD
    }
    val circle = FrameLayout(this).apply {
        background = GradientDrawable().apply {
            shape = GradientDrawable.OVAL
            setColor(Color.argb(200, 30, 41, 59))
            setStroke(dp(1), Color.argb(90, 255, 255, 255))
        }
        addView(
            label,
            FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT,
            ),
        )
        alpha = 0f
        translationY = dpF(20f)
    }
    val box = FrameLayout(this).apply {
        addView(
            circle,
            FrameLayout.LayoutParams(circleSize, circleSize, Gravity.CENTER),
        )
    }
    val lp = WindowManager.LayoutParams(
        dp(96),
        dp(96),
        WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
        WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
            WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or
            WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
        PixelFormat.TRANSLUCENT,
    ).apply {
        gravity = Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL
        y = bottomInset + dp(20)
    }
    try {
        wm.addView(box, lp)
        dismissContainer = box
        dismissCircle = circle
        dismissText = label
        circle.animate().alpha(1f).translationY(0f).setDuration(160).start()
    } catch (_: Exception) {
    }
}

internal fun FloatingAssistService.updateDismissHover(
    ballCenterX: Float,
    ballCenterY: Float,
    screenW: Int,
    screenH: Int,
    bottomInset: Int,
) {
    val dismissCenterX = screenW / 2f
    val dismissCenterY = screenH - bottomInset - dp(20) - dp(48).toFloat()
    val inside = FloatingAssistLogic.isInDismissZone(
        ballCenterX = ballCenterX,
        ballCenterY = ballCenterY,
        dismissCenterX = dismissCenterX,
        dismissCenterY = dismissCenterY,
        radius = dpF(60f),
    )
    if (inside == inDismissTarget) return
    inDismissTarget = inside
    val circle = dismissCircle ?: return
    circle.background = GradientDrawable().apply {
        shape = GradientDrawable.OVAL
        setColor(
            if (inside) Color.parseColor("#DC2626") else Color.argb(200, 30, 41, 59),
        )
        setStroke(dp(1), Color.argb(if (inside) 180 else 90, 255, 255, 255))
    }
    circle.animate()
        .scaleX(if (inside) 1.15f else 1f)
        .scaleY(if (inside) 1.15f else 1f)
        .setDuration(120)
        .start()
    if (inside) {
        circle.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
    }
}

internal fun FloatingAssistService.hideDismissTarget(immediate: Boolean) {
    val box = dismissContainer ?: return
    dismissContainer = null
    dismissCircle = null
    dismissText = null
    inDismissTarget = false
    if (immediate) {
        safeRemoveView(box)
        return
    }
    box.animate().alpha(0f).setDuration(120).withEndAction {
        safeRemoveView(box)
    }.start()
}

