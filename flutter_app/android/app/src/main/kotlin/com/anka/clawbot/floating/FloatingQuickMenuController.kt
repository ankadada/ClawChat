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

// ── Compact Quick Menu ────────────────────────────────────────

internal fun FloatingAssistService.toggleMenu() {
    if (panelRoot != null) {
        closePanel(cancelRequest = true)
        return
    }
    if (menuRoot != null) {
        closeMenu()
    } else {
        openMenu()
    }
}

internal fun FloatingAssistService.openMenu() {
    if (menuRoot != null || !FloatingAssistService.hasOverlayPermission(this)) return
    cancelPeek()
    val p = currentPalette()
    val lpBall = ballLp ?: return
    val ballSize = dp(46)
    val (screenW, screenH) = displaySize()
    val (topInset, bottomInset) = safeVerticalInsets()
    val menuW = dp(176)
    val menuH = dp(288)

    val card = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL
        background = GradientDrawable().apply {
            setColor(p.surface)
            cornerRadius = dpF(16f)
            setStroke(dp(1), p.border)
        }
        elevation = dpF(10f)
        setPadding(dp(8), dp(8), dp(8), dp(8))
    }

    card.addView(buildMenuItem(p, "✦", "识屏总结") {
        closeMenu()
        launchScreenAction("summarize")
    })
    card.addView(buildMenuItem(p, "▤", "长读屏总结") {
        closeMenu()
        launchLongReadAction()
    })
    card.addView(buildMenuItem(p, "文", "屏幕翻译") {
        closeMenu()
        launchScreenAction("translate")
    })
    card.addView(buildMenuItem(p, "👁", "视觉识屏") {
        closeMenu()
        launchScreenAction("vision", forceVision = true)
    })
    card.addView(buildMenuItem(p, "💬", "随时问 AI") {
        closeMenu()
        launchAskAction()
    })

    // Divider
    card.addView(
        View(this).apply {
            setBackgroundColor(p.border)
        },
        LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(1)).apply {
            topMargin = dp(4)
            bottomMargin = dp(4)
            marginStart = dp(6)
            marginEnd = dp(6)
        },
    )

    // Compact footer row: 打开主界面 | 关闭小球
    val footer = LinearLayout(this).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
    }
    footer.addView(
        buildMiniFooterBtn("打开主界面", p.mutedText) {
            closeMenu()
            bringMainActivityToFront()
        },
        LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f),
    )
    footer.addView(
        buildMiniFooterBtn("关闭", p.errorText) {
            closeMenu()
            notifyDartStoppedByUser()
            stopSelf()
        },
        LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 0.8f),
    )
    card.addView(footer)

    val root = object : FrameLayout(this) {
        override fun dispatchKeyEvent(event: KeyEvent): Boolean {
            if (event.keyCode == KeyEvent.KEYCODE_BACK && event.action == KeyEvent.ACTION_UP) {
                closeMenu()
                return true
            }
            return super.dispatchKeyEvent(event)
        }
    }.apply {
        clipChildren = false
        clipToPadding = false
        setOnTouchListener { _, ev ->
            if (ev.actionMasked == MotionEvent.ACTION_OUTSIDE) {
                menuClosedByOutsideAtMs = SystemClock.uptimeMillis()
                closeMenu()
                true
            } else {
                false
            }
        }
        addView(
            card,
            FrameLayout.LayoutParams(menuW, ViewGroup.LayoutParams.WRAP_CONTENT),
        )
    }

    val (mx, my) = FloatingAssistLogic.computeMenuPosition(
        ballX = lpBall.x,
        ballY = lpBall.y,
        ballSize = ballSize,
        menuW = menuW,
        menuH = menuH,
        screenW = screenW,
        screenH = screenH,
        gap = dp(10),
        topInset = topInset,
        bottomInset = bottomInset,
        dockedLeft = dockedLeft,
    )

    val lp = WindowManager.LayoutParams(
        menuW,
        WindowManager.LayoutParams.WRAP_CONTENT,
        WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
        WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
            WindowManager.LayoutParams.FLAG_WATCH_OUTSIDE_TOUCH or
            WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
        PixelFormat.TRANSLUCENT,
    ).apply {
        gravity = Gravity.TOP or Gravity.START
        x = mx
        y = my
    }

    card.pivotX = if (dockedLeft) 0f else menuW.toFloat()
    card.pivotY = dpF(20f)
    card.alpha = 0f
    card.scaleX = 0.92f
    card.scaleY = 0.92f

    try {
        wm.addView(root, lp)
        menuRoot = root
        menuLp = lp
        card.animate()
            .alpha(1f)
            .scaleX(1f)
            .scaleY(1f)
            .setDuration(160)
            .setInterpolator(DecelerateInterpolator(1.6f))
            .start()
    } catch (e: Exception) {
        Log.w(FloatingAssistService.TAG, "Failed to open floating menu: ${e.message}")
    }
}

internal fun FloatingAssistService.buildMenuItem(
    p: Palette,
    glyph: String,
    label: String,
    onClick: () -> Unit,
): LinearLayout {
    return LinearLayout(this).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
        setPadding(dp(10), dp(10), dp(10), dp(10))
        background = GradientDrawable().apply {
            setColor(Color.TRANSPARENT)
            cornerRadius = dpF(10f)
        }
        addView(
            TextView(this@buildMenuItem).apply {
                text = glyph
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
                setTextColor(p.accent)
                gravity = Gravity.CENTER
                typeface = Typeface.DEFAULT_BOLD
                background = GradientDrawable().apply {
                    setColor(p.accentSoft)
                    shape = GradientDrawable.OVAL
                }
            },
            LinearLayout.LayoutParams(dp(26), dp(26)),
        )
        addView(
            TextView(this@buildMenuItem).apply {
                text = label
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
                setTextColor(p.text)
                typeface = Typeface.create(Typeface.DEFAULT, Typeface.NORMAL)
                setPadding(dp(10), 0, 0, 0)
            },
            LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ),
        )
        setOnClickListener { onClick() }
    }
}

internal fun FloatingAssistService.buildMiniFooterBtn(
    label: String,
    textColor: Int,
    onClick: () -> Unit,
): TextView {
    return TextView(this).apply {
        text = label
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
        setTextColor(textColor)
        gravity = Gravity.CENTER
        setPadding(dp(6), dp(7), dp(6), dp(7))
        setOnClickListener { onClick() }
    }
}

internal fun FloatingAssistService.closeMenu() {
    val root = menuRoot ?: return
    menuRoot = null
    menuLp = null
    safeRemoveView(root)
    if (panelRoot == null) {
        schedulePeek()
    }
}

