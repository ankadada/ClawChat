package com.anka.clawbot

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.graphics.Path
import android.graphics.Rect
import android.os.Build
import android.os.Bundle
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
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
        val root = rootInActiveWindow
            ?: return mapOf("ok" to false, "error" to "No active window available.")
        val metrics = resources.displayMetrics
        val collected = mutableListOf<SnapshotNode>()
        try {
            val pkg = root.packageName?.toString() ?: lastPackageName
            if (pkg.isNotBlank()) lastPackageName = pkg
            collectNodes(root, collected, depth = 0)
            lastSnapshot = collected.toList()
            return mapOf(
                "ok" to true,
                "packageName" to pkg,
                "screenWidth" to metrics.widthPixels,
                "screenHeight" to metrics.heightPixels,
                "nodes" to collected.map { it.toMap() },
            )
        } finally {
            root.recycle()
        }
    }

    private fun collectNodes(
        node: AccessibilityNodeInfo,
        out: MutableList<SnapshotNode>,
        depth: Int,
    ) {
        if (depth > MAX_TREE_DEPTH || out.size >= MAX_SNAPSHOT_NODES) return
        if (!node.isVisibleToUser) return

        val text = (node.text?.toString() ?: "").trim().take(120)
        val desc = (node.contentDescription?.toString() ?: "").trim().take(120)
        val clickable = node.isClickable
        val editable = node.isEditable
        val scrollable = node.isScrollable
        val checked = node.isChecked
        val bounds = Rect()
        node.getBoundsInScreen(bounds)

        val meaningful = !bounds.isEmpty &&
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
                collectNodes(child, out, depth + 1)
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
        const val MAX_TREE_DEPTH = 24
        const val MAX_SNAPSHOT_NODES = 120

        private val instanceRef = AtomicReference<ClawAccessibilityService?>(null)

        fun isRunning(): Boolean = instanceRef.get() != null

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
