package com.anka.clawbot

/**
 * Lightweight, immutable tree fingerprint captured before and after a UI action
 * without mutating `lastSnapshot` or `lastDeliveredDump` (so `stale_snapshot`
 * and incremental diffs remain strictly synchronized with what the model saw).
 */
internal data class UiLightTreeState(
    val packageName: String,
    val windowId: Int,
    val treeHash: Long,
    val meaningfulLabeledCount: Int,
    val visibleTexts: List<String>,
) {
    companion object {
        private const val FNV_OFFSET_BASIS = -3750763034362895579L // 0xcbf29ce484222325
        private const val FNV_PRIME = 1099511628211L

        fun fromSnapshot(
            packageName: String,
            windowId: Int,
            nodes: List<ClawAccessibilityService.SnapshotNode>,
        ): UiLightTreeState {
            var hash = FNV_OFFSET_BASIS
            hash = mixString(hash, packageName)
            hash = mixInt(hash, windowId)
            var labeledCount = 0
            val texts = ArrayList<String>(nodes.size.coerceAtMost(80))
            for (node in nodes) {
                hash = mixString(hash, node.className)
                hash = mixString(hash, node.text)
                hash = mixString(hash, node.desc)
                hash = mixInt(hash, node.bounds.left)
                hash = mixInt(hash, node.bounds.top)
                hash = mixInt(hash, node.bounds.right)
                hash = mixInt(hash, node.bounds.bottom)
                val flags = (if (node.clickable) 1 else 0) or
                    (if (node.editable) 2 else 0) or
                    (if (node.checked) 4 else 0) or
                    (if (node.selected) 8 else 0) or
                    (if (node.focused) 16 else 0) or
                    (if (node.enabled) 32 else 0)
                hash = mixInt(hash, flags)
                val label = node.displayName.trim()
                if (label.isNotEmpty()) {
                    labeledCount++
                    if (!node.editable && !node.showingHint && texts.size < 120) {
                        texts.add(label)
                    }
                }
            }
            return UiLightTreeState(
                packageName = packageName,
                windowId = windowId,
                treeHash = hash,
                meaningfulLabeledCount = labeledCount,
                visibleTexts = texts,
            )
        }

        private fun mixInt(seed: Long, value: Int): Long {
            var h = seed xor value.toLong()
            h *= FNV_PRIME
            return h
        }

        private fun mixString(seed: Long, text: String): Long {
            var h = mixInt(seed, text.length)
            for (ch in text) {
                h = (h xor ch.code.toLong()) * FNV_PRIME
            }
            return h
        }
    }
}

internal enum class UiEffect(val wireValue: String) {
    DONE("done"),
    PLACE_CHANGED("place_changed"),
    NO_EFFECT("no_effect"),
}

internal data class UiSettleOutcome(
    val after: UiLightTreeState?,
    val settled: Boolean,
    val waitedMs: Long,
    val eventsObserved: Long,
)

internal data class UiActionEffect(
    val effect: UiEffect,
    val treeBlind: Boolean,
    val limitNotice: String?,
    val waitedMs: Long,
    val settled: Boolean,
    val foregroundPackage: String,
) {
    fun toExtraFields(): Map<String, Any?> = buildMap {
        put("effect", effect.wireValue)
        put("treeBlind", treeBlind)
        put("waitedMs", waitedMs)
        put("settled", settled)
        if (foregroundPackage.isNotEmpty()) put("foregroundPackage", foregroundPackage)
        if (!limitNotice.isNullOrBlank()) put("limitNotice", limitNotice)
    }
}

/**
 * Adaptive post-action settlement loop replacing blind fixed sleeps.
 *
 * - Returns as soon as accessibility events stay quiet for [QUIET_MS] after a
 *   tree or package/window change.
 * - Fast-fails at [NO_EVENT_CAP_MS] when zero events and zero tree changes
 *   occurred (dead taps).
 * - Exits early at [BLIND_SETTLE_MS] on `treeBlind` self-drawn screens (< 2
 *   labeled nodes) rather than burning the full timeout.
 */
internal object UiActionSettlement {
    const val POLL_MS = 100L
    const val QUIET_MS = 250L
    const val DEFAULT_CAP_MS = 2_000L
    const val FAST_CAP_MS = 1_200L
    const val TYPE_ONLY_CAP_MS = 600L
    const val NO_EVENT_CAP_MS = 900L
    const val BLIND_SETTLE_MS = 450L
    private const val MIN_SLEEP_MS = 10L

    fun awaitSettled(
        before: UiLightTreeState?,
        eventCountBefore: Long,
        capMs: Long = DEFAULT_CAP_MS,
        noEventCapMs: Long = NO_EVENT_CAP_MS,
        nowMs: () -> Long = System::currentTimeMillis,
        sleepMs: (Long) -> Unit,
        readTree: () -> UiLightTreeState?,
        readEventCount: () -> Long,
        readLastEventAtMs: () -> Long,
    ): UiSettleOutcome {
        val safeCap = capMs.coerceAtLeast(MIN_SLEEP_MS)
        val safeNoEventCap = noEventCapMs.coerceIn(MIN_SLEEP_MS, safeCap)
        val start = nowMs()
        val deadline = start + safeCap
        var nextWait = POLL_MS

        while (true) {
            val remaining = (deadline - nowMs()).coerceAtLeast(0L)
            if (remaining > 0L) {
                sleepMs(minOf(nextWait, remaining))
            }
            val now = nowMs()
            val elapsed = (now - start).coerceAtLeast(0L)
            val cur = readTree()
            val eventsSince = (readEventCount() - eventCountBefore).coerceAtLeast(0L)
            val quietFor = (now - readLastEventAtMs()).coerceAtLeast(0L)
            val quiet = quietFor >= QUIET_MS

            val placeChanged = before != null && cur != null &&
                (before.packageName != cur.packageName || before.windowId != cur.windowId)
            val treeChanged = before != null && cur != null &&
                (before.treeHash != cur.treeHash || before.visibleTexts != cur.visibleTexts)

            if ((placeChanged || treeChanged) && quiet) {
                return UiSettleOutcome(cur, settled = true, waitedMs = elapsed, eventsObserved = eventsSince)
            }
            if (cur != null && cur.meaningfulLabeledCount < 2 &&
                !placeChanged && !treeChanged &&
                elapsed >= BLIND_SETTLE_MS && quiet
            ) {
                return UiSettleOutcome(cur, settled = true, waitedMs = elapsed, eventsObserved = eventsSince)
            }
            if (!placeChanged && !treeChanged && eventsSince == 0L && elapsed >= safeNoEventCap) {
                return UiSettleOutcome(cur, settled = true, waitedMs = elapsed, eventsObserved = 0L)
            }
            if (now >= deadline) {
                return UiSettleOutcome(cur, settled = quiet, waitedMs = elapsed, eventsObserved = eventsSince)
            }
            nextWait = if (quiet) {
                POLL_MS
            } else {
                minOf(POLL_MS, QUIET_MS - quietFor).coerceAtLeast(MIN_SLEEP_MS)
            }
        }
    }
}

internal object UiActionEffectAnalyzer {
    fun analyze(before: UiLightTreeState?, outcome: UiSettleOutcome): UiActionEffect {
        val after = outcome.after
        if (after == null) {
            return UiActionEffect(
                effect = UiEffect.NO_EFFECT,
                treeBlind = true,
                limitNotice = null,
                waitedMs = outcome.waitedMs,
                settled = outcome.settled,
                foregroundPackage = before?.packageName.orEmpty(),
            )
        }
        val blind = after.meaningfulLabeledCount < 2
        val effect = when {
            before == null -> UiEffect.DONE
            before.packageName != after.packageName || before.windowId != after.windowId -> UiEffect.PLACE_CHANGED
            before.treeHash == after.treeHash && before.visibleTexts == after.visibleTexts -> UiEffect.NO_EFFECT
            else -> UiEffect.DONE
        }
        val notice = LimitNoticeDetector.findNewNotice(
            beforeTexts = before?.visibleTexts.orEmpty(),
            afterTexts = after.visibleTexts,
        )
        return UiActionEffect(
            effect = effect,
            treeBlind = blind,
            limitNotice = notice,
            waitedMs = outcome.waitedMs,
            settled = outcome.settled,
            foregroundPackage = after.packageName,
        )
    }
}

/**
 * Detects newly appeared Chinese/English rate-limit or daily-quota notices
 * after an action so the agent stops retrying before tripping app anti-abuse.
 */
internal object LimitNoticeDetector {
    private val WORDS = listOf(
        "次数已用完", "次数用完", "机会已用完", "额度已用完",
        "已达上限", "已达到上限", "达到上限", "超过上限", "超出上限",
        "明天再来", "明日再来", "明天再试", "明日再试",
        "操作过于频繁", "操作太频繁", "操作频繁", "请求过于频繁", "访问过于频繁",
        "limitreached", "reachedthelimit", "reachedyourlimit",
        "reachedthedailylimit", "reachedyourdailylimit", "dailylimit",
        "tryagaintomorrow", "comebacktomorrow", "toomanyrequests", "doingthattoooften",
    )
    private val REACHED_REGEX = Regex("(已达|达到|超过|超出)[^，,。.!！?？]{0,6}上限")
    private const val MAX_CHARS = 120

    fun findNewNotice(beforeTexts: List<String>, afterTexts: List<String>): String? {
        if (afterTexts.isEmpty()) return null
        val earlier = beforeTexts.map(::compact).toSet()
        return afterTexts.firstOrNull { raw ->
            val c = compact(raw)
            c.isNotEmpty() &&
                c.length <= MAX_CHARS &&
                c !in earlier &&
                (WORDS.any { it in c } || REACHED_REGEX.containsMatchIn(c))
        }?.trim()
    }

    private fun compact(text: String): String =
        text.filterNot(Char::isWhitespace).lowercase()
}
