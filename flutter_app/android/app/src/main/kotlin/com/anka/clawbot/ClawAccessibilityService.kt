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
    private var lastPackageName: String = ""

    override fun onServiceConnected() {
        super.onServiceConnected()
        instanceRef.set(this)
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        val pkg = event?.packageName?.toString()
        if (!pkg.isNullOrBlank()) {
            lastPackageName = pkg
        }
    }

    override fun onInterrupt() {
        // Nothing to interrupt; all operations are synchronous on-demand calls.
    }

    override fun onDestroy() {
        instanceRef.compareAndSet(this, null)
        lastSnapshot = emptyList()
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
                "global" -> performGlobal(params)
                "capture_text" -> captureVisibleScreenText(
                    excludePackage = params["excludePackage"]?.toString() ?: packageName,
                    maxChars = (params["maxChars"] as? Number)?.toInt()
                        ?: FloatingAssistLogic.MAX_SCREEN_TEXT_CHARS,
                )
                "screenshot" -> ScreenCaptureHelper.captureScreenshotSync(
                    service = this,
                    excludePackage = params["excludePackage"]?.toString() ?: packageName,
                )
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

    private fun dumpUiTree(): Map<String, Any?> {
        val roots = resolveTargetApplicationRoots(excludePackage = "")
        if (roots.isEmpty()) {
            return mapOf("ok" to false, "error" to "No active window available.")
        }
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
                collectNodes(root, collected, screenRect, depth = 0)
            }
            if (collected.isEmpty()) {
                for (root in roots) {
                    if (root in samePkgRoots) continue
                    if (collected.size >= MAX_SNAPSHOT_NODES) break
                    collectNodes(root, collected, screenRect, depth = 0)
                }
            }
            lastSnapshot = collected.toList()
            return mapOf(
                "ok" to true,
                "packageName" to primaryPkg,
                "screenWidth" to metrics.widthPixels,
                "screenHeight" to metrics.heightPixels,
                "nodes" to collected.map { it.toMap() },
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
                collectVisibleTextItems(root, collected, relaxedFallback, screenRect, depth = 0)
            }
            var chosenPkg = topPkg
            if (collected.isEmpty() && relaxedFallback.isEmpty()) {
                for (root in secondaryRoots) {
                    collectVisibleTextItems(root, collected, relaxedFallback, screenRect, depth = 0)
                    if (collected.isNotEmpty() || relaxedFallback.isNotEmpty()) {
                        chosenPkg = root.packageName?.toString().orEmpty().ifBlank { topPkg }
                        break
                    }
                }
            }

            val sourceItems = if (collected.isNotEmpty()) collected else relaxedFallback
            val text = FloatingAssistLogic.extractVisibleScreenText(
                sourceItems,
                maxChars = maxChars.coerceIn(200, 8000),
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

    private fun collectVisibleTextItems(
        node: AccessibilityNodeInfo,
        out: MutableList<FloatingAssistLogic.ScreenTextItem>,
        relaxedFallback: MutableList<FloatingAssistLogic.ScreenTextItem>,
        screenRect: Rect,
        depth: Int,
    ) {
        if (depth > MAX_CAPTURE_DEPTH || out.size >= MAX_CAPTURE_ITEMS) return
        if (node.isPassword) return

        val visible = node.isVisibleToUser
        val rawText = node.text?.toString()?.trim().orEmpty()
        val rawDesc = node.contentDescription?.toString()?.trim().orEmpty()
        val chosen = if (rawText.isNotEmpty()) rawText else rawDesc
        if (chosen.isNotEmpty()) {
            val bounds = Rect()
            node.getBoundsInScreen(bounds)
            val onScreen = !bounds.isEmpty &&
                (screenRect.isEmpty || Rect.intersects(screenRect, bounds))
            if (onScreen) {
                if (visible) {
                    out.add(
                        FloatingAssistLogic.ScreenTextItem(
                            text = chosen.take(600),
                            top = bounds.top,
                            visible = true,
                            isPassword = false,
                        ),
                    )
                } else if (node.childCount == 0 && relaxedFallback.size < MAX_CAPTURE_ITEMS) {
                    // WeChat / XWeb custom views sometimes misreport isVisibleToUser=false
                    // even when bounds lie squarely inside the active viewport.
                    relaxedFallback.add(
                        FloatingAssistLogic.ScreenTextItem(
                            text = chosen.take(600),
                            top = bounds.top,
                            visible = true,
                            isPassword = false,
                        ),
                    )
                }
            }
        }

        // Do NOT early-return when `!visible`: custom containers (WeChat/XWeb)
        // frequently report invisible parents around visible child text nodes.
        val count = node.childCount
        for (i in 0 until count) {
            if (out.size >= MAX_CAPTURE_ITEMS) break
            val child = node.getChild(i) ?: continue
            try {
                collectVisibleTextItems(child, out, relaxedFallback, screenRect, depth + 1)
            } finally {
                child.recycle()
            }
        }
    }

    private fun collectNodes(
        node: AccessibilityNodeInfo,
        out: MutableList<SnapshotNode>,
        screenRect: Rect,
        depth: Int,
    ) {
        if (depth > MAX_TREE_DEPTH || out.size >= MAX_SNAPSHOT_NODES) return
        if (node.isPassword) return

        val visible = node.isVisibleToUser
        val text = (node.text?.toString() ?: "").trim().take(120)
        val desc = (node.contentDescription?.toString() ?: "").trim().take(120)
        val clickable = node.isClickable
        val editable = node.isEditable
        val scrollable = node.isScrollable
        val checked = node.isChecked
        val bounds = Rect()
        node.getBoundsInScreen(bounds)

        val onScreen = !bounds.isEmpty &&
            (screenRect.isEmpty || Rect.intersects(screenRect, bounds))
        val meaningful = visible && onScreen &&
            (clickable || editable || scrollable || text.isNotEmpty() || desc.isNotEmpty())
        if (meaningful) {
            val simpleClass = (node.className?.toString() ?: "View").substringAfterLast('.')
            out.add(
                SnapshotNode(
                    id = out.size + 1,
                    className = simpleClass,
                    text = text,
                    desc = desc,
                    bounds = bounds,
                    clickable = clickable,
                    editable = editable,
                    scrollable = scrollable,
                    checked = checked,
                ),
            )
        }

        val count = node.childCount
        for (i in 0 until count) {
            if (out.size >= MAX_SNAPSHOT_NODES) break
            val child = node.getChild(i) ?: continue
            try {
                collectNodes(child, out, screenRect, depth + 1)
            } finally {
                child.recycle()
            }
        }
    }

    private fun performClick(
        params: Map<String, Any?>,
        longClick: Boolean,
    ): Map<String, Any?> {
        val nodeId = (params["node_id"] as? Number)?.toInt()
        val matchText = (params["text"] as? String)?.trim()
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
        val ok = dispatchTapGesture(tapX, tapY, duration)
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
        val text = params["text"] as? String
            ?: return mapOf("ok" to false, "error" to "Parameter 'text' is required for type.")
        val nodeId = (params["node_id"] as? Number)?.toInt()

        val root = rootInActiveWindow
            ?: return mapOf("ok" to false, "error" to "No active window available.")
        try {
            val snapshotTarget = nodeId?.let { id -> lastSnapshot.firstOrNull { it.id == id } }
            val node = if (snapshotTarget != null) {
                findLiveNodeByBounds(root, snapshotTarget.bounds, editableOnly = true)
                    ?: findLiveNodeByBounds(root, snapshotTarget.bounds, editableOnly = false)
            } else {
                root.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
                    ?: findFirstEditableNode(root, depth = 0)
            }

            if (node == null) {
                return mapOf(
                    "ok" to false,
                    "error" to "No editable text field found. Tap the input field first or pass node_id from dump.",
                )
            }
            try {
                node.performAction(AccessibilityNodeInfo.ACTION_FOCUS)
                val args = Bundle().apply {
                    putCharSequence(
                        AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE,
                        text,
                    )
                }
                val ok = node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
                return if (ok) {
                    mapOf("ok" to true, "message" to "Entered ${text.length} chars.")
                } else {
                    mapOf("ok" to false, "error" to "Target node rejected ACTION_SET_TEXT.")
                }
            } finally {
                if (node !== root) node.recycle()
            }
        } finally {
            root.recycle()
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

    private fun findLiveNodeByBounds(
        node: AccessibilityNodeInfo,
        targetBounds: Rect,
        editableOnly: Boolean,
        depth: Int = 0,
    ): AccessibilityNodeInfo? {
        if (depth > MAX_TREE_DEPTH) return null
        val rect = Rect()
        node.getBoundsInScreen(rect)
        if (rect == targetBounds && (!editableOnly || node.isEditable)) {
            return node
        }
        for (i in 0 until node.childCount) {
            val child = node.getChild(i) ?: continue
            val match = findLiveNodeByBounds(child, targetBounds, editableOnly, depth + 1)
            if (match != null) {
                if (match !== child) child.recycle()
                return match
            }
            child.recycle()
        }
        return null
    }

    private fun findFirstEditableNode(
        node: AccessibilityNodeInfo,
        depth: Int,
    ): AccessibilityNodeInfo? {
        if (depth > MAX_TREE_DEPTH) return null
        if (node.isEditable && node.isVisibleToUser) return node
        for (i in 0 until node.childCount) {
            val child = node.getChild(i) ?: continue
            val match = findFirstEditableNode(child, depth + 1)
            if (match != null) {
                if (match !== child) child.recycle()
                return match
            }
            child.recycle()
        }
        return null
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
                    ScreenCaptureHelper.captureScreenshotSync(svc, excludePackage)
                } catch (e: Exception) {
                    mapOf("ok" to false, "error" to (e.message ?: "截屏识屏失败"))
                }
                onResult(res)
            }.apply { isDaemon = true }.start()
        }

        fun captureScreenTextForFloating(
            excludePackage: String = "com.anka.clawbot",
            maxChars: Int = FloatingAssistLogic.MAX_SCREEN_TEXT_CHARS,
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
                )
            } catch (e: Exception) {
                mapOf("ok" to false, "error" to (e.message ?: "识屏读取失败"))
            }
        }

        fun dispatch(action: String, params: Map<String, Any?>): Map<String, Any?> {
            val svc = instanceRef.get()
            if (svc == null) {
                if (action == "status") {
                    return mapOf("ok" to true, "enabled" to false, "packageName" to "")
                }
                return mapOf(
                    "ok" to false,
                    "error" to "ClawChat Accessibility Service is not enabled in Android system settings.",
                )
            }
            return svc.executeAction(action, params)
        }

        internal fun findSnapshotByText(
            nodes: List<SnapshotNode>,
            query: String,
        ): SnapshotNode? {
            val needle = query.trim().lowercase()
            if (needle.isEmpty()) return null
            // Prefer exact match, then case-insensitive substring match.
            return nodes.firstOrNull {
                it.text.equals(needle, ignoreCase = true) ||
                    it.desc.equals(needle, ignoreCase = true)
            } ?: nodes.firstOrNull {
                it.text.lowercase().contains(needle) ||
                    it.desc.lowercase().contains(needle)
            }
        }
    }
}
