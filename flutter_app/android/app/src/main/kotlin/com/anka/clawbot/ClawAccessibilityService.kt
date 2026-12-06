package com.anka.clawbot

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.graphics.Path
import android.graphics.Rect
import android.os.Build
import android.os.Bundle
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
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
    ) {
        fun toMap(): Map<String, Any> = mapOf(
            "id" to id,
            "class" to className,
            "text" to text,
            "desc" to desc,
            "bounds" to "[${bounds.left},${bounds.top},${bounds.right},${bounds.bottom}]",
            "clickable" to clickable,
            "editable" to editable,
            "scrollable" to scrollable,
            "checked" to checked,
        )
    }

    @Volatile
    private var lastSnapshot: List<SnapshotNode> = emptyList()

    @Volatile
    private var lastSnapshotMeta: SnapshotMeta? = null

    @Volatile
    private var lastPackageName: String = ""

    private val windowGenerations = WindowContentGenerations()
    private val overlayLock = Any()
    @Volatile
    private var automationOverlay: AgentAutomationOverlay? = null

    override fun onServiceConnected() {
        super.onServiceConnected()
        instanceRef.set(this)
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        if (event == null) return
        val pkg = event.packageName?.toString()
        if (!pkg.isNullOrBlank()) {
            lastPackageName = pkg
        }
        val type = event.eventType
        if (type == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED) {
            if (event.windowId >= 0) windowGenerations.advance(event.windowId)
        } else if (type == AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED &&
            (event.contentChangeTypes and AccessibilityEvent.CONTENT_CHANGE_TYPE_SUBTREE) != 0
        ) {
            if (event.windowId >= 0) windowGenerations.advance(event.windowId)
        }
    }

    override fun onInterrupt() {
        // Nothing to interrupt; all operations are synchronous on-demand calls.
    }

    override fun onDestroy() {
        val overlay = synchronized(overlayLock) { automationOverlay.also { automationOverlay = null } }
        overlay?.destroy()
        instanceRef.compareAndSet(this, null)
        lastSnapshot = emptyList()
        lastSnapshotMeta = null
        windowGenerations.clear()
        super.onDestroy()
    }

    fun executeAction(action: String, params: Map<String, Any?>): Map<String, Any?> {
        return try {
            when (action) {
                "status" -> mapOf(
                    "ok" to true,
                    "enabled" to true,
                    "packageName" to currentPackageName(),
                )
                "dump" -> dumpUiTree()
                "click" -> performClick(params, longClick = false)
                "long_click" -> performClick(params, longClick = true)
                "type" -> performType(params)
                "scroll" -> performScroll(params)
                "swipe" -> performSwipe(params)
                "wait" -> performWait(params)
                "global" -> performGlobal(params)
                "overlay_status" -> handleOverlayStatus(params)
                "capture_text" -> captureVisibleScreenText(
                    excludePackage = params["excludePackage"]?.toString() ?: packageName,
                    maxChars = (params["maxChars"] as? Number)?.toInt()
                        ?: FloatingAssistLogic.MAX_SCREEN_TEXT_CHARS,
                )
                "screenshot" -> performScreenshot(params)
                else -> mapOf("ok" to false, "error" to "Unknown android_ui action: $action")
            }
        } catch (e: Exception) {
            mapOf("ok" to false, "error" to (e.message ?: "Accessibility action failed"))
        }
    }

    private fun currentPackageName(): String {
        val root = rootInActiveWindow
        return try {
            root?.packageName?.toString() ?: lastPackageName
        } finally {
            root?.recycle()
        }
    }

    private fun captureCurrentSnapshot(): Triple<String, List<SnapshotNode>, Pair<Int, Int>>? {
        val roots = resolveTargetApplicationRoots(excludePackage = "")
        if (roots.isEmpty()) return null
        val metrics = resources.displayMetrics
        val screenRect = Rect(0, 0, metrics.widthPixels, metrics.heightPixels)
        val collected = mutableListOf<SnapshotNode>()
        try {
            val primaryPkg = roots.first().packageName?.toString().orEmpty().ifBlank { lastPackageName }
            if (primaryPkg.isNotBlank()) lastPackageName = primaryPkg
            val samePkgRoots = roots.filter {
                val p = it.packageName?.toString().orEmpty()
                primaryPkg.isEmpty() || p == primaryPkg
            }
            for (root in samePkgRoots) {
                if (collected.size >= MAX_SNAPSHOT_NODES) break
                AccessibilityTreeCollector.collectNodes(root, collected, screenRect, depth = 0)
            }
            if (collected.isEmpty()) {
                for (root in roots) {
                    if (root in samePkgRoots) continue
                    if (collected.size >= MAX_SNAPSHOT_NODES) break
                    AccessibilityTreeCollector.collectNodes(root, collected, screenRect, depth = 0)
                }
            }
            val snapshot = collected.toList()
            val primaryWinId = roots.first().windowId
            lastSnapshot = snapshot
            lastSnapshotMeta = SnapshotMeta(
                packageName = primaryPkg,
                windowId = primaryWinId,
                generation = windowGenerations.current(primaryWinId),
                capturedAtMs = System.currentTimeMillis(),
            )
            return Triple(primaryPkg, snapshot, metrics.widthPixels to metrics.heightPixels)
        } finally {
            for (root in roots) {
                try {
                    root.recycle()
                } catch (_: Exception) {
                }
            }
        }
    }

    private fun blockedSensitiveResult(): Map<String, Any?>? {
        val (pkg, blocked) = inspectForegroundPackageForCapture(excludePackage = "")
        if (!blocked) return null
        return mapOf(
            "ok" to false,
            "blocked" to true,
            "packageName" to pkg,
            "error" to "为保护隐私，支付与银行类应用不支持无障碍自动化操作",
        )
    }

    private fun dumpUiTree(): Map<String, Any?> {
        blockedSensitiveResult()?.let { return it }
        val captured = captureCurrentSnapshot()
            ?: return mapOf("ok" to false, "error" to "No active window available.")
        val (primaryPkg, snapshot, dims) = captured
        return mapOf(
            "ok" to true,
            "packageName" to primaryPkg,
            "screenWidth" to dims.first,
            "screenHeight" to dims.second,
            "nodes" to snapshot.map { it.toMap() },
        )
    }

    private fun performScreenshot(params: Map<String, Any?>): Map<String, Any?> {
        blockedSensitiveResult()?.let { return it }
        val excludePackage = params["excludePackage"]?.toString() ?: packageName
        val annotate = (params["annotate"] as? Boolean) ?: true
        val snapshotNodes = if (annotate) captureCurrentSnapshot()?.second.orEmpty() else emptyList()
        val overlay = automationOverlay
        val hidOverlay = overlay?.isVisible() == true
        if (hidOverlay) {
            overlay?.setTemporarilyHidden(true)
            sleepQuietly(60L)
        }
        return try {
            val res = ScreenCaptureHelper.captureScreenshotSync(
                service = this,
                excludePackage = excludePackage,
                annotate = annotate,
                overlayNodes = snapshotNodes,
            )
            if (res["ok"] == true && annotate && snapshotNodes.isNotEmpty()) res + ("nodes" to snapshotNodes.map { it.toMap() }) else res
        } finally {
            if (hidOverlay) overlay?.setTemporarilyHidden(false)
        }
    }

    private fun performWait(params: Map<String, Any?>): Map<String, Any?> {
        val durationMs = ((params["duration_ms"] as? Number)?.toLong() ?: 1000L).coerceIn(100L, 5000L)
        sleepQuietly(durationMs)
        val pkg = currentPackageName()
        return mapOf("ok" to true, "packageName" to pkg, "message" to "Waited ${durationMs}ms. Foreground package: ${pkg.ifBlank { "unknown" }}.")
    }

    private fun sleepQuietly(ms: Long) {
        try { Thread.sleep(ms) } catch (_: InterruptedException) { Thread.currentThread().interrupt() }
    }

    private fun handleOverlayStatus(params: Map<String, Any?>): Map<String, Any?> {
        val visible = (params["visible"] as? Boolean) ?: false
        val seq = (params["seq"] as? Number)?.toLong() ?: -1L
        if (!visible) {
            automationOverlay?.hide(seq)
            return mapOf("ok" to true, "shown" to false)
        }
        val sessionId = params["sessionId"]?.toString()
        val text = params["text"]?.toString().orEmpty()
        val overlay = synchronized(overlayLock) {
            automationOverlay ?: AgentAutomationOverlay(this).also { automationOverlay = it }
        }
        overlay.showOrUpdate(sessionId = sessionId, text = text, seq = seq)
        return mapOf("ok" to true, "shown" to true)
    }

    /**
     * Inspects candidate foreground windows for sensitive banking/payment apps
     * before triggering visual screenshot capture.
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
     * Traverses non-ClawChat application windows in priority order so multi-
     * window apps (e.g. WeChat mini-programs, XWeb articles, floating sheets)
     * still yield text, while strictly skipping password fields and blocking
     * sensitive payment/banking apps across all visible windows.
     */
    fun captureVisibleScreenText(
        excludePackage: String = packageName,
        maxChars: Int = FloatingAssistLogic.MAX_SCREEN_TEXT_CHARS,
        includeOffscreen: Boolean = false,
    ): Map<String, Any?> {
        val roots = resolveTargetApplicationRoots(excludePackage)
        if (roots.isEmpty()) {
            return mapOf(
                "ok" to false,
                "error" to "当前屏幕没有可读取的应用内容",
            )
        }
        val metrics = resources.displayMetrics
        val screenRect = Rect(0, 0, metrics.widthPixels, metrics.heightPixels)
        val itemCap = if (includeOffscreen) 1200 else MAX_CAPTURE_ITEMS
        val charCeiling = if (includeOffscreen) FloatingLongCaptureLogic.MAX_LONG_TEXT_CHARS else 8000
        try {
            // Security invariant: block if ANY visible candidate app window is sensitive.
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
            val primaryRoots = roots.filter { it.packageName?.toString().orEmpty() == topPkg }
            val secondaryRoots = roots.filter { it.packageName?.toString().orEmpty() != topPkg }

            val collected = ArrayList<FloatingAssistLogic.ScreenTextItem>(64)
            val relaxedFallback = ArrayList<FloatingAssistLogic.ScreenTextItem>(64)
            for (root in primaryRoots) {
                AccessibilityTreeCollector.collectVisibleTextItems(
                    root,
                    collected,
                    relaxedFallback,
                    screenRect,
                    depth = 0,
                    maxItems = itemCap,
                    includeOffscreen = includeOffscreen,
                )
            }
            var chosenPkg = topPkg
            if (collected.isEmpty() && relaxedFallback.isEmpty()) {
                for (root in secondaryRoots) {
                    AccessibilityTreeCollector.collectVisibleTextItems(
                        root,
                        collected,
                        relaxedFallback,
                        screenRect,
                        depth = 0,
                        maxItems = itemCap,
                        includeOffscreen = includeOffscreen,
                    )
                    if (collected.isNotEmpty() || relaxedFallback.isNotEmpty()) {
                        chosenPkg = root.packageName?.toString().orEmpty().ifBlank { topPkg }
                        break
                    }
                }
            }

            val sourceItems = if (collected.isNotEmpty()) collected else relaxedFallback
            val maxBottom = sourceItems.maxOfOrNull { it.bottom } ?: 0
            val text = FloatingAssistLogic.extractVisibleScreenText(
                sourceItems,
                maxChars = maxChars.coerceIn(200, charCeiling),
            )
            if (text.isBlank()) {
                return mapOf(
                    "ok" to false,
                    "packageName" to chosenPkg,
                    "error" to "未在当前页面读取到文字内容（图片或画布类界面可能不支持无障碍读字）",
                )
            }
            return mapOf(
                "ok" to true,
                "packageName" to chosenPkg,
                "text" to text,
                "charCount" to text.length,
                "maxBottom" to maxBottom,
                "screenHeight" to metrics.heightPixels,
            )
        } finally {
            for (root in roots) {
                try {
                    root.recycle()
                } catch (_: Exception) {
                }
            }
        }
    }

    private fun resolveTargetApplicationRoots(excludePackage: String): List<AccessibilityNodeInfo> {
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

    private fun checkSnapshotFreshnessIfTargetingSnapshot(
        params: Map<String, Any?>,
        usesSnapshot: Boolean,
    ): Map<String, Any?>? {
        if (!usesSnapshot || (params["force"] as? Boolean) == true) return null
        val roots = resolveTargetApplicationRoots(excludePackage = "")
        val (curPkg, curWinId) = try {
            val primary = roots.firstOrNull()
            (primary?.packageName?.toString().orEmpty().ifBlank { lastPackageName }) to (primary?.windowId ?: -1)
        } finally {
            for (r in roots) {
                try {
                    r.recycle()
                } catch (_: Exception) {
                }
            }
        }
        val curGen = if (curWinId >= 0) windowGenerations.current(curWinId) else 0L
        val check = SnapshotFreshnessPolicy.check(lastSnapshotMeta, curPkg, curWinId, curGen, System.currentTimeMillis())
        return if (check.fresh) null else mapOf(
            "ok" to false,
            "stale" to true,
            "error" to "stale_snapshot: ${check.reason}. Run dump or screenshot again before clicking/typing.",
        )
    }

    private fun performClick(
        params: Map<String, Any?>,
        longClick: Boolean,
    ): Map<String, Any?> {
        blockedSensitiveResult()?.let { return it }
        val nodeId = (params["node_id"] as? Number)?.toInt()
        val matchText = (params["text"] as? String)?.trim()
        checkSnapshotFreshnessIfTargetingSnapshot(
            params,
            usesSnapshot = nodeId != null || !matchText.isNullOrEmpty(),
        )?.let { return it }
        val x = (params["x"] as? Number)?.toInt()
        val y = (params["y"] as? Number)?.toInt()

        val target: SnapshotNode? = when {
            nodeId != null -> lastSnapshot.firstOrNull { it.id == nodeId }
            !matchText.isNullOrEmpty() -> findSnapshotByText(lastSnapshot, matchText)
            else -> null
        }

        val tapX: Float
        val tapY: Float
        val label: String

        if (target != null) {
            tapX = target.bounds.exactCenterX()
            tapY = target.bounds.exactCenterY()
            label = target.text.ifEmpty { target.desc.ifEmpty { "node #${target.id}" } }
        } else if (x != null && y != null) {
            tapX = x.toFloat()
            tapY = y.toFloat()
            label = "($x,$y)"
        } else {
            return mapOf(
                "ok" to false,
                "error" to "Target not found. Run dump first or provide valid node_id, text, or x/y.",
            )
        }

        val duration = if (longClick) 650L else 60L
        val topGuardPx = resources.displayMetrics.density * 110f
        val overlay = automationOverlay
        val hidOverlay = tapY < topGuardPx && overlay?.isVisible() == true
        if (hidOverlay) {
            overlay?.setTemporarilyHidden(true)
            sleepQuietly(35L)
        }
        val ok = try {
            dispatchTapGesture(tapX, tapY, duration)
        } finally {
            if (hidOverlay) overlay?.setTemporarilyHidden(false)
        }
        return if (ok) {
            mapOf(
                "ok" to true,
                "message" to "${if (longClick) "Long-clicked" else "Clicked"} $label at (${tapX.toInt()},${tapY.toInt()}).",
            )
        } else {
            mapOf("ok" to false, "error" to "Gesture dispatch failed.")
        }
    }

    private fun performType(params: Map<String, Any?>): Map<String, Any?> {
        blockedSensitiveResult()?.let { return it }
        val text = params["text"] as? String
            ?: return mapOf("ok" to false, "error" to "Parameter 'text' is required for type.")
        val nodeId = (params["node_id"] as? Number)?.toInt()
        checkSnapshotFreshnessIfTargetingSnapshot(params, usesSnapshot = nodeId != null)?.let { return it }
        val submit = (params["submit"] as? Boolean) ?: false
        val mode = (params["mode"] as? String)?.trim()?.lowercase() ?: "replace"

        val roots = resolveTargetApplicationRoots(excludePackage = "")
        if (roots.isEmpty()) {
            return mapOf("ok" to false, "error" to "No active window available.")
        }
        try {
            val snapshotTarget = nodeId?.let { id -> lastSnapshot.firstOrNull { it.id == id } }
            val node = if (snapshotTarget != null) {
                roots.firstNotNullOfOrNull { r ->
                    AccessibilityTreeCollector.findLiveNodeByBounds(r, snapshotTarget.bounds, editableOnly = true)
                } ?: roots.firstNotNullOfOrNull { r ->
                    AccessibilityTreeCollector.findLiveNodeByBounds(r, snapshotTarget.bounds, editableOnly = false)
                }
            } else {
                roots.firstNotNullOfOrNull { r -> r.findFocus(AccessibilityNodeInfo.FOCUS_INPUT) }
                    ?: roots.firstNotNullOfOrNull { r -> AccessibilityTreeCollector.findFirstEditableNode(r, depth = 0) }
            }
            if (node == null) {
                return mapOf("ok" to false, "error" to "No editable text field found. Tap the input field first or pass node_id from dump.")
            }
            try {
                if (node.isPassword) {
                    return mapOf("ok" to false, "blocked" to true, "error" to "Password fields are protected from automated text entry.")
                }
                val showingHint = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && node.isShowingHintText
                val currentText = if (showingHint) "" else (node.text?.toString() ?: "")
                val plan = TextEditPlanner.compute(mode, currentText, text, node.textSelectionStart, node.textSelectionEnd, false)
                    ?: return mapOf("ok" to false, "error" to "Invalid type mode '$mode' or unsupported text selection.")
                node.performAction(AccessibilityNodeInfo.ACTION_FOCUS)
                val args = Bundle().apply {
                    putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, plan.text)
                }
                if (!node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)) {
                    return mapOf("ok" to false, "error" to "Target node rejected ACTION_SET_TEXT.")
                }
                if (mode != "replace" && plan.cursor >= 0) {
                    val selArgs = Bundle().apply {
                        putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, plan.cursor)
                        putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, plan.cursor)
                    }
                    node.performAction(AccessibilityNodeInfo.ACTION_SET_SELECTION, selArgs)
                }
                if (!submit) return mapOf("ok" to true, "message" to "Entered ${text.length} chars (mode=$mode).")
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    sleepQuietly(80L)
                    val submitted = node.performAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.id)
                    val msg = if (submitted) "Entered ${text.length} chars and submitted via IME enter." else "Entered ${text.length} chars (target did not accept IME enter; tap the Search/Send button)."
                    return mapOf("ok" to true, "submitted" to submitted, "message" to msg)
                }
                return mapOf("ok" to true, "submitted" to false, "message" to "Entered ${text.length} chars (IME enter requires Android 11+; tap the Search/Send button).")
            } finally {
                if (roots.none { it === node }) node.recycle()
            }
        } finally {
            for (r in roots) {
                try {
                    r.recycle()
                } catch (_: Exception) {
                }
            }
        }
    }

    private fun performScroll(params: Map<String, Any?>): Map<String, Any?> {
        val direction = ((params["direction"] as? String) ?: "down").lowercase()
        val metrics = resources.displayMetrics
        val w = metrics.widthPixels.toFloat()
        val h = metrics.heightPixels.toFloat()
        val (x1, y1, x2, y2) = when (direction) {
            "up" -> listOf(w * 0.5f, h * 0.30f, w * 0.5f, h * 0.75f)
            "left" -> listOf(w * 0.25f, h * 0.5f, w * 0.80f, h * 0.5f)
            "right" -> listOf(w * 0.80f, h * 0.5f, w * 0.25f, h * 0.5f)
            else -> listOf(w * 0.5f, h * 0.75f, w * 0.5f, h * 0.30f)
        }
        val ok = dispatchSwipeGesture(x1, y1, x2, y2, 320L)
        return if (ok) {
            mapOf("ok" to true, "message" to "Scrolled $direction.")
        } else {
            mapOf("ok" to false, "error" to "Scroll gesture failed.")
        }
    }

    private fun performSwipe(params: Map<String, Any?>): Map<String, Any?> {
        val x1 = (params["x1"] as? Number)?.toFloat()
        val y1 = (params["y1"] as? Number)?.toFloat()
        val x2 = (params["x2"] as? Number)?.toFloat()
        val y2 = (params["y2"] as? Number)?.toFloat()
        if (x1 == null || y1 == null || x2 == null || y2 == null) {
            return mapOf("ok" to false, "error" to "x1, y1, x2, y2 are required for swipe.")
        }
        val duration = ((params["duration_ms"] as? Number)?.toLong() ?: 300L)
            .coerceIn(100L, 2000L)
        val ok = dispatchSwipeGesture(x1, y1, x2, y2, duration)
        return if (ok) {
            mapOf("ok" to true, "message" to "Swiped (${x1.toInt()},${y1.toInt()}) -> (${x2.toInt()},${y2.toInt()}).")
        } else {
            mapOf("ok" to false, "error" to "Swipe gesture failed.")
        }
    }

    private fun performGlobal(params: Map<String, Any?>): Map<String, Any?> {
        val name = ((params["global_action"] as? String) ?: "").lowercase()
        val code = when (name) {
            "back" -> GLOBAL_ACTION_BACK
            "home" -> GLOBAL_ACTION_HOME
            "recents" -> GLOBAL_ACTION_RECENTS
            "notifications" -> GLOBAL_ACTION_NOTIFICATIONS
            "quick_settings" -> GLOBAL_ACTION_QUICK_SETTINGS
            else -> return mapOf("ok" to false, "error" to "Unknown global_action: $name")
        }
        val ok = performGlobalAction(code)
        return if (ok) {
            mapOf("ok" to true, "message" to "Performed global action: $name.")
        } else {
            mapOf("ok" to false, "error" to "Global action '$name' failed.")
        }
    }

    private fun dispatchTapGesture(x: Float, y: Float, durationMs: Long): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return false
        val path = Path().apply { moveTo(x, y) }
        val stroke = GestureDescription.StrokeDescription(path, 0L, durationMs)
        return runGestureSync(GestureDescription.Builder().addStroke(stroke).build())
    }

    private fun dispatchSwipeGesture(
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
                    if (svc.blockedSensitiveResult() != null) {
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
