package com.anka.clawbot

import android.graphics.Rect
import android.os.Build
import android.view.accessibility.AccessibilityNodeInfo

/**
 * Bounded LRU per-window monotonic content generation tracker.
 * Ensures a window ID evicted or recreated never reuses an earlier generation
 * number so stale accessibility snapshots are reliably detected before taps.
 */
internal class WindowContentGenerations(
    private val capacity: Int = 128,
) {
    private val generations = linkedMapOf<Int, Long>()
    private var sequence = 0L

    init {
        require(capacity > 0)
    }

    @Synchronized
    fun current(windowId: Int): Long {
        if (windowId < 0) return 0L
        return generations[windowId] ?: advance(windowId)
    }

    @Synchronized
    fun advance(windowId: Int): Long {
        if (windowId < 0) return 0L
        val next = ++sequence
        generations.remove(windowId)
        generations[windowId] = next
        while (generations.size > capacity) {
            generations.remove(generations.keys.first())
        }
        return next
    }

    @Synchronized
    fun remove(windowId: Int) {
        generations.remove(windowId)
    }

    @Synchronized
    fun clear() {
        generations.clear()
    }
}

internal data class SnapshotMeta(
    val packageName: String,
    val windowId: Int,
    val generation: Long,
    val capturedAtMs: Long,
)

/**
 * Pure JVM-testable freshness check guarding `click(node_id)` and `type(node_id)`
 * against acting on stale UI snapshots after an ad popup, dialog, or navigation.
 */
internal object SnapshotFreshnessPolicy {
    data class FreshnessResult(
        val fresh: Boolean,
        val reason: String? = null,
    )

    const val DEFAULT_MAX_AGE_MS = 30_000L

    fun check(
        meta: SnapshotMeta?,
        currentPackage: String,
        currentWindowId: Int,
        currentGeneration: Long,
        nowMs: Long,
        maxAgeMs: Long = DEFAULT_MAX_AGE_MS,
    ): FreshnessResult {
        if (meta == null) return FreshnessResult(true)
        if (meta.packageName.isNotEmpty() &&
            currentPackage.isNotEmpty() &&
            meta.packageName != currentPackage
        ) {
            return FreshnessResult(
                fresh = false,
                reason = "Foreground app changed (${meta.packageName} -> $currentPackage)",
            )
        }
        if (meta.windowId >= 0 && currentWindowId >= 0 && meta.windowId != currentWindowId) {
            return FreshnessResult(
                fresh = false,
                reason = "Active window changed (${meta.windowId} -> $currentWindowId)",
            )
        }
        if (meta.generation > 0L && currentGeneration > meta.generation) {
            return FreshnessResult(
                fresh = false,
                reason = "Screen content updated since last snapshot (gen ${meta.generation} -> $currentGeneration)",
            )
        }
        if (nowMs - meta.capturedAtMs > maxAgeMs) {
            return FreshnessResult(
                fresh = false,
                reason = "Snapshot expired (>${maxAgeMs / 1000}s old)",
            )
        }
        return FreshnessResult(true)
    }
}

/**
 * Pure JVM-testable UTF-16 text edit planner supporting `replace`, `append`,
 * and cursor-aware `insert` modes while failing closed on password fields.
 */
internal object TextEditPlanner {
    data class EditPlan(
        val text: String,
        val cursor: Int,
    )

    fun compute(
        mode: String,
        currentText: String,
        incomingText: String,
        selectionStart: Int,
        selectionEnd: Int,
        isPassword: Boolean,
    ): EditPlan? {
        if (isPassword) return null
        return when (mode.trim().lowercase()) {
            "", "replace" -> EditPlan(
                text = incomingText,
                cursor = incomingText.length,
            )
            "append" -> {
                val merged = currentText + incomingText
                EditPlan(text = merged, cursor = merged.length)
            }
            "insert" -> {
                val validSelection =
                    selectionStart in 0..currentText.length &&
                        selectionEnd in 0..currentText.length
                if (!validSelection) {
                    // When a widget reports -1 (no active caret yet), append safely.
                    if (selectionStart < 0 && selectionEnd < 0) {
                        val merged = currentText + incomingText
                        EditPlan(text = merged, cursor = merged.length)
                    } else {
                        null
                    }
                } else {
                    val lower = minOf(selectionStart, selectionEnd)
                    val upper = maxOf(selectionStart, selectionEnd)
                    val merged = currentText.substring(0, lower) +
                        incomingText +
                        currentText.substring(upper)
                    EditPlan(text = merged, cursor = lower + incomingText.length)
                }
            }
            else -> null
        }
    }
}

internal object AccessibilitySnapshotMatcher {
    fun findByText(
        nodes: List<ClawAccessibilityService.SnapshotNode>,
        query: String,
    ): ClawAccessibilityService.SnapshotNode? {
        val needle = query.trim().lowercase()
        if (needle.isEmpty()) return null
        return nodes.firstOrNull {
            it.text.equals(needle, ignoreCase = true) ||
                it.desc.equals(needle, ignoreCase = true)
        } ?: nodes.firstOrNull {
            it.text.lowercase().contains(needle) ||
                it.desc.lowercase().contains(needle)
        }
    }
}

internal object AccessibilityTreeCollector {
    fun collectVisibleTextItems(
        node: AccessibilityNodeInfo,
        out: MutableList<FloatingAssistLogic.ScreenTextItem>,
        relaxedFallback: MutableList<FloatingAssistLogic.ScreenTextItem>,
        screenRect: Rect,
        depth: Int,
        maxDepth: Int = ClawAccessibilityService.MAX_CAPTURE_DEPTH,
        maxItems: Int = ClawAccessibilityService.MAX_CAPTURE_ITEMS,
        includeOffscreen: Boolean = false,
        onVisibleText: ((String) -> Unit)? = null,
        onFallbackText: ((String) -> Unit)? = null,
    ) {
        if (depth > maxDepth || out.size >= maxItems) return
        if (node.isPassword) return

        val visible = node.isVisibleToUser
        val rawText = node.text?.toString()?.trim().orEmpty()
        val rawDesc = node.contentDescription?.toString()?.trim().orEmpty()
        val chosen = if (rawText.isNotEmpty()) rawText else rawDesc
        if (chosen.isNotEmpty()) {
            val bounds = Rect()
            node.getBoundsInScreen(bounds)
            val withinRegion = if (includeOffscreen) {
                !bounds.isEmpty && bounds.bottom > 0 && bounds.right > 0 &&
                    (screenRect.isEmpty || bounds.left < screenRect.right)
            } else {
                !bounds.isEmpty && (screenRect.isEmpty || Rect.intersects(screenRect, bounds))
            }
            if (withinRegion) {
                val clipped = clipSurrogateSafe(chosen, 600)
                if (visible || includeOffscreen) {
                    onVisibleText?.invoke(chosen)
                    out.add(
                        FloatingAssistLogic.ScreenTextItem(
                            text = clipped,
                            top = bounds.top,
                            visible = true,
                            isPassword = false,
                            bottom = bounds.bottom,
                        ),
                    )
                } else if (node.childCount == 0 && relaxedFallback.size < maxItems) {
                    onFallbackText?.invoke(chosen)
                    relaxedFallback.add(
                        FloatingAssistLogic.ScreenTextItem(
                            text = clipped,
                            top = bounds.top,
                            visible = true,
                            isPassword = false,
                            bottom = bounds.bottom,
                        ),
                    )
                }
            }
        }

        val count = node.childCount
        for (i in 0 until count) {
            if (out.size >= maxItems) break
            val child = node.getChild(i) ?: continue
            try {
                collectVisibleTextItems(
                    child,
                    out,
                    relaxedFallback,
                    screenRect,
                    depth + 1,
                    maxDepth,
                    maxItems,
                    includeOffscreen,
                    onVisibleText,
                    onFallbackText,
                )
            } finally {
                child.recycle()
            }
        }
    }

    /**
     * Evaluates payment/checkout sheet cues directly against already-resolved
     * roots, keeping labeled-node budget separate from unlabeled clickable
     * nodes so unlabeled controls can never push a payment label past the cap.
     *
     * Returns `cue to scanTruncated` (`scanTruncated == true` means a safety
     * budget was hit before finishing traversal; guarded callers fail closed).
     */
    fun detectPaymentSheetInRoots(
        roots: List<AccessibilityNodeInfo>,
        screenRect: Rect,
        screenHeight: Int,
        maxDepth: Int = ClawAccessibilityService.MAX_CAPTURE_DEPTH,
        maxLabeledNodes: Int = 800,
        maxUnlabeledNodes: Int = 200,
        maxVisitedNodes: Int = 2500,
    ): String? = detectPaymentSheetWithStatus(
        roots, screenRect, screenHeight, maxDepth, maxLabeledNodes, maxUnlabeledNodes, maxVisitedNodes,
    ).first

    fun detectPaymentSheetWithStatus(
        roots: List<AccessibilityNodeInfo>,
        screenRect: Rect,
        screenHeight: Int,
        maxDepth: Int = ClawAccessibilityService.MAX_CAPTURE_DEPTH,
        maxLabeledNodes: Int = 800,
        maxUnlabeledNodes: Int = 200,
        maxVisitedNodes: Int = 2500,
    ): Pair<String?, Boolean> {
        if (roots.isEmpty()) return null to false
        val nodes = ArrayList<ClawAccessibilityService.SnapshotNode>(64)
        val counts = IntArray(3) // [0]=labeled, [1]=unlabeled, [2]=visited
        var truncated = false
        for (root in roots) {
            if (collectPaymentNodes(
                    root, nodes, screenRect, 0, maxDepth,
                    maxLabeledNodes, maxUnlabeledNodes, maxVisitedNodes, counts,
                )
            ) {
                truncated = true
            }
        }
        return IrreversibleActionGuard.detectPaymentSheet(nodes, screenHeight) to truncated
    }

    private fun collectPaymentNodes(
        node: AccessibilityNodeInfo,
        out: MutableList<ClawAccessibilityService.SnapshotNode>,
        screenRect: Rect,
        depth: Int,
        maxDepth: Int,
        maxLabeled: Int,
        maxUnlabeled: Int,
        maxVisited: Int,
        counts: IntArray,
    ): Boolean {
        if (node.isPassword) return false
        if (depth > maxDepth || counts[2] >= maxVisited) return true
        counts[2]++
        var truncated = false
        if (node.isVisibleToUser) {
            val rawText = node.text?.toString()?.trim().orEmpty()
            val rawDesc = node.contentDescription?.toString()?.trim().orEmpty()
            val hasLabel = rawText.isNotEmpty() || rawDesc.isNotEmpty()
            val bounds = Rect()
            node.getBoundsInScreen(bounds)
            val onScreen = bounds.right > bounds.left && bounds.bottom > bounds.top &&
                (screenRect.right <= screenRect.left || screenRect.bottom <= screenRect.top ||
                    (bounds.right > screenRect.left && bounds.left < screenRect.right &&
                        bounds.bottom > screenRect.top && bounds.top < screenRect.bottom))
            if (onScreen && (hasLabel || node.isClickable || node.isEditable)) {
                val underBudget = if (hasLabel) counts[0] < maxLabeled else counts[1] < maxUnlabeled
                if (underBudget) {
                    if (hasLabel) counts[0]++ else counts[1]++
                    val showingHint = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && node.isShowingHintText
                    out.add(
                        ClawAccessibilityService.SnapshotNode(
                            id = out.size + 1,
                            className = (node.className?.toString() ?: "View").substringAfterLast('.'),
                            text = clipSurrogateSafe(rawText, 600),
                            desc = clipSurrogateSafe(rawDesc, 600),
                            bounds = bounds,
                            clickable = node.isClickable,
                            editable = node.isEditable,
                            scrollable = node.isScrollable,
                            checked = node.isChecked,
                            resourceId = node.viewIdResourceName?.trim()?.take(80).orEmpty(),
                            enabled = node.isEnabled,
                            showingHint = showingHint,
                        ),
                    )
                } else if (hasLabel) {
                    truncated = true
                }
            }
        }
        val count = node.childCount
        for (i in 0 until count) {
            val child = node.getChild(i) ?: continue
            try {
                if (collectPaymentNodes(
                        child, out, screenRect, depth + 1, maxDepth,
                        maxLabeled, maxUnlabeled, maxVisited, counts,
                    )
                ) {
                    truncated = true
                }
            } finally {
                child.recycle()
            }
        }
        return truncated
    }

    private fun clipSurrogateSafe(text: String, maxChars: Int): String {
        if (text.length <= maxChars) return text
        val end = if (maxChars > 0 && Character.isHighSurrogate(text[maxChars - 1])) {
            maxChars - 1
        } else {
            maxChars
        }
        return if (end > 0) text.substring(0, end) else ""
    }

    fun collectNodes(
        node: AccessibilityNodeInfo,
        out: MutableList<ClawAccessibilityService.SnapshotNode>,
        screenRect: Rect,
        depth: Int,
        maxDepth: Int = ClawAccessibilityService.MAX_TREE_DEPTH,
        maxNodes: Int = ClawAccessibilityService.MAX_SNAPSHOT_NODES,
    ) {
        if (depth > maxDepth || out.size >= maxNodes) return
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
            val resourceId = node.viewIdResourceName?.trim()?.take(80).orEmpty()
            val focused = node.isFocused
            val enabled = node.isEnabled
            val selected = node.isSelected
            val showingHint = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && node.isShowingHintText
            val hintText = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                node.hintText?.toString()?.trim()?.take(80).orEmpty()
            } else {
                ""
            }
            out.add(
                ClawAccessibilityService.SnapshotNode(
                    id = out.size + 1,
                    className = simpleClass,
                    text = text,
                    desc = desc,
                    bounds = bounds,
                    clickable = clickable,
                    editable = editable,
                    scrollable = scrollable,
                    checked = checked,
                    resourceId = resourceId,
                    focused = focused,
                    enabled = enabled,
                    selected = selected,
                    showingHint = showingHint,
                    hintText = hintText,
                ),
            )
        }

        val count = node.childCount
        for (i in 0 until count) {
            if (out.size >= maxNodes) break
            val child = node.getChild(i) ?: continue
            try {
                collectNodes(child, out, screenRect, depth + 1, maxDepth, maxNodes)
            } finally {
                child.recycle()
            }
        }
    }

    fun findLiveNodeByBounds(
        node: AccessibilityNodeInfo,
        targetBounds: Rect,
        editableOnly: Boolean,
        depth: Int = 0,
        maxDepth: Int = ClawAccessibilityService.MAX_TREE_DEPTH,
    ): AccessibilityNodeInfo? {
        if (depth > maxDepth) return null
        val rect = Rect()
        node.getBoundsInScreen(rect)
        if (rect == targetBounds && (!editableOnly || node.isEditable)) {
            return node
        }
        for (i in 0 until node.childCount) {
            val child = node.getChild(i) ?: continue
            val match = findLiveNodeByBounds(child, targetBounds, editableOnly, depth + 1, maxDepth)
            if (match != null) {
                if (match !== child) child.recycle()
                return match
            }
            child.recycle()
        }
        return null
    }

    fun findFirstEditableNode(
        node: AccessibilityNodeInfo,
        depth: Int,
        maxDepth: Int = ClawAccessibilityService.MAX_TREE_DEPTH,
    ): AccessibilityNodeInfo? {
        if (depth > maxDepth) return null
        if (node.isEditable && node.isVisibleToUser) return node
        for (i in 0 until node.childCount) {
            val child = node.getChild(i) ?: continue
            val match = findFirstEditableNode(child, depth + 1, maxDepth)
            if (match != null) {
                if (match !== child) child.recycle()
                return match
            }
            child.recycle()
        }
        return null
    }
}
