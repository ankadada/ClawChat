package com.anka.clawbot

import android.animation.Animator
import android.animation.AnimatorListenerAdapter
import android.animation.ValueAnimator
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.content.res.Configuration
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PixelFormat
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import android.text.InputType
import android.text.TextUtils
import android.util.Log
import android.util.TypedValue
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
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
import io.flutter.plugin.common.MethodChannel
import java.util.UUID
import java.util.concurrent.atomic.AtomicReference
import kotlin.math.abs
import kotlin.math.roundToInt

/**
 * Lightweight system floating assist ball for ClawChat.
 *
 * Floats cleanly at the screen edge over third-party apps (automatically hidden
 * while ClawChat itself is in the foreground, half-hidden when idle, draggable
 * to a bottom ✕ zone to close, and foldable-screen aware). Tapping opens a
 * compact menu for on-demand screen summary, screen translation, or quick AI
 * Q&A — streaming answers in place over the active app via the running Flutter
 * engine, with one-tap copy or handoff into a full ClawChat session.
 */
class FloatingAssistService : Service() {

    companion object {
        internal const val TAG = "FloatingAssistService"
        private const val NOTIFICATION_ID = 9998

        const val ACTION_START = "com.anka.clawbot.floating.START"
        const val ACTION_STOP = "com.anka.clawbot.floating.STOP"
        const val ACTION_UPDATE_APPEARANCE = "com.anka.clawbot.floating.UPDATE_APPEARANCE"

        const val EXTRA_THEME_MODE = "themeMode"
        const val EXTRA_THEME_ACCENT = "themeAccent"
        const val EXTRA_MODEL_LABEL = "modelLabel"
        const val EXTRA_FLOATING_PENDING_PAYLOAD = "com.anka.clawbot.EXTRA_FLOATING_PENDING_PAYLOAD"

        private val instanceRef = AtomicReference<FloatingAssistService?>(null)
        internal val callbackOwnership = ToolApprovalCallbackOwnership<MethodChannel>()
        @Volatile
        internal var hostAppForeground: Boolean = false
        @Volatile
        internal var cachedThemeMode: String = "system"
        @Volatile
        internal var cachedThemeAccent: String = "mist_blue"
        @Volatile
        internal var cachedModelLabel: String = ""

        fun isRunning(): Boolean = instanceRef.get() != null

        fun hasOverlayPermission(context: Context): Boolean =
            Settings.canDrawOverlays(context)

        fun attachCallbackChannel(channel: MethodChannel): Long {
            return callbackOwnership.attach(channel).owner.generation
        }

        fun detachCallbackChannel(channel: MethodChannel, generation: Long) {
            callbackOwnership.detach(channel, generation)
        }

        fun setHostAppForeground(foreground: Boolean) {
            hostAppForeground = foreground
            instanceRef.get()?.onHostForegroundChanged(foreground)
        }

        fun start(
            context: Context,
            themeMode: String = cachedThemeMode,
            themeAccent: String = cachedThemeAccent,
            modelLabel: String = cachedModelLabel,
        ): Boolean {
            if (!hasOverlayPermission(context)) return false
            cachedThemeMode = themeMode
            cachedThemeAccent = themeAccent
            if (modelLabel.isNotBlank()) cachedModelLabel = modelLabel
            val intent = Intent(context, FloatingAssistService::class.java).apply {
                action = ACTION_START
                putExtra(EXTRA_THEME_MODE, themeMode)
                putExtra(EXTRA_THEME_ACCENT, themeAccent)
                putExtra(EXTRA_MODEL_LABEL, modelLabel)
            }
            return try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
                true
            } catch (e: Exception) {
                Log.w(TAG, "Failed to start FloatingAssistService: ${e.message}")
                false
            }
        }

        fun stop(context: Context) {
            instanceRef.get()?.let { svc ->
                svc.stopSelf()
                return
            }
            try {
                context.stopService(Intent(context, FloatingAssistService::class.java))
            } catch (_: Exception) {
            }
        }

        fun updateAppearance(
            themeMode: String?,
            themeAccent: String?,
            modelLabel: String?,
        ) {
            if (!themeMode.isNullOrBlank()) cachedThemeMode = themeMode
            if (!themeAccent.isNullOrBlank()) cachedThemeAccent = themeAccent
            if (!modelLabel.isNullOrBlank()) cachedModelLabel = modelLabel
            instanceRef.get()?.refreshAppearance()
        }

        fun pushStreamEvent(
            requestId: String,
            type: String,
            text: String,
            modelLabel: String?,
        ): Boolean {
            if (!modelLabel.isNullOrBlank()) cachedModelLabel = modelLabel
            val svc = instanceRef.get() ?: return false
            svc.handleStreamEvent(requestId, type, text, modelLabel)
            return true
        }
    }

    internal val mainHandler = Handler(Looper.getMainLooper())
    internal lateinit var wm: WindowManager
    internal var touchSlop = 12

    // Ball window state
    internal var ballView: FrameLayout? = null
    internal var ballCircle: FrameLayout? = null
    internal var ballLp: WindowManager.LayoutParams? = null
    internal var dockedLeft = false
    internal var isPeeking = false
    internal var lastDisplayW = 0
    internal var lastDisplayH = 0
    internal var snapAnimator: ValueAnimator? = null
    internal val peekRunnable = Runnable { animateBallPeek(true) }

    // Dismiss zone window state
    internal var dismissContainer: FrameLayout? = null
    internal var dismissCircle: FrameLayout? = null
    internal var dismissText: TextView? = null
    internal var inDismissTarget = false

    // Compact menu window state
    internal var menuRoot: FrameLayout? = null
    internal var menuLp: WindowManager.LayoutParams? = null
    internal var menuClosedByOutsideAtMs: Long = 0L

    // Streaming panel window state
    internal var panelRoot: FrameLayout? = null
    internal var panelLp: WindowManager.LayoutParams? = null
    internal var panelMaxBodyH: Int = 0
    internal var panelModeBadge: TextView? = null
    internal var panelModelBadge: TextView? = null
    internal var panelContextRow: LinearLayout? = null
    internal var panelContextLabel: TextView? = null
    internal var panelAppendPageBtn: TextView? = null
    internal var panelMergeSummaryBtn: TextView? = null
    internal var panelNoticeBox: LinearLayout? = null
    internal var panelNoticeText: TextView? = null
    internal var panelNoticeAction: TextView? = null
    internal var panelInputContainer: LinearLayout? = null
    internal var panelInputEdit: EditText? = null
    internal var panelAttachChip: TextView? = null
    internal var panelSendBtn: TextView? = null
    internal var panelLoadingRow: LinearLayout? = null
    internal var panelLoadingLabel: TextView? = null
    internal var panelScrollView: ScrollView? = null
    internal var panelOutputText: TextView? = null
    internal var panelStopBtn: TextView? = null
    internal var panelCopyBtn: TextView? = null
    internal var panelRetryBtn: TextView? = null
    internal var panelFollowUpBtn: TextView? = null
    internal var panelHandoffBtn: TextView? = null

    internal data class ConversationTurn(
        val role: String,
        val text: String,
    )

    // Active floating session state
    internal var activeMode: String = "ask" // summarize | translate | vision | ask
    internal var activeRequestId: String? = null
    internal var isStreaming: Boolean = false
    internal var captureGeneration: Int = 0
    internal var currentPrompt: String = ""
    internal var currentTurnUserLabel: String = ""
    internal var currentScreenText: String = ""
    internal var currentScreenImageBase64: String = ""
    internal var currentScreenImageMime: String = ""
    internal val currentScreenImages = ArrayList<String>()
    internal var currentCapturedPageCount: Int = 0
    internal val longTextAccumulator = FloatingLongCaptureLogic.TextPageAccumulator()
    internal var lastVisionFingerprint: IntArray? = null
    internal var lastScreenshotElapsedMs: Long = 0L
    internal var longCaptureActive: Boolean = false
    internal var longCaptureStopRequested: Boolean = false
    internal var longProgressRoot: FrameLayout? = null
    internal var longProgressLabel: TextView? = null
    internal var currentSourcePackage: String = ""
    internal var includeScreenInAsk: Boolean = false
    internal var currentResponseText: String = ""
    internal var userScrolledOutputUp: Boolean = false
    internal var copyFeedbackRunnable: Runnable? = null
    internal val conversationTurns = ArrayList<ConversationTurn>()
    internal var lastTurnCommitted: Boolean = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        wm = getSystemService(WindowManager::class.java)
        touchSlop = ViewConfiguration.get(this).scaledTouchSlop
        ensureNotificationChannel()
        startForegroundCompat()

        if (!hasOverlayPermission(this)) {
            stopSelf()
            return
        }

        instanceRef.set(this)
        val (w, h) = displaySize()
        lastDisplayW = w
        lastDisplayH = h
        showBall()
        updateBallVisibilityForHost()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                notifyDartStoppedByUser()
                stopSelf()
                return START_NOT_STICKY
            }
            ACTION_START, ACTION_UPDATE_APPEARANCE, null -> {
                intent?.getStringExtra(EXTRA_THEME_MODE)?.takeIf { it.isNotBlank() }?.let {
                    cachedThemeMode = it
                }
                intent?.getStringExtra(EXTRA_THEME_ACCENT)?.takeIf { it.isNotBlank() }?.let {
                    cachedThemeAccent = it
                }
                intent?.getStringExtra(EXTRA_MODEL_LABEL)?.takeIf { it.isNotBlank() }?.let {
                    cachedModelLabel = it
                }
            }
        }
        if (!hasOverlayPermission(this)) {
            stopSelf()
            return START_NOT_STICKY
        }
        if (ballView == null) {
            showBall()
        } else {
            refreshAppearance()
        }
        updateBallVisibilityForHost()
        return START_NOT_STICKY
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        mainHandler.post {
            if (longCaptureActive) {
                if (hasCapturedScreenContext()) {
                    requestStopLongCaptureAndSummarize()
                } else {
                    cancelLongCaptureWithoutSummary()
                }
            }
            val (newW, newH) = displaySize()
            val (topInset, bottomInset) = safeVerticalInsets()
            val lp = ballLp
            val bv = ballView
            if (lp != null && bv != null) {
                val ballSize = dp(46)
                val margin = dp(10)
                val (nx, ny) = FloatingAssistLogic.repositionForDisplayChange(
                    oldY = lp.y,
                    oldScreenH = lastDisplayH.coerceAtLeast(1),
                    newScreenW = newW,
                    newScreenH = newH,
                    dockedLeft = dockedLeft,
                    ballSize = ballSize,
                    margin = margin,
                    topInset = topInset,
                    bottomInset = bottomInset,
                    peek = isPeeking,
                )
                lp.x = nx
                lp.y = ny
                safeUpdateViewLayout(bv, lp)
            }
            lastDisplayW = newW
            lastDisplayH = newH

            // Resize open panel cleanly for folded <-> unfolded transitions
            val pRoot = panelRoot
            val pLp = panelLp
            if (pRoot != null && pLp != null) {
                pLp.width = FloatingAssistLogic.computePanelWidth(newW, resources.displayMetrics.density)
                pLp.y = topInset + dp(18)
                panelMaxBodyH = FloatingAssistLogic.computePanelMaxBodyHeight(
                    screenH = newH,
                    density = resources.displayMetrics.density,
                    inputVisible = panelInputContainer?.visibility == View.VISIBLE,
                )
                panelScrollView?.requestLayout()
                safeUpdateViewLayout(pRoot, pLp)
            }
            if (menuRoot != null) {
                closeMenu()
            }
            refreshAppearance()
        }
    }

    override fun onDestroy() {
        captureGeneration++
        stopLongCaptureOverlayOnly()
        resetLongCaptureBuffers()
        cancelActiveRequest(notifyDart = true)
        mainHandler.removeCallbacksAndMessages(null)
        snapAnimator?.cancel()
        snapAnimator = null
        closeMenu()
        closePanel(cancelRequest = false)
        hideDismissTarget(immediate = true)
        ballView?.let { safeRemoveView(it) }
        ballView = null
        ballCircle = null
        ballLp = null
        instanceRef.compareAndSet(this, null)
        super.onDestroy()
    }

    // ── Foreground Notification ───────────────────────────────────

    private fun ensureNotificationChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = getSystemService(NotificationManager::class.java) ?: return
        val spec = NotificationChannelCatalog.status
        val existing = manager.getNotificationChannel(spec.id)
        if (existing == null) {
            val channel = NotificationChannel(spec.id, spec.name, spec.importance).apply {
                description = spec.description
                lockscreenVisibility = Notification.VISIBILITY_PRIVATE
                setShowBadge(false)
            }
            manager.createNotificationChannel(channel)
        }
    }

    private fun startForegroundCompat() {
        val openIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT
        }
        val openPending = PendingIntent.getActivity(
            this,
            99980,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val stopIntent = Intent(this, FloatingAssistService::class.java).apply {
            action = ACTION_STOP
        }
        val stopPending = PendingIntent.getService(
            this,
            99981,
            stopIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, NotificationChannelSpec.STATUS_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        val notification = builder
            .setContentTitle("ClawChat 悬浮球已开启")
            .setContentText("切去任意应用点击小球即可识屏、翻译或问 AI")
            .setSmallIcon(R.mipmap.ic_launcher)
            .setOngoing(true)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setContentIntent(openPending)
            .addAction(
                Notification.Action.Builder(
                    null,
                    "关闭悬浮球",
                    stopPending,
                ).build(),
            )
            .build()

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE,
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    // ── Action Dispatch (Summarize / Translate / Vision / Ask) ────

    internal fun launchAskAction() {
        captureGeneration++
        stopLongCaptureOverlayOnly()
        activeMode = "ask"
        currentPrompt = ""
        currentTurnUserLabel = ""
        currentResponseText = ""
        resetLongCaptureBuffers()
        userScrolledOutputUp = false
        conversationTurns.clear()
        lastTurnCommitted = false

        // Pre-capture underlying screen text quietly before panel grabs input
        // focus so toggling 「附带当前屏幕」 works instantaneously.
        val capture = ClawAccessibilityService.captureScreenTextForFloating(
            excludePackage = packageName,
            maxChars = FloatingAssistLogic.MAX_SCREEN_TEXT_CHARS,
        )
        if (capture["ok"] == true) {
            val preText = capture["text"]?.toString().orEmpty()
            if (preText.isNotBlank()) {
                longTextAccumulator.appendPage(preText)
                currentScreenText = longTextAccumulator.buildText()
                currentCapturedPageCount = longTextAccumulator.pageCount.coerceAtLeast(1)
            }
            currentSourcePackage = capture["packageName"]?.toString().orEmpty()
        } else {
            currentScreenText = ""
            currentSourcePackage = ""
        }
        includeScreenInAsk = false
        openOrResetPanel(mode = "ask", showInput = true)
        focusPanelInput()
    }

    // ── Dart Streaming Bridge ─────────────────────────────────────

    internal fun startStreamingRequest(
        mode: String,
        prompt: String,
        screenText: String,
        packageName: String,
        includeScreen: Boolean,
        history: List<Map<String, String>> = emptyList(),
        screenImageBase64: String = "",
        screenImageMime: String = "",
        screenImages: List<String> = emptyList(),
        pageCount: Int = 1,
    ) {
        cancelActiveRequest(notifyDart = true)
        val reqId = UUID.randomUUID().toString()
        activeRequestId = reqId
        isStreaming = true
        lastTurnCommitted = false
        currentResponseText = ""

        val effectiveImages = if (screenImages.isNotEmpty()) {
            screenImages
        } else if (screenImageBase64.isNotBlank()) {
            listOf(screenImageBase64)
        } else {
            emptyList()
        }
        val firstImage = effectiveImages.firstOrNull().orEmpty()

        hidePanelNotice()
        panelOutputText?.text = ""
        panelOutputText?.visibility = View.GONE
        panelCopyBtn?.visibility = View.GONE
        panelRetryBtn?.visibility = View.GONE
        panelFollowUpBtn?.visibility = View.GONE
        panelHandoffBtn?.visibility = View.GONE
        setPanelLoading(true, loadingHintForMode(mode, hasImage = effectiveImages.isNotEmpty()))
        refreshCapturedContextBarUi()

        val payload = hashMapOf<String, Any?>(
            "requestId" to reqId,
            "mode" to mode,
            "prompt" to prompt,
            "screenText" to screenText,
            "screenImageBase64" to firstImage,
            "screenImageMime" to screenImageMime,
            "screenImages" to ArrayList(effectiveImages),
            "pageCount" to pageCount.coerceAtLeast(1),
            "packageName" to packageName,
            "includeScreen" to includeScreen,
            "history" to ArrayList(history),
        )

        val channel = callbackOwnership.current?.value
        if (channel == null) {
            // FlutterEngine is not currently attached (process restarted in background):
            // seamlessly open ClawChat and execute the request there instead of failing silently.
            isStreaming = false
            activeRequestId = null
            closePanel(cancelRequest = false)
            launchMainActivityWithPendingPayload("request", payload)
            return
        }
        try {
            channel.invokeMethod("onFloatingRequest", payload)
        } catch (e: Exception) {
            isStreaming = false
            activeRequestId = null
            setPanelLoading(false)
            showPanelNotice("无法连接 ClawChat 引擎，请点击下方打开主界面后重试")
            updateFooterForSettledState()
        }
    }

    internal fun cancelActiveRequest(notifyDart: Boolean) {
        val reqId = activeRequestId
        activeRequestId = null
        val wasStreaming = isStreaming
        isStreaming = false
        if (notifyDart && reqId != null && wasStreaming) {
            val channel = callbackOwnership.current?.value
            if (channel != null) {
                try {
                    channel.invokeMethod("onFloatingCancel", mapOf("requestId" to reqId))
                } catch (_: Exception) {
                }
            }
        }
        if (panelRoot != null && wasStreaming) {
            setPanelLoading(false)
            updateFooterForSettledState()
        }
    }

    internal fun handleStreamEvent(
        requestId: String,
        type: String,
        text: String,
        modelLabel: String?,
    ) {
        mainHandler.post {
            if (panelRoot == null) return@post
            if (!modelLabel.isNullOrBlank()) {
                panelModelBadge?.text = modelLabel
            }
            if (requestId != activeRequestId) return@post

            when (type) {
                "delta" -> {
                    currentResponseText = text
                    if (text.isNotEmpty()) {
                        panelLoadingRow?.visibility = View.GONE
                        panelOutputText?.visibility = View.VISIBLE
                        panelOutputText?.text = text
                        if (!userScrolledOutputUp) {
                            panelScrollView?.post {
                                panelScrollView?.fullScroll(View.FOCUS_DOWN)
                            }
                        }
                    }
                }
                "done" -> {
                    if (text.isNotEmpty()) {
                        currentResponseText = text
                        panelOutputText?.visibility = View.VISIBLE
                        panelOutputText?.text = text
                    }
                    isStreaming = false
                    activeRequestId = null
                    setPanelLoading(false)
                    if (currentResponseText.isBlank()) {
                        showPanelNotice("模型未返回内容，可点重试或转入完整对话")
                    } else if (!lastTurnCommitted) {
                        val userTurn = currentTurnUserLabel.ifBlank {
                            currentPrompt.ifBlank { modeDisplayTitle(activeMode) }
                        }
                        conversationTurns.add(ConversationTurn("user", userTurn.take(1600)))
                        conversationTurns.add(ConversationTurn("assistant", currentResponseText.take(2400)))
                        while (conversationTurns.size > 8) {
                            conversationTurns.removeAt(0)
                        }
                        lastTurnCommitted = true
                    }
                    updateFooterForSettledState()
                }
                "error" -> {
                    isStreaming = false
                    activeRequestId = null
                    setPanelLoading(false)
                    showPanelNotice(text.ifBlank { "请求失败，请检查模型与网络设置" })
                    updateFooterForSettledState()
                }
            }
        }
    }

    internal fun notifyDartStoppedByUser() {
        val channel = callbackOwnership.current?.value ?: return
        mainHandler.post {
            try {
                channel.invokeMethod("onFloatingStoppedByUser", null)
            } catch (_: Exception) {
            }
        }
    }

    // ── System Navigation Helpers ─────────────────────────────────

    internal fun bringMainActivityToFront() {
        try {
            val intent = Intent(applicationContext, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT
            }
            applicationContext.startActivity(intent)
        } catch (_: Exception) {
        }
    }

    internal fun launchMainActivityWithPendingPayload(
        kind: String,
        payload: HashMap<String, Any?>,
    ) {
        try {
            val wrapped = HashMap<String, Any?>(payload).apply {
                put("kind", kind)
            }
            // Spill screenshot base64(s) into private cache files so Intent extra
            // never approaches Android's 1 MB Binder TransactionTooLarge limit.
            val rawImages = (wrapped.remove("screenImages") as? List<*>)
                ?.mapNotNull { it?.toString()?.takeIf { s -> s.isNotBlank() } }
                ?.take(FloatingLongCaptureLogic.MAX_LONG_VISION_PAGES)
                .orEmpty()
            val singleImage = wrapped.remove("screenImageBase64")?.toString()?.takeIf { it.isNotBlank() }
            val imagesToSpill = if (rawImages.isNotEmpty()) rawImages else listOfNotNull(singleImage)
            if (imagesToSpill.isNotEmpty()) {
                val spilledPaths = ArrayList<String>(imagesToSpill.size)
                for ((idx, b64) in imagesToSpill.withIndex()) {
                    try {
                        val bytes = android.util.Base64.decode(b64, android.util.Base64.DEFAULT)
                        val tmpFile = java.io.File(cacheDir, "floating_pending_screen_$idx.jpg")
                        tmpFile.writeBytes(bytes)
                        spilledPaths.add(tmpFile.absolutePath)
                    } catch (_: Exception) {
                    }
                }
                if (spilledPaths.isNotEmpty()) {
                    wrapped["screenImagePath"] = spilledPaths.first()
                    wrapped["screenImagePaths"] = spilledPaths
                }
            }
            val intent = Intent(applicationContext, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT
                putExtra(EXTRA_FLOATING_PENDING_PAYLOAD, wrapped)
            }
            applicationContext.startActivity(intent)
        } catch (_: Exception) {
        }
    }

    internal fun openAccessibilitySettings() {
        try {
            val intent = Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK
            }
            applicationContext.startActivity(intent)
        } catch (_: Exception) {
        }
    }

    internal fun modeDisplayTitle(mode: String): String = when (mode) {
        "summarize" -> "✦ 识屏总结"
        "long_read" -> "▤ 长读屏总结"
        "translate" -> "文 屏幕翻译"
        "vision" -> "👁 视觉识屏"
        else -> "💬 随时问 AI"
    }

    internal fun loadingHintForMode(mode: String, hasImage: Boolean = false): String = when (mode) {
        "summarize" -> if (hasImage) "正在视觉识别并提炼要点..." else "正在识屏并提炼要点..."
        "long_read" -> if (hasImage) "正在综合多屏画面提炼全文要点..." else "正在综合整篇长文要点..."
        "translate" -> if (hasImage) "正在视觉识别并翻译画面..." else "正在翻译当前屏幕..."
        "vision" -> "正在视觉识别当前屏幕画面..."
        else -> "正在思考..."
    }

    internal fun safeUpdateViewLayout(view: View, params: WindowManager.LayoutParams) {
        try {
            if (view.isAttachedToWindow) {
                wm.updateViewLayout(view, params)
            }
        } catch (_: Exception) {
        }
    }

    internal fun safeRemoveView(view: View) {
        try {
            wm.removeViewImmediate(view)
        } catch (_: Exception) {
            try {
                wm.removeView(view)
            } catch (_: Exception) {
            }
        }
    }

    /** Crisp resolution-independent ClawChat sparkle emblem for the floating ball. */
}
