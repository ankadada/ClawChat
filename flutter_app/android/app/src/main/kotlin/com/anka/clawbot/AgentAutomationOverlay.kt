package com.anka.clawbot

import android.content.Context
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Handler
import android.os.Looper
import android.text.TextUtils
import android.util.Log
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.widget.LinearLayout
import android.widget.TextView

/**
 * Compact top-center `TYPE_ACCESSIBILITY_OVERLAY` status pill hosted inside
 * [ClawAccessibilityService] while the agent is actively automating third-party
 * apps. Requires NO `SYSTEM_ALERT_WINDOW` permission, never blocks touches to
 * underlying apps outside its own bounds, displays the current step, and gives
 * the user a one-tap emergency Stop button that cancels the active agent run.
 */
internal class AgentAutomationOverlay(
    private val context: Context,
) {
    companion object {
        private const val TAG = "AgentAutomationOverlay"
        private const val WATCHDOG_TIMEOUT_MS = 45_000L
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val windowManager = context.getSystemService(Context.WINDOW_SERVICE) as? WindowManager

    private var rootView: LinearLayout? = null
    private var statusTextView: TextView? = null
    private var lastAppliedSeq: Long = -1L
    @Volatile
    private var currentSessionId: String? = null
    @Volatile
    private var shown: Boolean = false
    @Volatile
    private var temporarilyHidden: Boolean = false

    private val watchdogHideRunnable = Runnable {
        hideOnMain()
    }

    fun isVisible(): Boolean = shown && !temporarilyHidden

    fun showOrUpdate(sessionId: String?, text: String, seq: Long = -1L) {
        val cleanText = text.trim().ifEmpty { "正在操控手机…" }.take(64)
        val cleanSid = sessionId?.takeIf { it.isNotBlank() }
        runOnMain {
            if (seq >= 0L && seq < lastAppliedSeq) return@runOnMain
            if (seq >= 0L) lastAppliedSeq = seq
            currentSessionId = cleanSid
            mainHandler.removeCallbacks(watchdogHideRunnable)
            mainHandler.postDelayed(watchdogHideRunnable, WATCHDOG_TIMEOUT_MS)

            val view = ensureView()
            if (view == null) return@runOnMain
            statusTextView?.text = "ClawChat · $cleanText"
            shown = true
            view.visibility = if (temporarilyHidden) View.INVISIBLE else View.VISIBLE
        }
    }

    fun hide(seq: Long = -1L) {
        runOnMain {
            if (seq >= 0L && seq < lastAppliedSeq) return@runOnMain
            if (seq >= 0L) lastAppliedSeq = seq
            hideOnMain()
        }
    }

    fun setTemporarilyHidden(hidden: Boolean) {
        temporarilyHidden = hidden
        runOnMain {
            val view = rootView ?: return@runOnMain
            if (!shown) return@runOnMain
            view.visibility = if (hidden) View.INVISIBLE else View.VISIBLE
        }
    }

    fun destroy() {
        runOnMain {
            mainHandler.removeCallbacks(watchdogHideRunnable)
            shown = false
            temporarilyHidden = false
            currentSessionId = null
            val view = rootView
            rootView = null
            statusTextView = null
            if (view != null) {
                try {
                    windowManager?.removeViewImmediate(view)
                } catch (_: Exception) {
                }
            }
        }
    }

    private fun hideOnMain() {
        mainHandler.removeCallbacks(watchdogHideRunnable)
        shown = false
        temporarilyHidden = false
        currentSessionId = null
        val view = rootView
        rootView = null
        statusTextView = null
        if (view != null) {
            try {
                windowManager?.removeViewImmediate(view)
            } catch (_: Exception) {
            }
        }
    }

    private fun ensureView(): LinearLayout? {
        rootView?.let { return it }
        val wm = windowManager ?: return null

        val container = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(12), dp(7), dp(8), dp(7))
            elevation = dp(8).toFloat()
            background = GradientDrawable().apply {
                shape = GradientDrawable.RECTANGLE
                cornerRadius = dp(20).toFloat()
                setColor(Color.argb(232, 17, 24, 39))
                setStroke(dp(1), Color.argb(80, 148, 163, 184))
            }
        }

        val dot = View(context).apply {
            background = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setColor(Color.rgb(52, 211, 153))
            }
        }
        container.addView(
            dot,
            LinearLayout.LayoutParams(dp(8), dp(8)).apply {
                marginEnd = dp(8)
            },
        )

        val label = TextView(context).apply {
            setTextColor(Color.rgb(248, 250, 252))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            maxWidth = dp(220)
            text = "ClawChat · 正在操控手机…"
        }
        statusTextView = label
        container.addView(
            label,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                marginEnd = dp(10)
            },
        )

        val stopBtn = TextView(context).apply {
            text = "停止"
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            typeface = Typeface.DEFAULT_BOLD
            setPadding(dp(10), dp(4), dp(10), dp(4))
            background = GradientDrawable().apply {
                shape = GradientDrawable.RECTANGLE
                cornerRadius = dp(12).toFloat()
                setColor(Color.rgb(220, 38, 38))
            }
            setOnClickListener {
                val sid = currentSessionId
                hideOnMain()
                try {
                    AgentTaskService.requestStopFromNotification(sid)
                } catch (e: Exception) {
                    Log.w(TAG, "Failed to dispatch emergency stop", e)
                }
            }
        }
        container.addView(
            stopBtn,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ),
        )

        val statusBarH = resolveStatusBarHeight()
        val params = WindowManager.LayoutParams(
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.TOP or Gravity.CENTER_HORIZONTAL
            y = statusBarH + dp(8)
        }

        return try {
            wm.addView(container, params)
            rootView = container
            container
        } catch (e: Exception) {
            Log.w(TAG, "Unable to attach automation status overlay", e)
            statusTextView = null
            null
        }
    }

    private fun resolveStatusBarHeight(): Int {
        val resId = context.resources.getIdentifier("status_bar_height", "dimen", "android")
        return if (resId > 0) context.resources.getDimensionPixelSize(resId) else dp(28)
    }

    private fun dp(value: Int): Int =
        TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_DIP,
            value.toFloat(),
            context.resources.displayMetrics,
        ).toInt()

    private fun runOnMain(block: () -> Unit) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            block()
        } else {
            mainHandler.post(block)
        }
    }
}
