package com.anka.clawbot

import android.graphics.Rect
import kotlin.math.abs
import kotlin.math.max

/**
 * Assigns cross-frame stable integer IDs (`SnapshotNode.id`) within a foreground
 * package/session so UI elements keep the same `node_id` across scrolls and small
 * text/state updates. Resets cleanly when switching apps, sessions, or after IDs
 * grow large so Set-of-Mark badges stay concise.
 */
internal class UiSnapshotRefStabilizer {
    private var counter: Int = 0
    private var lastPackageName: String = ""
    private var lastSessionKey: String = ""
    private var previous: List<ClawAccessibilityService.SnapshotNode> = emptyList()

    data class StagedAssignment(
        val counter: Int,
        val lastPackageName: String,
        val lastSessionKey: String,
        val assigned: List<ClawAccessibilityService.SnapshotNode>,
    )

    @Synchronized
    fun assign(
        packageName: String,
        rawNodes: List<ClawAccessibilityService.SnapshotNode>,
        screenWidth: Int = 1080,
        screenHeight: Int = 2400,
        sessionKey: String = "",
    ): List<ClawAccessibilityService.SnapshotNode> {
        val staged = stage(packageName, rawNodes, screenWidth, screenHeight, sessionKey)
        commit(staged)
        return staged.assigned
    }

    @Synchronized
    fun stage(
        packageName: String,
        rawNodes: List<ClawAccessibilityService.SnapshotNode>,
        screenWidth: Int = 1080,
        screenHeight: Int = 2400,
        sessionKey: String = "",
    ): StagedAssignment {
        val packageSwitched = lastPackageName.isNotEmpty() && packageName != lastPackageName
        val sessionSwitched = sessionKey.isNotEmpty() && lastSessionKey.isNotEmpty() && sessionKey != lastSessionKey
        var nextCounter = if (packageSwitched || sessionSwitched || counter > RESET_COUNTER_THRESHOLD) {
            0
        } else {
            counter
        }
        val prev = if (packageSwitched || sessionSwitched || counter > RESET_COUNTER_THRESHOLD) {
            emptyList()
        } else {
            previous
        }
        val nextSessionKey = if (sessionKey.isNotEmpty()) sessionKey else lastSessionKey

        val effH = maxOf(
            if (screenWidth > 0) screenWidth else 1080,
            if (screenHeight > 0) screenHeight else 2400,
        )
        val moveLimit = max(360, effH * 40 / 100)
        val changeLimit = max(60, effH * 6 / 100)

        val taken = BooleanArray(prev.size)
        val assigned = arrayOfNulls<ClawAccessibilityService.SnapshotNode>(rawNodes.size)

        val prevByKey = prev.indices.groupBy { identityKey(prev[it]) }
        val newByKey = rawNodes.indices.groupBy { identityKey(rawNodes[it]) }

        // Pass 1: exact identity match, nearest center (handles scrolling).
        for (i in rawNodes.indices) {
            val node = rawNodes[i]
            val key = identityKey(node)
            val candidates = prevByKey[key].orEmpty().filter { !taken[it] }
            if (candidates.isEmpty()) continue
            val unique = candidates.size == 1 && newByKey[key]?.size == 1
            val best = candidates.minByOrNull { centerDistance(prev[it].bounds, node.bounds) } ?: continue
            if (unique || centerDistance(prev[best].bounds, node.bounds) <= moveLimit) {
                taken[best] = true
                assigned[i] = node.copy(id = prev[best].id)
            }
        }

        // Pass 2: same mutable control at nearly the same position (typed text, toggled checkbox, counter).
        for (i in rawNodes.indices) {
            if (assigned[i] != null) continue
            val node = rawNodes[i]
            val best = prev.indices
                .filter { !taken[it] && isSameControl(prev[it], node) }
                .minByOrNull { centerDistance(prev[it].bounds, node.bounds) }
            if (best != null && centerDistance(prev[best].bounds, node.bounds) <= changeLimit) {
                taken[best] = true
                assigned[i] = node.copy(id = prev[best].id)
            }
        }

        val result = rawNodes.indices.map { i ->
            assigned[i] ?: rawNodes[i].copy(id = ++nextCounter)
        }
        return StagedAssignment(
            counter = nextCounter,
            lastPackageName = packageName,
            lastSessionKey = nextSessionKey,
            assigned = result,
        )
    }

    @Synchronized
    fun commit(staged: StagedAssignment) {
        counter = staged.counter
        lastPackageName = staged.lastPackageName
        lastSessionKey = staged.lastSessionKey
        previous = staged.assigned
    }

    @Synchronized
    fun reset() {
        counter = 0
        lastPackageName = ""
        lastSessionKey = ""
        previous = emptyList()
    }

    private fun identityKey(node: ClawAccessibilityService.SnapshotNode): String =
        "${node.className}|${node.text}|${node.desc}|${node.resourceId}"

    private fun isSameControl(
        a: ClawAccessibilityService.SnapshotNode,
        b: ClawAccessibilityService.SnapshotNode,
    ): Boolean {
        if (a.className != b.className) return false
        if (a.resourceId.isNotEmpty() && a.resourceId == b.resourceId) return true
        if (a.editable && b.editable) return true
        return a.displayName.isNotEmpty() && a.displayName == b.displayName
    }

    private fun centerDistance(a: Rect, b: Rect): Int =
        abs(rectCenterX(a) - rectCenterX(b)) + abs(rectCenterY(a) - rectCenterY(b))

    companion object {
        private const val RESET_COUNTER_THRESHOLD = 900
    }
}

internal data class DeliveredDumpBaseline(
    val packageName: String,
    val sessionKey: String,
    val nodes: List<ClawAccessibilityService.SnapshotNode>,
    val screenWidth: Int,
    val screenHeight: Int,
    val capturedAtMs: Long,
)

internal data class ChangedSnapshotNode(
    val before: ClawAccessibilityService.SnapshotNode,
    val after: ClawAccessibilityService.SnapshotNode,
    val textChanged: Boolean,
    val stateChanged: Boolean,
    val movedIndependently: Boolean,
) {
    fun toMap(): Map<String, Any?> = buildMap {
        put("node", after.toMap())
        if (textChanged) {
            if (before.text != after.text) put("prevText", before.text)
            if (before.desc != after.desc) put("prevDesc", before.desc)
        }
        if (stateChanged) {
            put("prevChecked", before.checked)
        }
        if (movedIndependently) {
            put("movedFrom", "[${rectCenterX(before.bounds)},${rectCenterY(before.bounds)}]")
        }
    }
}

internal data class UiScreenDiffResult(
    val mode: String, // "full" | "delta" | "unchanged"
    val added: List<ClawAccessibilityService.SnapshotNode>,
    val removed: List<ClawAccessibilityService.SnapshotNode>,
    val changed: List<ChangedSnapshotNode>,
    val unchangedCount: Int,
    val shiftX: Int = 0,
    val shiftY: Int = 0,
)

/**
 * Pure JVM-testable incremental UI screen diff engine. Compares stabilized
 * snapshots, subtracts dominant scroll shifts so scrolled-together items remain
 * unchanged, and falls back to full output on app/session change, expiry, or
 * high churn (> 60%).
 */
internal object UiScreenDiff {
    const val MODE_FULL = "full"
    const val MODE_DELTA = "delta"
    const val MODE_UNCHANGED = "unchanged"
    const val MAX_DIFF_BASE_AGE_MS = 60_000L
    const val FULL_CHURN_RATIO = 0.6

    fun compute(
        prev: DeliveredDumpBaseline?,
        curPackage: String,
        curSessionKey: String,
        curNodes: List<ClawAccessibilityService.SnapshotNode>,
        screenWidth: Int,
        screenHeight: Int,
        nowMs: Long,
        forceFull: Boolean = false,
    ): UiScreenDiffResult {
        if (forceFull ||
            prev == null ||
            prev.nodes.isEmpty() ||
            prev.packageName != curPackage ||
            prev.sessionKey != curSessionKey ||
            nowMs - prev.capturedAtMs > MAX_DIFF_BASE_AGE_MS
        ) {
            return UiScreenDiffResult(
                mode = MODE_FULL,
                added = curNodes,
                removed = prev?.nodes.orEmpty(),
                changed = emptyList(),
                unchangedCount = 0,
            )
        }

        val effSpan = maxOf(
            if (screenWidth > 0) screenWidth else 1080,
            if (screenHeight > 0) screenHeight else 2400,
        )
        val movedThreshold = max(24, effSpan * 3 / 100)
        val bucketSize = max(8, effSpan / 120)

        val beforeById = prev.nodes.associateBy { it.id }
        val afterById = curNodes.associateBy { it.id }

        val added = curNodes.filter { it.id !in beforeById }
        val removed = prev.nodes.filter { it.id !in afterById }

        val deltas = curNodes.mapNotNull { cur ->
            val old = beforeById[cur.id] ?: return@mapNotNull null
            (rectCenterX(cur.bounds) - rectCenterX(old.bounds)) to
                (rectCenterY(cur.bounds) - rectCenterY(old.bounds))
        }
        val (shiftX, shiftY) = computeDominantShift(deltas, movedThreshold, bucketSize)

        val changed = curNodes.mapNotNull { cur ->
            val old = beforeById[cur.id] ?: return@mapNotNull null
            val textChanged = old.text != cur.text || old.desc != cur.desc
            val stateChanged = old.checked != cur.checked ||
                old.focused != cur.focused ||
                old.enabled != cur.enabled ||
                old.selected != cur.selected
            val movedIndependently = movedIndependently(old.bounds, cur.bounds, shiftX, shiftY, movedThreshold)
            if (textChanged || stateChanged || movedIndependently) {
                ChangedSnapshotNode(old, cur, textChanged, stateChanged, movedIndependently)
            } else {
                null
            }
        }

        val unchangedCount = (curNodes.size - added.size - changed.size).coerceAtLeast(0)
        val churn = added.size + removed.size + changed.size
        val denom = maxOf(prev.nodes.size, curNodes.size, 1)
        if (churn > FULL_CHURN_RATIO * denom) {
            return UiScreenDiffResult(
                mode = MODE_FULL,
                added = curNodes,
                removed = removed,
                changed = emptyList(),
                unchangedCount = 0,
                shiftX = shiftX,
                shiftY = shiftY,
            )
        }

        val mode = if (added.isEmpty() && removed.isEmpty() && changed.isEmpty()) {
            MODE_UNCHANGED
        } else {
            MODE_DELTA
        }
        return UiScreenDiffResult(
            mode = mode,
            added = added,
            removed = removed,
            changed = changed,
            unchangedCount = unchangedCount,
            shiftX = shiftX,
            shiftY = shiftY,
        )
    }

    internal fun computeDominantShift(
        deltas: List<Pair<Int, Int>>,
        movedThreshold: Int,
        bucketSize: Int,
    ): Pair<Int, Int> {
        val moves = deltas.filter { (dx, dy) -> abs(dx) > movedThreshold || abs(dy) > movedThreshold }
        if (moves.size < 2) return 0 to 0
        val step = bucketSize.coerceAtLeast(1)
        val groups = moves.groupBy { (dx, dy) -> (dx / step) to (dy / step) }
        val top = groups.maxByOrNull { it.value.size }?.value ?: return 0 to 0
        if (top.size * 2 <= moves.size) return 0 to 0
        val medX = top.map { it.first }.sorted()[top.size / 2]
        val medY = top.map { it.second }.sorted()[top.size / 2]
        return medX to medY
    }

    private fun movedIndependently(
        oldBounds: Rect,
        newBounds: Rect,
        shiftX: Int,
        shiftY: Int,
        threshold: Int,
    ): Boolean {
        val oldX = rectCenterX(oldBounds)
        val oldY = rectCenterY(oldBounds)
        val newX = rectCenterX(newBounds)
        val newY = rectCenterY(newBounds)
        val stayedStill = abs(oldX - newX) <= threshold && abs(oldY - newY) <= threshold
        val movedWithScroll = abs(oldX + shiftX - newX) <= threshold && abs(oldY + shiftY - newY) <= threshold
        return !stayedStill && !movedWithScroll
    }
}

private fun rectCenterX(r: Rect): Int = (r.left + r.right) / 2
private fun rectCenterY(r: Rect): Int = (r.top + r.bottom) / 2
