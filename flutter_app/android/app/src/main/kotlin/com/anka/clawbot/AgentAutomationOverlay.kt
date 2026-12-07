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
        private const val TAKEOVER_WATCHDOG_TIMEOUT_MS = 11 * 60_000L
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val windowManager = context.getSystemService(Context.WINDOW_SERVICE) as? WindowManager

    private var rootView: LinearLayout? = null
    private var dotView: View? = null
    private var statusTextView: TextView? = null
    private var takeoverActionRow: LinearLayout? = null
    private var lastAppliedSeq: Long = -1L
    @Volatile
    private var currentSessionId: String? = null
    @Volatile
    private var takeoverRequestId: String? = null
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
            if (takeoverRequestId != null) return@runOnMain
            if (seq >= 0L && seq < lastAppliedSeq) return@runOnMain
            if (seq >= 0L) lastAppliedSeq = seq
            currentSessionId = cleanSid
            mainHandler.removeCallbacks(watchdogHideRunnable)
            mainHandler.postDelayed(watchdogHideRunnable, WATCHDOG_TIMEOUT_MS)

            val view = ensureView()
            if (view == null) return@runOnMain
            applyNormalModeVisuals("ClawChat · $cleanText")
            shown = true
            view.visibility = if (temporarilyHidden) View.INVISIBLE else View.VISIBLE
        }
    }

    fun showTakeover(requestId: String, sessionId: String?, reason: String) {
        val cleanReq = requestId.trim()
        if (cleanReq.isEmpty()) return
        val cleanReason = reason.trim().ifEmpty { "请完成当前手动步骤" }.take(36)
        val cleanSid = sessionId?.takeIf { it.isNotBlank() }
        runOnMain {
            takeoverRequestId = cleanReq
            currentSessionId = cleanSid
            mainHandler.removeCallbacks(watchdogHideRunnable)
            mainHandler.postDelayed(watchdogHideRunnable, TAKEOVER_WATCHDOG_TIMEOUT_MS)

            val view = ensureView()
            if (view == null) return@runOnMain
            applyTakeoverModeVisuals("需你处理 · $cleanReason")
            shown = true
            view.visibility = if (temporarilyHidden) View.INVISIBLE else View.VISIBLE
        }
    }

    fun clearTakeover(requestId: String, hideOverlay: Boolean = false) {
        val cleanReq = requestId.trim()
        runOnMain {
            if (takeoverRequestId != cleanReq) return@runOnMain
            if (hideOverlay) {
                hideOnMain()
                return@runOnMain
            }
            takeoverRequestId = null
            if (rootView == null) return@runOnMain
            mainHandler.removeCallbacks(watchdogHideRunnable)
            mainHandler.postDelayed(watchdogHideRunnable, WATCHDOG_TIMEOUT_MS)
            applyNormalModeVisuals("ClawChat · 正在恢复读取界面…")
        }
    }

    fun hide(seq: Long = -1L) {
        runOnMain {
            if (takeoverRequestId != null) return@runOnMain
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
            hideOnMain()
        }
    }

    private fun hideOnMain() {
        mainHandler.removeCallbacks(watchdogHideRunnable)
        shown = false
        temporarilyHidden = false
        currentSessionId = null
        takeoverRequestId = null
        val view = rootView
        rootView = null
        dotView = null
        statusTextView = null
        takeoverActionRow = null
        if (view != null) {
            try {
                windowManager?.removeViewImmediate(view)
            } catch (_: Exception) {
            }
        }
    }

    private fun applyNormalModeVisuals(label: String) {
        (dotView?.background as? GradientDrawable)?.setColor(Color.rgb(52, 211, 153))
        statusTextView?.maxLines = 1
        statusTextView?.maxWidth = dp(220)
        statusTextView?.text = label
        takeoverActionRow?.visibility = View.GONE
    }

    private fun applyTakeoverModeVisuals(label: String) {
        (dotView?.background as? GradientDrawable)?.setColor(Color.rgb(245, 158, 11))
        statusTextView?.maxLines = 2
        statusTextView?.maxWidth = dp(210)
        statusTextView?.text = label
        takeoverActionRow?.visibility = View.VISIBLE
    }

    private fun ensureView(): LinearLayout? {
        rootView?.let { return it }
        val wm = windowManager ?: return null

        val container = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(12), dp(7), dp(8), dp(7))
            elevation = dp(8).toFloat()
            background = GradientDrawable().apply {
                shape = GradientDrawable.RECTANGLE
                cornerRadius = dp(18).toFloat()
                setColor(Color.argb(236, 17, 24, 39))
                setStroke(dp(1), Color.argb(80, 148, 163, 184))
            }
        }

        val topRow = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }

        val dot = View(context).apply {
            background = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setColor(Color.rgb(52, 211, 153))
            }
        }
        dotView = dot
        topRow.addView(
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
        topRow.addView(
            label,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                marginEnd = dp(8)
            },
        )

        val stopBtn = makePillButton("停止", Color.rgb(220, 38, 38)) {
            val reqId = takeoverRequestId
            val sid = currentSessionId
            hideOnMain()
            if (reqId != null) {
                PhoneTakeoverCoordinator.resolve(reqId, TakeoverRegistry.DECISION_CANCELLED)
            }
            try {
                AgentTaskService.requestStopFromNotification(sid)
            } catch (e: Exception) {
                Log.w(TAG, "Failed to dispatch emergency stop", e)
            }
        }
        topRow.addView(
            stopBtn,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ),
        )
        container.addView(topRow)

        val actionRow = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.END
            visibility = View.GONE
        }
        val doneBtn = makePillButton("处理好了", Color.rgb(22, 163, 74)) {
            val reqId = takeoverRequestId ?: return@makePillButton
            PhoneTakeoverCoordinator.resolve(reqId, TakeoverRegistry.DECISION_DONE)
        }
        actionRow.addView(
            doneBtn,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                marginEnd = dp(8)
            },
        )
        val skipBtn = makePillButton("跳过", Color.rgb(71, 85, 105)) {
            val reqId = takeoverRequestId ?: return@makePillButton
            PhoneTakeoverCoordinator.resolve(reqId, TakeoverRegistry.DECISION_SKIPPED)
        }
        actionRow.addView(
            skipBtn,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ),
        )
        takeoverActionRow = actionRow
        container.addView(
            actionRow,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(6)
            },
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
            dotView = null
            statusTextView = null
            takeoverActionRow = null
            null
        }
    }

    private fun makePillButton(label: String, bgColor: Int, onClick: () -> Unit): TextView =
        TextView(context).apply {
            text = label
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11.5f)
            typeface = Typeface.DEFAULT_BOLD
            setPadding(dp(9), dp(4), dp(9), dp(4))
            background = GradientDrawable().apply {
                shape = GradientDrawable.RECTANGLE
                cornerRadius = dp(12).toFloat()
                setColor(bgColor)
            }
            setOnClickListener { onClick() }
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
