package com.anka.clawbot

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.graphics.Path
import android.graphics.Rect
import android.os.Build
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference

/**
 * Opt-in Android Accessibility Service for user-authorized UI automation
 * (`android_ui` tool). Never runs background automations or observes keystrokes;
 * only responds to explicit on-demand actions dispatched from Dart.
 */
class ClawAccessibilityService : AccessibilityService() {

    data class SnapshotNode(
        val id: Int,
        val className: String,
        val text: String,
        val desc: String,
        val bounds: Rect,
        val clickable: Boolean,
        val editable: Boolean,
        val scrollable: Boolean,
        val checked: Boolean,
        val resourceId: String = "",
        val focused: Boolean = false,
        val enabled: Boolean = true,
        val selected: Boolean = false,
        val showingHint: Boolean = false,
        val hintText: String = "",
    ) {
        val displayName: String
            get() = text.ifEmpty { desc }

        fun toMap(): Map<String, Any> = buildMap {
            put("id", id)
            put("class", className)
            put("text", text)
            put("desc", desc)
            put("bounds", "[${bounds.left},${bounds.top},${bounds.right},${bounds.bottom}]")
            put("clickable", clickable)
            put("editable", editable)
            put("scrollable", scrollable)
            put("checked", checked)
            if (focused) put("focused", true)
            if (!enabled) put("disabled", true)
            if (selected) put("selected", true)
        }
    }

    @Volatile
    private var lastPackageName: String = ""

    private val windowGenerations = WindowContentGenerations()
    private val uiEventCount = AtomicLong(0L)
    private val lastUiEventAtMs = AtomicLong(0L)
    private val overlayLock = Any()

    @Volatile
    private var automationOverlay: AgentAutomationOverlay? = null

    private val actionDelegate by lazy { AccessibilityActionDelegate(this) }

    override fun onServiceConnected() {
        super.onServiceConnected()
        instanceRef.set(this)
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        if (event == null) return
        // Privacy invariant: NEVER read event.text; only observe package/window/type
        // signals for snapshot freshness and post-action settlement.
        val pkg = event.packageName?.toString()
        if (!pkg.isNullOrBlank()) {
            lastPackageName = pkg
        }
        val type = event.eventType
        val isOwnPackage = pkg == packageName
        if (!isOwnPackage && (
                type == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED ||
                    type == AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED ||
                    type == AccessibilityEvent.TYPE_VIEW_CLICKED ||
                    type == AccessibilityEvent.TYPE_VIEW_SCROLLED
                )
        ) {
            uiEventCount.incrementAndGet()
            lastUiEventAtMs.set(System.currentTimeMillis())
        }
        if (!isOwnPackage && (
                type == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED ||
                    type == AccessibilityEvent.TYPE_VIEW_SCROLLED
                )
        ) {
            if (event.windowId >= 0) windowGenerations.advance(event.windowId)
        }
    }

    override fun onInterrupt() {
        // Nothing to interrupt; all operations are synchronous on-demand calls.
    }

    override fun onDestroy() {
        PhoneTakeoverCoordinator.cancelAll(TakeoverRegistry.DECISION_CANCELLED)
        val overlay = synchronized(overlayLock) { automationOverlay.also { automationOverlay = null } }
        overlay?.destroy()
        instanceRef.compareAndSet(this, null)
        actionDelegate.reset()
        windowGenerations.clear()
        super.onDestroy()
    }

    fun executeAction(action: String, params: Map<String, Any?>): Map<String, Any?> =
        actionDelegate.executeAction(action, params)

    internal fun currentUiEventCount(): Long = uiEventCount.get()
    internal fun lastUiEventTimestampMs(): Long = lastUiEventAtMs.get()
    internal fun lastKnownPackageName(): String = lastPackageName
    internal fun updateLastPackageName(pkg: String) {
        if (pkg.isNotBlank()) lastPackageName = pkg
    }
    internal fun currentWindowGeneration(windowId: Int): Long = windowGenerations.current(windowId)
    internal fun currentOverlay(): AgentAutomationOverlay? = automationOverlay
    internal fun ensureOverlay(): AgentAutomationOverlay = synchronized(overlayLock) {
        automationOverlay ?: AgentAutomationOverlay(this).also { automationOverlay = it }
    }

    internal fun currentPackageName(): String {
        val root = rootInActiveWindow
        return try {
            root?.packageName?.toString() ?: lastPackageName
        } finally {
            root?.recycle()
        }
    }

    internal fun sleepQuietly(ms: Long) {
        if (ms <= 0L) return
        try {
            Thread.sleep(ms)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
        }
    }

    internal fun handleOverlayStatus(params: Map<String, Any?>): Map<String, Any?> {
        val visible = (params["visible"] as? Boolean) ?: false
        val seq = (params["seq"] as? Number)?.toLong() ?: -1L
        if (!visible) {
            automationOverlay?.hide(seq)
            return mapOf("ok" to true, "shown" to false)
        }
        val sessionId = params["sessionId"]?.toString()
        val text = params["text"]?.toString().orEmpty()
        ensureOverlay().showOrUpdate(sessionId = sessionId, text = text, seq = seq)
        return mapOf("ok" to true, "shown" to true)
    }

    /**
     * Inspects candidate foreground windows for sensitive banking/payment apps
     * before triggering visual screenshot capture or UI actions.
     */
    internal fun inspectForegroundPackageForCapture(excludePackage: String): Pair<String, Boolean> {
        val roots = resolveTargetApplicationRoots(excludePackage)
        try {
            if (roots.isEmpty()) {
                val fallbackPkg = if (lastPackageName != excludePackage) lastPackageName else ""
                return fallbackPkg to FloatingAssistLogic.isSensitivePackage(fallbackPkg)
            }
            for (root in roots) {
                val pkg = root.packageName?.toString().orEmpty()
                if (FloatingAssistLogic.isSensitivePackage(pkg)) {
                    return pkg to true
                }
            }
            val topPkg = roots.first().packageName?.toString().orEmpty()
            return topPkg to false
        } finally {
            for (root in roots) {
                try {
                    root.recycle()
                } catch (_: Exception) {
                }
            }
        }
    }

    /**
     * On-demand read-only visible text capture for the Floating Assist Ball.
     * Traverses non-ClawChat application windows in priority order while
     * strictly skipping password fields and blocking sensitive banking apps.
     */
    fun captureVisibleScreenText(
        excludePackage: String = packageName,
        maxChars: Int = FloatingAssistLogic.MAX_SCREEN_TEXT_CHARS,
        includeOffscreen: Boolean = false,
        dedupeLines: Boolean = true,
        expectedPackage: String? = null,
        allowCrossPackageFallback: Boolean = true,
        untilText: String? = null,
        checkPaymentSheet: Boolean = false,
    ): Map<String, Any?> {
        val roots = resolveTargetApplicationRoots(excludePackage)
        if (roots.isEmpty()) {
            return mapOf("ok" to false, "error" to "当前屏幕没有可读取的应用内容")
        }
        val metrics = resources.displayMetrics
        val screenRect = Rect(0, 0, metrics.widthPixels, metrics.heightPixels)
        val itemCap = if (includeOffscreen) 1200 else MAX_CAPTURE_ITEMS
        val charCeiling = if (includeOffscreen) FloatingLongCaptureLogic.MAX_LONG_TEXT_CHARS else 8000
        try {
            for (root in roots) {
                val pkg = root.packageName?.toString().orEmpty()
                if (FloatingAssistLogic.isSensitivePackage(pkg)) {
                    return mapOf(
                        "ok" to false,
                        "blocked" to true,
                        "packageName" to pkg,
                        "error" to "为保护隐私，支付与银行类应用不支持识屏读取",
                    )
                }
            }

            val topPkg = roots.first().packageName?.toString().orEmpty()
            if (!expectedPackage.isNullOrBlank() && topPkg != expectedPackage) {
                return mapOf(
                    "ok" to false,
                    "appChanged" to true,
                    "packageName" to topPkg,
                    "error" to "前台应用已切换，已停止读取。",
                )
            }
            val primaryRoots = roots.filter { it.packageName?.toString().orEmpty() == topPkg }
            val secondaryRoots = if (allowCrossPackageFallback) {
                roots.filter { it.packageName?.toString().orEmpty() != topPkg }
            } else {
                emptyList()
            }

            val collected = ArrayList<FloatingAssistLogic.ScreenTextItem>(64)
            val relaxedFallback = ArrayList<FloatingAssistLogic.ScreenTextItem>(64)
            val untilNeedle = untilText?.trim()?.takeIf { it.isNotEmpty() }
            var visibleUntilMatched = false
            var fallbackUntilMatched = false
            val onVisibleText: ((String) -> Unit)? = if (untilNeedle != null) {
                { raw ->
                    if (!visibleUntilMatched && raw.contains(untilNeedle, ignoreCase = true)) {
                        visibleUntilMatched = true
                    }
                }
            } else {
                null
            }
            val onFallbackText: ((String) -> Unit)? = if (untilNeedle != null) {
                { raw ->
                    if (!fallbackUntilMatched && raw.contains(untilNeedle, ignoreCase = true)) {
                        fallbackUntilMatched = true
                    }
                }
            } else {
                null
            }
            for (root in primaryRoots) {
                AccessibilityTreeCollector.collectVisibleTextItems(
                    root, collected, relaxedFallback, screenRect,
                    depth = 0, maxItems = itemCap, includeOffscreen = includeOffscreen,
                    onVisibleText = onVisibleText,
                    onFallbackText = onFallbackText,
                )
            }
            var chosenPkg = topPkg
            if (collected.isEmpty() && relaxedFallback.isEmpty()) {
                for (root in secondaryRoots) {
                    AccessibilityTreeCollector.collectVisibleTextItems(
                        root, collected, relaxedFallback, screenRect,
                        depth = 0, maxItems = itemCap, includeOffscreen = includeOffscreen,
                        onVisibleText = onVisibleText,
                        onFallbackText = onFallbackText,
                    )
                    if (collected.isNotEmpty() || relaxedFallback.isNotEmpty()) {
                        chosenPkg = root.packageName?.toString().orEmpty().ifBlank { topPkg }
                        break
                    }
                }
            }

            val useVisible = collected.isNotEmpty()
            if (checkPaymentSheet && !useVisible) {
                return mapOf(
                    "ok" to false,
                    "packageName" to chosenPkg,
                    "error" to "当前页面没有可见无障碍文字，已停止自动收集。",
                )
            }
            val sourceItems = if (useVisible) collected else relaxedFallback
            val fullUntilMatched = if (useVisible) visibleUntilMatched else fallbackUntilMatched
            if (checkPaymentSheet) {
                val paymentRoots = if (chosenPkg == topPkg) primaryRoots else roots.filter {
                    it.packageName?.toString().orEmpty() == chosenPkg
                }
                val (treeCue, scanTruncated) = AccessibilityTreeCollector.detectPaymentSheetWithStatus(
                    roots = paymentRoots,
                    screenRect = screenRect,
                    screenHeight = metrics.heightPixels,
                )
                val itemCue = if (treeCue == null) {
                    val itemNodes = sourceItems.mapIndexed { idx, item ->
                        SnapshotNode(
                            id = idx + 1, className = "TextView", text = item.text, desc = "",
                            bounds = Rect(0, item.top, metrics.widthPixels, item.bottom),
                            clickable = false, editable = false, scrollable = false, checked = false,
                        )
                    }
                    IrreversibleActionGuard.detectPaymentSheet(itemNodes, metrics.heightPixels)
                } else {
                    null
                }
                val paymentCue = treeCue ?: itemCue ?: if (scanTruncated) "incomplete safety scan" else null
                if (paymentCue != null) {
                    return mapOf(
                        "ok" to false,
                        "blocked" to true,
                        "suggestTakeover" to true,
                        "paymentSheetDetected" to true,
                        "paymentSheetCue" to paymentCue,
                        "packageName" to chosenPkg,
                        "error" to "检测到支付/结算页面或界面过大无法完成安全校验（$paymentCue），已停止自动收集。请调用 action=\"request_takeover\" 交由用户处理。",
                    )
                }
            }
            val maxBottom = sourceItems.maxOfOrNull { it.bottom } ?: 0
            val visibleTexts = sourceItems.filter { it.visible && !it.isPassword }.map { it.text }
            val fullLimitNotice = LimitNoticeDetector.findNewNotice(
                beforeTexts = emptyList(),
                afterTexts = visibleTexts,
            )
            val text = FloatingAssistLogic.extractVisibleScreenText(
                sourceItems,
                maxChars = maxChars.coerceIn(200, charCeiling),
                dedupeLines = dedupeLines,
            )
            if (text.isBlank()) {
                return mapOf(
                    "ok" to false,
                    "packageName" to chosenPkg,
                    "error" to "未在当前页面读取到文字内容（图片或画布类界面可能不支持无障碍读字）",
                )
            }
            return buildMap {
                put("ok", true)
                put("packageName", chosenPkg)
                put("text", text)
                put("charCount", text.length)
                put("maxBottom", maxBottom)
                put("screenHeight", metrics.heightPixels)
                if (!fullLimitNotice.isNullOrBlank()) put("limitNotice", fullLimitNotice)
                if (fullUntilMatched) put("untilMatched", true)
            }
        } finally {
            for (root in roots) {
                try {
                    root.recycle()
                } catch (_: Exception) {
                }
            }
        }
    }

    internal fun resolveTargetApplicationRoots(excludePackage: String): List<AccessibilityNodeInfo> {
        val excluded = excludePackage.trim()
        val roots = ArrayList<AccessibilityNodeInfo>(4)
        try {
            val allWindows = windows
            if (!allWindows.isNullOrEmpty()) {
                val appWindows = allWindows
                    .filter { it.type == AccessibilityWindowInfo.TYPE_APPLICATION }
                    .sortedWith(
                        compareByDescending<AccessibilityWindowInfo> { it.isActive }
                            .thenByDescending { it.isFocused }
                            .thenByDescending { it.layer },
                    )
                for (win in appWindows) {
                    val root = win.root ?: continue
                    val pkg = root.packageName?.toString().orEmpty()
                    if (pkg.isNotEmpty() && (excluded.isEmpty() || pkg != excluded)) {
                        roots.add(root)
                    } else {
                        root.recycle()
                    }
                }
            }
        } catch (_: Exception) {
            // Fall through to rootInActiveWindow if interactive windows are unavailable.
        }
        if (roots.isNotEmpty()) return roots

        val active = rootInActiveWindow ?: return emptyList()
        val activePkg = active.packageName?.toString().orEmpty()
        if (excluded.isNotEmpty() && activePkg == excluded) {
            active.recycle()
            return emptyList()
        }
        return listOf(active)
    }

    internal fun dispatchTapGesture(x: Float, y: Float, durationMs: Long): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return false
        val path = Path().apply { moveTo(x, y) }
        val stroke = GestureDescription.StrokeDescription(path, 0L, durationMs)
        return runGestureSync(GestureDescription.Builder().addStroke(stroke).build())
    }

    internal fun dispatchSwipeGesture(
        x1: Float,
        y1: Float,
        x2: Float,
        y2: Float,
        durationMs: Long,
    ): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return false
        val path = Path().apply {
            moveTo(x1, y1)
            lineTo(x2, y2)
        }
        val stroke = GestureDescription.StrokeDescription(path, 0L, durationMs)
        return runGestureSync(GestureDescription.Builder().addStroke(stroke).build())
    }

    private fun runGestureSync(gesture: GestureDescription): Boolean {
        val latch = CountDownLatch(1)
        var succeeded = false
        val accepted = dispatchGesture(
            gesture,
            object : GestureResultCallback() {
                override fun onCompleted(gestureDescription: GestureDescription?) {
                    succeeded = true
                    latch.countDown()
                }

                override fun onCancelled(gestureDescription: GestureDescription?) {
                    succeeded = false
                    latch.countDown()
                }
            },
            null,
        )
        if (!accepted) return false
        latch.await(4, TimeUnit.SECONDS)
        return succeeded
    }

    companion object {
        const val MAX_TREE_DEPTH = 36
        const val MAX_SNAPSHOT_NODES = 160
        const val MAX_CAPTURE_DEPTH = 48
        const val MAX_CAPTURE_ITEMS = 400

        private val instanceRef = AtomicReference<ClawAccessibilityService?>(null)

        fun isRunning(): Boolean = instanceRef.get() != null

        fun captureScreenImageForFloating(
            excludePackage: String = "com.anka.clawbot",
            maxDimension: Int = FloatingAssistLogic.MAX_SCREENSHOT_DIMENSION,
            maxBytes: Int = FloatingAssistLogic.MAX_SCREENSHOT_BYTES,
            computeFingerprint: Boolean = false,
            onResult: (Map<String, Any?>) -> Unit,
        ) {
            val svc = instanceRef.get()
            if (svc == null) {
                onResult(
                    mapOf(
                        "ok" to false,
                        "needsAccessibility" to true,
                        "error" to "请先在系统无障碍中开启「ClawChat」以使用识屏和视觉截图",
                    ),
                )
                return
            }
            Thread {
                val res = try {
                    ScreenCaptureHelper.captureScreenshotSync(
                        service = svc,
                        excludePackage = excludePackage,
                        maxDimension = maxDimension,
                        maxBytes = maxBytes,
                        computeFingerprint = computeFingerprint,
                    )
                } catch (e: Exception) {
                    mapOf("ok" to false, "error" to (e.message ?: "截屏识屏失败"))
                }
                onResult(res)
            }.apply { isDaemon = true }.start()
        }

        fun captureScreenTextForFloating(
            excludePackage: String = "com.anka.clawbot",
            maxChars: Int = FloatingAssistLogic.MAX_SCREEN_TEXT_CHARS,
            includeOffscreen: Boolean = false,
        ): Map<String, Any?> {
            val svc = instanceRef.get()
                ?: return mapOf(
                    "ok" to false,
                    "needsAccessibility" to true,
                    "error" to "请先在系统无障碍中开启「ClawChat」以使用识屏和翻译",
                )
            return try {
                svc.captureVisibleScreenText(
                    excludePackage = excludePackage,
                    maxChars = maxChars,
                    includeOffscreen = includeOffscreen,
                )
            } catch (e: Exception) {
                mapOf("ok" to false, "error" to (e.message ?: "识屏读取失败"))
            }
        }

        fun performScrollDownForFloating(onResult: (Boolean) -> Unit) {
            val svc = instanceRef.get()
            if (svc == null) {
                onResult(false)
                return
            }
            Thread {
                val ok = try {
                    if (svc.actionDelegate.blockedSensitiveResult() != null) {
                        false
                    } else {
                        val metrics = svc.resources.displayMetrics
                        val c = FloatingLongCaptureLogic.computeScrollSwipeCoords(
                            metrics.widthPixels,
                            metrics.heightPixels,
                        )
                        svc.dispatchSwipeGesture(c.startX, c.startY, c.endX, c.endY, 300L)
                    }
                } catch (_: Exception) {
                    false
                }
                onResult(ok)
            }.apply { isDaemon = true }.start()
        }

        fun dispatch(action: String, params: Map<String, Any?>): Map<String, Any?> {
            if (action == "takeover_resolve") {
                val requestId = params["requestId"]?.toString().orEmpty()
                val decision = params["decision"]?.toString().orEmpty()
                val resolved = PhoneTakeoverCoordinator.resolve(requestId, decision)
                return mapOf("ok" to true, "resolved" to resolved)
            }
            val svc = instanceRef.get()
            if (svc == null) {
                if (action == "status") {
                    return mapOf("ok" to true, "enabled" to false, "packageName" to "")
                }
                if (action == "overlay_status") {
                    return mapOf("ok" to true, "shown" to false)
                }
                return mapOf(
                    "ok" to false,
                    "error" to "ClawChat Accessibility Service is not enabled in Android system settings.",
                )
            }
            return svc.executeAction(action, params)
        }

        internal fun waitForPackageWindow(targetPkg: String, timeoutMs: Long = 1500L): Map<String, Any?> {
            val svc = instanceRef.get()
            if (svc == null || targetPkg.isBlank()) {
                return mapOf("launchStatus" to "unconfirmed", "foregroundPackage" to "")
            }
            val deadline = System.currentTimeMillis() + timeoutMs.coerceIn(200L, 3000L)
            var lastSeen = ""
            while (System.currentTimeMillis() <= deadline) {
                lastSeen = svc.currentPackageName()
                if (lastSeen == targetPkg) {
                    return mapOf("launchStatus" to "window_observed", "foregroundPackage" to lastSeen)
                }
                svc.sleepQuietly(100L)
            }
            return mapOf("launchStatus" to "unconfirmed", "foregroundPackage" to lastSeen)
        }

        internal fun findSnapshotByText(
            nodes: List<SnapshotNode>,
            query: String,
        ): SnapshotNode? = AccessibilitySnapshotMatcher.findByText(nodes, query)
    }
}
