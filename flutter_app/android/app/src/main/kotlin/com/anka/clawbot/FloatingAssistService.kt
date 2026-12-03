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
        private const val TAG = "FloatingAssistService"
        private const val NOTIFICATION_ID = 9998

        const val ACTION_START = "com.anka.clawbot.floating.START"
        const val ACTION_STOP = "com.anka.clawbot.floating.STOP"
        const val ACTION_UPDATE_APPEARANCE = "com.anka.clawbot.floating.UPDATE_APPEARANCE"

        const val EXTRA_THEME_MODE = "themeMode"
        const val EXTRA_THEME_ACCENT = "themeAccent"
        const val EXTRA_MODEL_LABEL = "modelLabel"
        const val EXTRA_FLOATING_PENDING_PAYLOAD = "com.anka.clawbot.EXTRA_FLOATING_PENDING_PAYLOAD"

        private val instanceRef = AtomicReference<FloatingAssistService?>(null)
        private val callbackOwnership = ToolApprovalCallbackOwnership<MethodChannel>()
        @Volatile
        private var hostAppForeground: Boolean = false
        @Volatile
        private var cachedThemeMode: String = "system"
        @Volatile
        private var cachedThemeAccent: String = "mist_blue"
        @Volatile
        private var cachedModelLabel: String = ""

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

    private data class Palette(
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

    private val mainHandler = Handler(Looper.getMainLooper())
    private lateinit var wm: WindowManager
    private var touchSlop = 12

    // Ball window state
    private var ballView: FrameLayout? = null
    private var ballCircle: FrameLayout? = null
    private var ballLp: WindowManager.LayoutParams? = null
    private var dockedLeft = false
    private var isPeeking = false
    private var lastDisplayW = 0
    private var lastDisplayH = 0
    private var snapAnimator: ValueAnimator? = null
    private val peekRunnable = Runnable { animateBallPeek(true) }

    // Dismiss zone window state
    private var dismissContainer: FrameLayout? = null
    private var dismissCircle: FrameLayout? = null
    private var dismissText: TextView? = null
    private var inDismissTarget = false

    // Compact menu window state
    private var menuRoot: FrameLayout? = null
    private var menuLp: WindowManager.LayoutParams? = null
    private var menuClosedByOutsideAtMs: Long = 0L

    // Streaming panel window state
    private var panelRoot: FrameLayout? = null
    private var panelLp: WindowManager.LayoutParams? = null
    private var panelMaxBodyH: Int = 0
    private var panelModeBadge: TextView? = null
    private var panelModelBadge: TextView? = null
    private var panelNoticeBox: LinearLayout? = null
    private var panelNoticeText: TextView? = null
    private var panelNoticeAction: TextView? = null
    private var panelInputContainer: LinearLayout? = null
    private var panelInputEdit: EditText? = null
    private var panelAttachChip: TextView? = null
    private var panelSendBtn: TextView? = null
    private var panelLoadingRow: LinearLayout? = null
    private var panelLoadingLabel: TextView? = null
    private var panelScrollView: ScrollView? = null
    private var panelOutputText: TextView? = null
    private var panelStopBtn: TextView? = null
    private var panelCopyBtn: TextView? = null
    private var panelRetryBtn: TextView? = null
    private var panelFollowUpBtn: TextView? = null
    private var panelHandoffBtn: TextView? = null

    private data class ConversationTurn(
        val role: String,
        val text: String,
    )

    // Active floating session state
    private var activeMode: String = "ask" // summarize | translate | ask
    private var activeRequestId: String? = null
    private var isStreaming: Boolean = false
    private var currentPrompt: String = ""
    private var currentTurnUserLabel: String = ""
    private var currentScreenText: String = ""
    private var currentSourcePackage: String = ""
    private var includeScreenInAsk: Boolean = false
    private var currentResponseText: String = ""
    private var userScrolledOutputUp: Boolean = false
    private var copyFeedbackRunnable: Runnable? = null
    private val conversationTurns = ArrayList<ConversationTurn>()
    private var lastTurnCommitted: Boolean = false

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

    // ── Theme & Metrics Helpers ───────────────────────────────────

    private fun dp(value: Int): Int =
        TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_DIP,
            value.toFloat(),
            resources.displayMetrics,
        ).roundToInt()

    private fun dpF(value: Float): Float =
        TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_DIP,
            value,
            resources.displayMetrics,
        )

    private fun displaySize(): Pair<Int, Int> {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val bounds = wm.currentWindowMetrics.bounds
            return bounds.width() to bounds.height()
        }
        val dm = resources.displayMetrics
        return dm.widthPixels to dm.heightPixels
    }

    private fun safeVerticalInsets(): Pair<Int, Int> {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val insets = wm.currentWindowMetrics.windowInsets.getInsetsIgnoringVisibility(
                WindowInsets.Type.systemBars(),
            )
            return insets.top.coerceAtLeast(dp(24)) to insets.bottom.coerceAtLeast(dp(18))
        }
        return dp(32) to dp(24)
    }

    private fun currentPalette(): Palette {
        val sysDark = (resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) ==
            Configuration.UI_MODE_NIGHT_YES
        val isDark = when (cachedThemeMode) {
            "light" -> false
            "dark" -> true
            else -> sysDark
        }
        val isGraphite = cachedThemeAccent == "graphite"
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

    private fun onHostForegroundChanged(foreground: Boolean) {
        mainHandler.post {
            if (foreground && menuRoot != null) {
                closeMenu()
            }
            updateBallVisibilityForHost()
        }
    }

    private fun updateBallVisibilityForHost() {
        val bv = ballView ?: return
        val hide = FloatingAssistLogic.shouldHideBall(
            hostAppForeground = hostAppForeground,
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

    private fun refreshAppearance() {
        mainHandler.post {
            val p = currentPalette()
            ballCircle?.background = buildBallBackground(p)
            panelModelBadge?.text = cachedModelLabel.ifBlank { "ClawChat" }
        }
    }

    // ── Floating Ball View & Gesture Physics ──────────────────────

    private fun buildBallBackground(p: Palette): GradientDrawable {
        return GradientDrawable(
            GradientDrawable.Orientation.TL_BR,
            intArrayOf(p.accent, p.accentSecondary),
        ).apply {
            shape = GradientDrawable.OVAL
            setStroke(dp(1), Color.argb(145, 255, 255, 255))
        }
    }

    private fun showBall() {
        if (!hasOverlayPermission(this) || ballView != null) return
        val p = currentPalette()
        val ballSize = dp(46)
        val (screenW, screenH) = displaySize()
        val (topInset, bottomInset) = safeVerticalInsets()

        val circle = FrameLayout(this).apply {
            background = buildBallBackground(p)
            elevation = dpF(6f)
            addView(
                ClawSparkMarkView(this@FloatingAssistService),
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
            Log.w(TAG, "Unable to add floating ball overlay: ${e.message}")
            stopSelf()
        }
    }

    private fun attachBallTouchListener(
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

    private fun handleBallTap() {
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

    private fun animateBallTo(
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

    private fun schedulePeek() {
        cancelPeek()
        if (menuRoot != null || panelRoot != null) return
        mainHandler.postDelayed(peekRunnable, FloatingAssistLogic.PEEK_DELAY_MS)
    }

    private fun cancelPeek() {
        mainHandler.removeCallbacks(peekRunnable)
    }

    private fun animateBallPeek(peek: Boolean) {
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

    private fun showDismissTarget() {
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

    private fun updateDismissHover(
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

    private fun hideDismissTarget(immediate: Boolean) {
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

    // ── Compact Quick Menu ────────────────────────────────────────

    private fun toggleMenu() {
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

    private fun openMenu() {
        if (menuRoot != null || !hasOverlayPermission(this)) return
        cancelPeek()
        val p = currentPalette()
        val lpBall = ballLp ?: return
        val ballSize = dp(46)
        val (screenW, screenH) = displaySize()
        val (topInset, bottomInset) = safeVerticalInsets()
        val menuW = dp(176)
        val menuH = dp(196)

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
        card.addView(buildMenuItem(p, "文", "屏幕翻译") {
            closeMenu()
            launchScreenAction("translate")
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
            Log.w(TAG, "Failed to open floating menu: ${e.message}")
        }
    }

    private fun buildMenuItem(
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
                TextView(this@FloatingAssistService).apply {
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
                TextView(this@FloatingAssistService).apply {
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

    private fun buildMiniFooterBtn(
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

    private fun closeMenu() {
        val root = menuRoot ?: return
        menuRoot = null
        menuLp = null
        safeRemoveView(root)
        if (panelRoot == null) {
            schedulePeek()
        }
    }

    // ── Action Dispatch (Summarize / Translate / Ask) ─────────────

    private fun launchScreenAction(mode: String) {
        activeMode = mode
        currentPrompt = ""
        currentTurnUserLabel = if (mode == "summarize") "请总结当前屏幕内容" else "请翻译当前屏幕内容"
        currentResponseText = ""
        currentScreenText = ""
        currentSourcePackage = ""
        includeScreenInAsk = true
        userScrolledOutputUp = false
        conversationTurns.clear()
        lastTurnCommitted = false

        val capture = ClawAccessibilityService.captureScreenTextForFloating(
            excludePackage = packageName,
            maxChars = FloatingAssistLogic.MAX_SCREEN_TEXT_CHARS,
        )
        openOrResetPanel(mode = mode, showInput = false)

        if (capture["ok"] != true) {
            val errorMsg = capture["error"]?.toString() ?: "无法读取当前屏幕内容"
            val needsA11y = capture["needsAccessibility"] == true
            showPanelNotice(
                message = errorMsg,
                actionLabel = if (needsA11y) "去开启无障碍" else null,
                onAction = if (needsA11y) {
                    {
                        closePanel(cancelRequest = true)
                        openAccessibilitySettings()
                    }
                } else null,
            )
            setPanelLoading(false)
            return
        }

        currentScreenText = capture["text"]?.toString().orEmpty()
        currentSourcePackage = capture["packageName"]?.toString().orEmpty()
        startStreamingRequest(
            mode = mode,
            prompt = "",
            screenText = currentScreenText,
            packageName = currentSourcePackage,
            includeScreen = true,
            history = emptyList(),
        )
    }

    private fun launchAskAction() {
        activeMode = "ask"
        currentPrompt = ""
        currentTurnUserLabel = ""
        currentResponseText = ""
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
            currentScreenText = capture["text"]?.toString().orEmpty()
            currentSourcePackage = capture["packageName"]?.toString().orEmpty()
        } else {
            currentScreenText = ""
            currentSourcePackage = ""
        }
        includeScreenInAsk = false
        openOrResetPanel(mode = "ask", showInput = true)
        focusPanelInput()
    }

    // ── In-Place Streaming Answer Panel ───────────────────────────

    private fun openOrResetPanel(mode: String, showInput: Boolean) {
        if (!hasOverlayPermission(this)) return
        cancelPeek()
        closePanel(cancelRequest = true, clearHistory = false)

        val p = currentPalette()
        val (screenW, screenH) = displaySize()
        val (topInset, _) = safeVerticalInsets()
        val panelWidth = FloatingAssistLogic.computePanelWidth(
            screenW,
            resources.displayMetrics.density,
        )

        val card = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = GradientDrawable().apply {
                setColor(p.surface)
                cornerRadius = dpF(20f)
                setStroke(dp(1), p.border)
            }
            elevation = dpF(12f)
            setPadding(dp(14), dp(12), dp(14), dp(12))
        }

        // 1) Header Row: Mode badge + Model badge + Close button
        val header = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        val modeBadge = TextView(this).apply {
            text = modeDisplayTitle(mode)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            setTextColor(p.accent)
            typeface = Typeface.DEFAULT_BOLD
            background = GradientDrawable().apply {
                setColor(p.accentSoft)
                cornerRadius = dpF(999f)
            }
            setPadding(dp(10), dp(4), dp(10), dp(4))
        }
        val modelBadge = TextView(this).apply {
            text = cachedModelLabel.ifBlank { "ClawChat" }
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11.5f)
            setTextColor(p.mutedText)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            setPadding(dp(8), 0, dp(8), 0)
        }
        val closeBtn = TextView(this).apply {
            text = "✕"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
            setTextColor(p.mutedText)
            gravity = Gravity.CENTER
            background = GradientDrawable().apply {
                setColor(p.surfaceAlt)
                shape = GradientDrawable.OVAL
            }
            setOnClickListener { closePanel(cancelRequest = true) }
        }
        header.addView(modeBadge)
        header.addView(
            modelBadge,
            LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f),
        )
        header.addView(closeBtn, LinearLayout.LayoutParams(dp(28), dp(28)))
        card.addView(header)

        // 2) Notice / Error Box (initially GONE)
        val noticeText = TextView(this).apply {
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f)
            setTextColor(p.errorText)
        }
        val noticeAction = TextView(this).apply {
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f)
            setTextColor(p.onAccent)
            typeface = Typeface.DEFAULT_BOLD
            background = GradientDrawable().apply {
                setColor(p.accent)
                cornerRadius = dpF(8f)
            }
            setPadding(dp(10), dp(6), dp(10), dp(6))
            visibility = View.GONE
        }
        val noticeBox = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = GradientDrawable().apply {
                setColor(p.errorBg)
                cornerRadius = dpF(12f)
            }
            setPadding(dp(10), dp(8), dp(10), dp(8))
            visibility = View.GONE
            addView(noticeText)
            addView(
                noticeAction,
                LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                ).apply { topMargin = dp(8) },
            )
        }
        card.addView(
            noticeBox,
            LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(10) },
        )

        // 3) Input Section (visible in `ask` mode or when tapping `追问`)
        val inputEdit = EditText(this).apply {
            hint = "直接向 ClawChat 提问..."
            setHintTextColor(p.mutedText)
            setTextColor(p.text)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
            // Keep IME_ACTION_SEND active while still wrapping cleanly up to 3 lines.
            inputType = InputType.TYPE_CLASS_TEXT or
                InputType.TYPE_TEXT_FLAG_CAP_SENTENCES
            setHorizontallyScrolling(false)
            maxLines = 3
            imeOptions = EditorInfo.IME_ACTION_SEND
            background = GradientDrawable().apply {
                setColor(p.surfaceAlt)
                cornerRadius = dpF(12f)
                setStroke(dp(1), p.border)
            }
            setPadding(dp(12), dp(9), dp(12), dp(9))
            setOnEditorActionListener { _, actionId, event ->
                if (actionId == EditorInfo.IME_ACTION_SEND ||
                    (event?.keyCode == KeyEvent.KEYCODE_ENTER && event.action == KeyEvent.ACTION_DOWN)
                ) {
                    submitAskInput()
                    true
                } else {
                    false
                }
            }
        }
        val attachChip = TextView(this).apply {
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            setPadding(dp(10), dp(5), dp(10), dp(5))
            setOnClickListener { toggleAttachScreenChip() }
        }
        val sendBtn = TextView(this).apply {
            text = "发送"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f)
            setTextColor(p.onAccent)
            typeface = Typeface.DEFAULT_BOLD
            gravity = Gravity.CENTER
            background = GradientDrawable().apply {
                setColor(p.accent)
                cornerRadius = dpF(999f)
            }
            setPadding(dp(14), dp(6), dp(14), dp(6))
            setOnClickListener {
                if (isStreaming) {
                    cancelActiveRequest(notifyDart = true)
                } else {
                    submitAskInput()
                }
            }
        }
        val inputActionRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            addView(attachChip)
            addView(
                View(this@FloatingAssistService),
                LinearLayout.LayoutParams(0, dp(1), 1f),
            )
            addView(sendBtn)
        }
        val inputContainer = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            visibility = if (showInput) View.VISIBLE else View.GONE
            addView(
                inputEdit,
                LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                ),
            )
            addView(
                inputActionRow,
                LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                ).apply { topMargin = dp(8) },
            )
        }
        card.addView(
            inputContainer,
            LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(10) },
        )

        // 4) Loading Status Row
        val spinner = ProgressBar(this).apply {
            isIndeterminate = true
        }
        val loadingLabel = TextView(this).apply {
            text = loadingHintForMode(mode)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            setTextColor(p.mutedText)
            setPadding(dp(8), 0, 0, 0)
        }
        val loadingRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            visibility = View.GONE
            addView(spinner, LinearLayout.LayoutParams(dp(16), dp(16)))
            addView(loadingLabel)
        }
        card.addView(
            loadingRow,
            LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(10) },
        )

        // 5) Scrollable Streaming Answer Body
        val outputText = TextView(this).apply {
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
            setTextColor(p.text)
            setLineSpacing(dpF(2f), 1.25f)
            setTextIsSelectable(false)
            visibility = View.GONE
        }
        panelMaxBodyH = FloatingAssistLogic.computePanelMaxBodyHeight(
            screenH = screenH,
            density = resources.displayMetrics.density,
            inputVisible = showInput,
        )
        val scrollView = object : ScrollView(this) {
            override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
                val boundedH = MeasureSpec.makeMeasureSpec(
                    panelMaxBodyH.coerceAtLeast(dp(110)),
                    MeasureSpec.AT_MOST,
                )
                super.onMeasure(widthMeasureSpec, boundedH)
            }
        }.apply {
            isVerticalScrollBarEnabled = true
            overScrollMode = View.OVER_SCROLL_IF_CONTENT_SCROLLS
            addView(
                outputText,
                FrameLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                ),
            )
            setOnScrollChangeListener { v, _, scrollY, _, _ ->
                val sv = v as ScrollView
                val child = sv.getChildAt(0) ?: return@setOnScrollChangeListener
                val distBottom = child.bottom - (scrollY + sv.height)
                userScrolledOutputUp = distBottom > dp(36)
            }
        }
        card.addView(
            scrollView,
            LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(10) },
        )

        // 6) Footer Action Bar
        val stopBtn = buildActionPill(p, "停止", filled = false, textColor = p.errorText) {
            cancelActiveRequest(notifyDart = true)
        }.apply { visibility = View.GONE }

        val copyBtn = buildActionPill(p, "复制", filled = false) {
            copyCurrentResponse()
        }.apply { visibility = View.GONE }

        val retryBtn = buildActionPill(p, "重试", filled = false) {
            retryCurrentRequest()
        }.apply { visibility = View.GONE }

        val followUpBtn = buildActionPill(p, "追问", filled = false) {
            revealFollowUpInput()
        }.apply { visibility = View.GONE }

        val handoffBtn = buildActionPill(p, "转入对话", filled = true) {
            handoffToFullChat()
        }.apply { visibility = View.GONE }

        val footerRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            addView(stopBtn)
            addView(copyBtn, footerChipParams())
            addView(retryBtn, footerChipParams())
            addView(followUpBtn, footerChipParams())
            addView(View(this@FloatingAssistService), LinearLayout.LayoutParams(0, dp(1), 1f))
            addView(handoffBtn)
        }
        card.addView(
            footerRow,
            LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(12) },
        )

        val root = object : FrameLayout(this) {
            override fun dispatchKeyEvent(event: KeyEvent): Boolean {
                if (event.keyCode == KeyEvent.KEYCODE_BACK && event.action == KeyEvent.ACTION_UP) {
                    closePanel(cancelRequest = true)
                    return true
                }
                return super.dispatchKeyEvent(event)
            }
        }.apply {
            clipChildren = false
            clipToPadding = false
            addView(
                card,
                FrameLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                ),
            )
        }

        val lp = WindowManager.LayoutParams(
            panelWidth,
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.TOP or Gravity.CENTER_HORIZONTAL
            y = topInset + dp(18)
            softInputMode = WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE
        }

        panelModeBadge = modeBadge
        panelModelBadge = modelBadge
        panelNoticeBox = noticeBox
        panelNoticeText = noticeText
        panelNoticeAction = noticeAction
        panelInputContainer = inputContainer
        panelInputEdit = inputEdit
        panelAttachChip = attachChip
        panelSendBtn = sendBtn
        panelLoadingRow = loadingRow
        panelLoadingLabel = loadingLabel
        panelScrollView = scrollView
        panelOutputText = outputText
        panelStopBtn = stopBtn
        panelCopyBtn = copyBtn
        panelRetryBtn = retryBtn
        panelFollowUpBtn = followUpBtn
        panelHandoffBtn = handoffBtn

        refreshAttachChipUi()

        card.alpha = 0f
        card.translationY = -dpF(10f)
        try {
            wm.addView(root, lp)
            panelRoot = root
            panelLp = lp
            card.animate()
                .alpha(1f)
                .translationY(0f)
                .setDuration(180)
                .setInterpolator(DecelerateInterpolator(1.6f))
                .start()
        } catch (e: Exception) {
            Log.w(TAG, "Failed to add floating panel: ${e.message}")
            closePanel(cancelRequest = false)
        }
    }

    private fun footerChipParams(): LinearLayout.LayoutParams =
        LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.WRAP_CONTENT,
            ViewGroup.LayoutParams.WRAP_CONTENT,
        ).apply {
            marginEnd = dp(6)
        }

    private fun buildActionPill(
        p: Palette,
        label: String,
        filled: Boolean,
        textColor: Int? = null,
        onClick: () -> Unit,
    ): TextView {
        return TextView(this).apply {
            text = label
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f)
            setTextColor(
                textColor ?: if (filled) p.accent else p.text,
            )
            if (filled) typeface = Typeface.DEFAULT_BOLD
            background = GradientDrawable().apply {
                setColor(if (filled) p.accentSoft else p.surfaceAlt)
                cornerRadius = dpF(999f)
                setStroke(dp(1), if (filled) p.accent else p.border)
            }
            setPadding(dp(11), dp(6), dp(11), dp(6))
            setOnClickListener { onClick() }
        }
    }

    private fun refreshAttachChipUi() {
        val chip = panelAttachChip ?: return
        val p = currentPalette()
        val hasText = currentScreenText.isNotBlank()
        val active = includeScreenInAsk && hasText
        chip.text = when {
            active -> "✓ 已附带屏幕 (${currentScreenText.length}字)"
            hasText -> "+ 附带当前屏幕"
            else -> "+ 附带屏幕（需无障碍）"
        }
        chip.setTextColor(if (active) p.accent else p.mutedText)
        chip.background = GradientDrawable().apply {
            setColor(if (active) p.accentSoft else p.surfaceAlt)
            cornerRadius = dpF(999f)
            setStroke(dp(1), if (active) p.accent else p.border)
        }
    }

    private fun toggleAttachScreenChip() {
        if (includeScreenInAsk) {
            includeScreenInAsk = false
            refreshAttachChipUi()
            return
        }
        if (currentScreenText.isBlank()) {
            val capture = ClawAccessibilityService.captureScreenTextForFloating(
                excludePackage = packageName,
                maxChars = FloatingAssistLogic.MAX_SCREEN_TEXT_CHARS,
            )
            if (capture["ok"] == true) {
                currentScreenText = capture["text"]?.toString().orEmpty()
                currentSourcePackage = capture["packageName"]?.toString().orEmpty()
                hidePanelNotice()
            } else {
                val msg = capture["error"]?.toString() ?: "无法读取当前屏幕内容"
                val needsA11y = capture["needsAccessibility"] == true
                showPanelNotice(
                    message = msg,
                    actionLabel = if (needsA11y) "去开启无障碍" else null,
                    onAction = if (needsA11y) {
                        {
                            closePanel(cancelRequest = true)
                            openAccessibilitySettings()
                        }
                    } else null,
                )
                return
            }
        }
        includeScreenInAsk = true
        refreshAttachChipUi()
    }

    private fun focusPanelInput() {
        val edit = panelInputEdit ?: return
        edit.requestFocus()
        mainHandler.postDelayed({
            try {
                val imm = getSystemService(InputMethodManager::class.java)
                imm?.showSoftInput(edit, InputMethodManager.SHOW_IMPLICIT)
            } catch (_: Exception) {
            }
        }, 80)
    }

    private fun hideSoftKeyboard() {
        val edit = panelInputEdit ?: return
        try {
            val imm = getSystemService(InputMethodManager::class.java)
            imm?.hideSoftInputFromWindow(edit.windowToken, 0)
        } catch (_: Exception) {
        }
    }

    private fun snapshotConversationTurns(): List<Map<String, String>> =
        conversationTurns.map { turn ->
            hashMapOf("role" to turn.role, "text" to turn.text)
        }

    private fun submitAskInput() {
        val text = panelInputEdit?.text?.toString()?.trim().orEmpty()
        if (text.isEmpty()) return
        hideSoftKeyboard()
        hidePanelNotice()
        activeMode = "ask"
        panelModeBadge?.text = modeDisplayTitle("ask")
        currentPrompt = text
        currentTurnUserLabel = text
        currentResponseText = ""
        userScrolledOutputUp = false
        panelInputEdit?.setText("")
        startStreamingRequest(
            mode = "ask",
            prompt = text,
            screenText = if (includeScreenInAsk) currentScreenText else "",
            packageName = currentSourcePackage,
            includeScreen = includeScreenInAsk && currentScreenText.isNotBlank(),
            history = snapshotConversationTurns(),
        )
    }

    private fun revealFollowUpInput() {
        panelInputContainer?.visibility = View.VISIBLE
        if (currentScreenText.isNotBlank()) {
            includeScreenInAsk = true
            refreshAttachChipUi()
        }
        panelMaxBodyH = FloatingAssistLogic.computePanelMaxBodyHeight(
            screenH = displaySize().second,
            density = resources.displayMetrics.density,
            inputVisible = true,
        )
        panelScrollView?.requestLayout()
        panelInputEdit?.setText("")
        panelInputEdit?.hint = if (currentScreenText.isNotBlank()) {
            "继续追问上一轮回答或屏幕内容..."
        } else {
            "继续追问上一轮回答..."
        }
        focusPanelInput()
    }

    private fun retryCurrentRequest() {
        hidePanelNotice()
        if (lastTurnCommitted && conversationTurns.size >= 2) {
            conversationTurns.removeAt(conversationTurns.lastIndex)
            conversationTurns.removeAt(conversationTurns.lastIndex)
            lastTurnCommitted = false
        }
        if (activeMode == "summarize" || activeMode == "translate") {
            if (currentScreenText.isBlank()) {
                launchScreenAction(activeMode)
                return
            }
            currentTurnUserLabel = if (activeMode == "summarize") "请总结当前屏幕内容" else "请翻译当前屏幕内容"
            currentResponseText = ""
            userScrolledOutputUp = false
            startStreamingRequest(
                mode = activeMode,
                prompt = "",
                screenText = currentScreenText,
                packageName = currentSourcePackage,
                includeScreen = true,
                history = snapshotConversationTurns(),
            )
            return
        }
        val prompt = currentPrompt.ifBlank { panelInputEdit?.text?.toString()?.trim().orEmpty() }
        if (prompt.isBlank()) {
            focusPanelInput()
            return
        }
        currentPrompt = prompt
        currentTurnUserLabel = prompt
        currentResponseText = ""
        userScrolledOutputUp = false
        startStreamingRequest(
            mode = "ask",
            prompt = prompt,
            screenText = if (includeScreenInAsk) currentScreenText else "",
            packageName = currentSourcePackage,
            includeScreen = includeScreenInAsk && currentScreenText.isNotBlank(),
            history = snapshotConversationTurns(),
        )
    }

    private fun copyCurrentResponse() {
        val text = currentResponseText.trim()
        if (text.isEmpty()) return
        try {
            val cm = getSystemService(ClipboardManager::class.java)
            cm?.setPrimaryClip(ClipData.newPlainText("ClawChat", text))
            val btn = panelCopyBtn ?: return
            val p = currentPalette()
            copyFeedbackRunnable?.let { mainHandler.removeCallbacks(it) }
            btn.text = "已复制 ✓"
            btn.setTextColor(p.successText)
            val reset = Runnable {
                panelCopyBtn?.text = "复制"
                panelCopyBtn?.setTextColor(currentPalette().text)
            }
            copyFeedbackRunnable = reset
            mainHandler.postDelayed(reset, 1500)
        } catch (_: Exception) {
        }
    }

    private fun handoffToFullChat() {
        val handoffHistory = ArrayList(snapshotConversationTurns())
        if (!lastTurnCommitted && currentResponseText.isNotBlank()) {
            val pendingUser = currentTurnUserLabel.ifBlank {
                currentPrompt.ifBlank { modeDisplayTitle(activeMode) }
            }
            handoffHistory.add(hashMapOf("role" to "user", "text" to pendingUser))
            handoffHistory.add(hashMapOf("role" to "assistant", "text" to currentResponseText))
        }
        val payload = hashMapOf<String, Any?>(
            "mode" to activeMode,
            "prompt" to currentPrompt,
            "screenText" to (if (activeMode == "ask" && !includeScreenInAsk) "" else currentScreenText),
            "packageName" to currentSourcePackage,
            "responseText" to currentResponseText,
            "history" to handoffHistory,
        )
        closePanel(cancelRequest = isStreaming)
        val channel = callbackOwnership.current?.value
        if (channel != null) {
            try {
                channel.invokeMethod("onFloatingHandoff", payload)
            } catch (_: Exception) {
            }
            bringMainActivityToFront()
        } else {
            launchMainActivityWithPendingPayload("handoff", payload)
        }
    }

    private fun showPanelNotice(
        message: String,
        actionLabel: String? = null,
        onAction: (() -> Unit)? = null,
    ) {
        panelNoticeText?.text = message
        val act = panelNoticeAction
        if (act != null) {
            if (!actionLabel.isNullOrBlank() && onAction != null) {
                act.text = actionLabel
                act.visibility = View.VISIBLE
                act.setOnClickListener { onAction() }
            } else {
                act.visibility = View.GONE
                act.setOnClickListener(null)
            }
        }
        panelNoticeBox?.visibility = View.VISIBLE
    }

    private fun hidePanelNotice() {
        panelNoticeBox?.visibility = View.GONE
    }

    private fun setPanelLoading(loading: Boolean, label: String? = null) {
        if (!label.isNullOrBlank()) {
            panelLoadingLabel?.text = label
        }
        panelLoadingRow?.visibility = if (loading) View.VISIBLE else View.GONE
        panelSendBtn?.text = if (isStreaming) "停止" else "发送"
        panelStopBtn?.visibility = if (isStreaming) View.VISIBLE else View.GONE
    }

    private fun updateFooterForSettledState() {
        val hasOutput = currentResponseText.isNotBlank()
        panelStopBtn?.visibility = View.GONE
        panelSendBtn?.text = "发送"
        panelCopyBtn?.visibility = if (hasOutput) View.VISIBLE else View.GONE
        panelRetryBtn?.visibility = View.VISIBLE
        panelFollowUpBtn?.visibility =
            if (hasOutput && panelInputContainer?.visibility != View.VISIBLE) View.VISIBLE else View.GONE
        panelHandoffBtn?.visibility = if (hasOutput) View.VISIBLE else View.GONE
    }

    private fun closePanel(cancelRequest: Boolean, clearHistory: Boolean = true) {
        if (cancelRequest) {
            cancelActiveRequest(notifyDart = true)
        }
        if (clearHistory) {
            conversationTurns.clear()
            lastTurnCommitted = false
            currentTurnUserLabel = ""
        }
        copyFeedbackRunnable?.let { mainHandler.removeCallbacks(it) }
        copyFeedbackRunnable = null
        hideSoftKeyboard()
        val root = panelRoot
        panelRoot = null
        panelLp = null
        panelMaxBodyH = 0
        panelModeBadge = null
        panelModelBadge = null
        panelNoticeBox = null
        panelNoticeText = null
        panelNoticeAction = null
        panelInputContainer = null
        panelInputEdit = null
        panelAttachChip = null
        panelSendBtn = null
        panelLoadingRow = null
        panelLoadingLabel = null
        panelScrollView = null
        panelOutputText = null
        panelStopBtn = null
        panelCopyBtn = null
        panelRetryBtn = null
        panelFollowUpBtn = null
        panelHandoffBtn = null
        if (root != null) {
            safeRemoveView(root)
        }
        updateBallVisibilityForHost()
    }

    // ── Dart Streaming Bridge ─────────────────────────────────────

    private fun startStreamingRequest(
        mode: String,
        prompt: String,
        screenText: String,
        packageName: String,
        includeScreen: Boolean,
        history: List<Map<String, String>> = emptyList(),
    ) {
        cancelActiveRequest(notifyDart = true)
        val reqId = UUID.randomUUID().toString()
        activeRequestId = reqId
        isStreaming = true
        lastTurnCommitted = false
        currentResponseText = ""

        hidePanelNotice()
        panelOutputText?.text = ""
        panelOutputText?.visibility = View.GONE
        panelCopyBtn?.visibility = View.GONE
        panelRetryBtn?.visibility = View.GONE
        panelFollowUpBtn?.visibility = View.GONE
        panelHandoffBtn?.visibility = View.GONE
        setPanelLoading(true, loadingHintForMode(mode))

        val payload = hashMapOf<String, Any?>(
            "requestId" to reqId,
            "mode" to mode,
            "prompt" to prompt,
            "screenText" to screenText,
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

    private fun cancelActiveRequest(notifyDart: Boolean) {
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

    private fun handleStreamEvent(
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

    private fun notifyDartStoppedByUser() {
        val channel = callbackOwnership.current?.value ?: return
        mainHandler.post {
            try {
                channel.invokeMethod("onFloatingStoppedByUser", null)
            } catch (_: Exception) {
            }
        }
    }

    // ── System Navigation Helpers ─────────────────────────────────

    private fun bringMainActivityToFront() {
        try {
            val intent = Intent(applicationContext, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT
            }
            applicationContext.startActivity(intent)
        } catch (_: Exception) {
        }
    }

    private fun launchMainActivityWithPendingPayload(
        kind: String,
        payload: HashMap<String, Any?>,
    ) {
        try {
            val wrapped = HashMap<String, Any?>(payload).apply {
                put("kind", kind)
            }
            val intent = Intent(applicationContext, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT
                putExtra(EXTRA_FLOATING_PENDING_PAYLOAD, wrapped)
            }
            applicationContext.startActivity(intent)
        } catch (_: Exception) {
        }
    }

    private fun openAccessibilitySettings() {
        try {
            val intent = Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK
            }
            applicationContext.startActivity(intent)
        } catch (_: Exception) {
        }
    }

    private fun modeDisplayTitle(mode: String): String = when (mode) {
        "summarize" -> "✦ 识屏总结"
        "translate" -> "文 屏幕翻译"
        else -> "💬 随时问 AI"
    }

    private fun loadingHintForMode(mode: String): String = when (mode) {
        "summarize" -> "正在识屏并提炼要点..."
        "translate" -> "正在翻译当前屏幕..."
        else -> "正在思考..."
    }

    private fun safeUpdateViewLayout(view: View, params: WindowManager.LayoutParams) {
        try {
            if (view.isAttachedToWindow) {
                wm.updateViewLayout(view, params)
            }
        } catch (_: Exception) {
        }
    }

    private fun safeRemoveView(view: View) {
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
    private class ClawSparkMarkView(context: Context) : View(context) {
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
}
