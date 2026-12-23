package com.anka.clawbot

import java.util.concurrent.atomic.AtomicBoolean

/**
 * Pure JVM-testable bounded main-list collector for `android_ui(action="collect")`.
 *
 * Reuses [FloatingLongCaptureLogic.TextPageAccumulator] with
 * `preserveRepeatedLines = true` so sticky chrome and confirmed adjacent-page
 * overlaps are stripped while legitimate repeated entries (e.g. identical order
 * prices or repeated messages) outside overlap remain intact.
 *
 * Callers must pass read-only [readPage] / [scrollDownAndSettle] callbacks so
 * intermediate pages never mutate `lastSnapshot` or `lastDeliveredDump`.
 */
internal object UiListCollector {
    const val DEFAULT_MAX_PAGES = 3
    const val MAX_PAGES_LIMIT = 6
    const val MAX_PAGE_CHARS = 4_000
    const val MAX_COLLECT_CHARS = 6_000
    const val MAX_CONSECUTIVE_STALLS = 2

    private val cancelLock = Any()
    private val activeCancellations = HashMap<String, AtomicBoolean>()
    private val earlyCancellations = LinkedHashSet<String>()
    private const val MAX_EARLY_CANCELLATIONS = 64

    fun registerCancellation(operationId: String): AtomicBoolean {
        val key = operationId.trim()
        if (key.isEmpty()) return AtomicBoolean(false)
        synchronized(cancelLock) {
            val wasEarly = earlyCancellations.remove(key)
            val flag = AtomicBoolean(wasEarly)
            activeCancellations[key] = flag
            return flag
        }
    }

    fun requestCancel(operationId: String): Boolean {
        val key = operationId.trim()
        if (key.isEmpty()) return false
        synchronized(cancelLock) {
            val flag = activeCancellations[key]
            if (flag != null) {
                flag.set(true)
                return true
            }
            earlyCancellations.remove(key)
            if (earlyCancellations.size >= MAX_EARLY_CANCELLATIONS) {
                val it = earlyCancellations.iterator()
                if (it.hasNext()) {
                    it.next()
                    it.remove()
                }
            }
            earlyCancellations.add(key)
            return false
        }
    }

    fun clearCancellation(operationId: String, flag: AtomicBoolean? = null) {
        val key = operationId.trim()
        if (key.isEmpty()) return
        synchronized(cancelLock) {
            if (flag != null) {
                if (activeCancellations[key] === flag) activeCancellations.remove(key)
            } else {
                activeCancellations.remove(key)
            }
        }
    }

    fun tryCommitIfNotCancelled(
        flag: AtomicBoolean,
        extraCancelled: () -> Boolean = { false },
        commitAction: () -> Unit,
    ): Boolean = synchronized(cancelLock) {
        if (flag.get() || extraCancelled()) {
            false
        } else {
            commitAction()
            true
        }
    }

    data class ForegroundState(
        val packageName: String,
        val blocked: Boolean = false,
        val error: String? = null,
    )

    data class PageReadResult(
        val ok: Boolean,
        val blocked: Boolean = false,
        val appChanged: Boolean = false,
        val packageName: String = "",
        val text: String = "",
        val limitNotice: String? = null,
        val untilMatched: Boolean = false,
        val paymentSheetCue: String? = null,
        val error: String? = null,
    )

    data class ScrollStepResult(
        val ok: Boolean,
        val blocked: Boolean = false,
        val appChanged: Boolean = false,
        val paymentSheetCue: String? = null,
        val effect: UiActionEffect? = null,
        val error: String? = null,
    )

    data class CollectOutcome(
        val ok: Boolean,
        val blocked: Boolean = false,
        val paymentSheetCue: String? = null,
        val packageName: String = "",
        val text: String = "",
        val pageCount: Int = 0,
        val pagesVisited: Int = 0,
        val charCount: Int = 0,
        val stopReason: String = "",
        val untilMatched: Boolean = false,
        val limitNotice: String? = null,
        val error: String? = null,
    )

    fun parseMaxPages(raw: Any?): Int? = when (raw) {
        null -> DEFAULT_MAX_PAGES
        is Int -> raw
        is Long -> raw.coerceIn(Int.MIN_VALUE.toLong(), Int.MAX_VALUE.toLong()).toInt()
        is Short, is Byte -> (raw as Number).toInt()
        else -> null
    }

    fun runWithCancellation(
        operationId: String,
        maxPages: Int = DEFAULT_MAX_PAGES,
        until: String? = null,
        maxChars: Int = MAX_COLLECT_CHARS,
        readForeground: (() -> ForegroundState)? = null,
        readPage: (targetPackage: String) -> PageReadResult,
        scrollDownAndSettle: (targetPackage: String) -> ScrollStepResult,
        extraCancelled: () -> Boolean = { false },
    ): CollectOutcome {
        val flag = registerCancellation(operationId)
        return try {
            collect(
                maxPages = maxPages,
                until = until,
                maxChars = maxChars,
                isCancelled = { flag.get() || extraCancelled() },
                readForeground = readForeground,
                readPage = readPage,
                scrollDownAndSettle = scrollDownAndSettle,
            )
        } finally {
            clearCancellation(operationId, flag)
        }
    }

    fun collect(
        maxPages: Int = DEFAULT_MAX_PAGES,
        until: String? = null,
        maxChars: Int = MAX_COLLECT_CHARS,
        isCancelled: () -> Boolean = { false },
        readForeground: (() -> ForegroundState)? = null,
        readPage: (targetPackage: String) -> PageReadResult,
        scrollDownAndSettle: (targetPackage: String) -> ScrollStepResult,
    ): CollectOutcome {
        val effectiveMaxPages = maxPages.coerceIn(1, MAX_PAGES_LIMIT)
        val untilTrimmed = until?.trim()?.takeIf { it.isNotEmpty() }
        val accumulator = FloatingLongCaptureLogic.TextPageAccumulator(
            maxChars = maxChars,
            preserveRepeatedLines = true,
        )

        if (isCancelled()) {
            return CollectOutcome(ok = false, stopReason = "cancelled", error = "Collection cancelled.")
        }

        val initialFg = readForeground?.invoke()
        if (initialFg?.blocked == true) {
            return CollectOutcome(
                ok = false,
                blocked = true,
                packageName = initialFg.packageName,
                stopReason = "sensitive_app",
                error = initialFg.error ?: "Sensitive app blocked.",
            )
        }
        if (readForeground != null && initialFg?.packageName.isNullOrBlank()) {
            return CollectOutcome(
                ok = false,
                stopReason = "unknown_app",
                error = "Cannot determine foreground app package.",
            )
        }

        val boundInitialPkg = initialFg?.packageName?.trim().orEmpty()
        val firstPage = readPage(boundInitialPkg)
        if (!firstPage.paymentSheetCue.isNullOrBlank()) {
            return CollectOutcome(
                ok = false,
                blocked = true,
                paymentSheetCue = firstPage.paymentSheetCue,
                packageName = firstPage.packageName,
                stopReason = "payment_sheet",
                error = firstPage.error
                    ?: "检测到支付/结算页面（${firstPage.paymentSheetCue}），已停止自动收集。请调用 action=\"request_takeover\" 交由用户处理。",
            )
        }
        if (firstPage.blocked) {
            return CollectOutcome(
                ok = false,
                blocked = true,
                packageName = firstPage.packageName,
                stopReason = "sensitive_app",
                error = firstPage.error ?: "Sensitive app blocked.",
            )
        }
        if (firstPage.appChanged) {
            return CollectOutcome(
                ok = false,
                packageName = firstPage.packageName,
                stopReason = "app_changed",
                error = firstPage.error ?: "Foreground app changed.",
            )
        }
        if (isCancelled()) {
            return CollectOutcome(
                ok = false,
                packageName = firstPage.packageName,
                stopReason = "cancelled",
                error = "Collection cancelled.",
            )
        }
        if (!firstPage.ok || firstPage.text.isBlank()) {
            return CollectOutcome(
                ok = false,
                packageName = firstPage.packageName,
                stopReason = "read_failed",
                error = firstPage.error ?: "No readable list text on screen.",
            )
        }

        val initialPkg = firstPage.packageName.trim()
        if (initialPkg.isBlank()) {
            return CollectOutcome(
                ok = false,
                stopReason = "unknown_app",
                error = "Cannot determine foreground app package.",
            )
        }
        if (boundInitialPkg.isNotEmpty() && initialPkg != boundInitialPkg) {
            return CollectOutcome(
                ok = false,
                packageName = initialPkg,
                stopReason = "app_changed",
                error = "Foreground app changed during initial read.",
            )
        }

        var pagesVisited = 1
        var prevLines = splitNonEmptyLines(firstPage.text)
        val initialLimit = firstPage.limitNotice?.takeIf { it.isNotBlank() }
            ?: LimitNoticeDetector.findNewNotice(emptyList(), prevLines)
        val firstOutcome = accumulator.appendPage(firstPage.text)
        var untilMatched = firstPage.untilMatched || matchesUntil(untilTrimmed, firstPage.text, accumulator)
        var limitNotice: String? = initialLimit
        var paymentSheetCue: String? = null
        var stopReason = when {
            !initialLimit.isNullOrBlank() -> "rate_limit"
            untilMatched -> "until_matched"
            firstOutcome.reachedLimit -> "char_limit"
            effectiveMaxPages <= 1 -> "max_pages"
            else -> ""
        }

        var stalls = 0
        while (stopReason.isEmpty() && pagesVisited < effectiveMaxPages) {
            if (isCancelled()) {
                stopReason = "cancelled"
                break
            }

            if (readForeground != null) {
                val fg = readForeground()
                if (fg.blocked) {
                    stopReason = "sensitive_app"
                    break
                }
                if (initialPkg.isEmpty() || fg.packageName.isEmpty() || fg.packageName != initialPkg) {
                    stopReason = "app_changed"
                    break
                }
            }

            val scroll = scrollDownAndSettle(initialPkg)
            if (!scroll.paymentSheetCue.isNullOrBlank()) {
                paymentSheetCue = scroll.paymentSheetCue
                stopReason = "payment_sheet"
                break
            }
            if (scroll.blocked) {
                stopReason = "sensitive_app"
                break
            }
            if (scroll.appChanged) {
                stopReason = "app_changed"
                break
            }
            if (!scroll.ok) {
                stopReason = "scroll_failed"
                break
            }

            // Validate foreground package strictly BEFORE consuming effect.limitNotice.
            val effect = scroll.effect
            val effectPkg = effect?.foregroundPackage.orEmpty()
            if (initialPkg.isNotEmpty() && effectPkg.isNotEmpty() && effectPkg != initialPkg) {
                stopReason = "app_changed"
                break
            }
            if (!effect?.limitNotice.isNullOrBlank()) {
                limitNotice = effect?.limitNotice
                stopReason = "rate_limit"
                break
            }

            if (isCancelled()) {
                stopReason = "cancelled"
                break
            }

            if (readForeground != null) {
                val fgAfter = readForeground()
                if (fgAfter.blocked) {
                    stopReason = "sensitive_app"
                    break
                }
                if (initialPkg.isEmpty() || fgAfter.packageName.isEmpty() || fgAfter.packageName != initialPkg) {
                    stopReason = "app_changed"
                    break
                }
            }

            val nextPage = readPage(initialPkg)
            if (isCancelled()) {
                stopReason = "cancelled"
                break
            }
            if (!nextPage.paymentSheetCue.isNullOrBlank()) {
                paymentSheetCue = nextPage.paymentSheetCue
                stopReason = "payment_sheet"
                break
            }
            if (nextPage.blocked) {
                stopReason = "sensitive_app"
                break
            }
            if (nextPage.appChanged ||
                (initialPkg.isNotEmpty() && nextPage.packageName.isNotEmpty() && nextPage.packageName != initialPkg)
            ) {
                stopReason = "app_changed"
                break
            }
            if (!nextPage.ok || nextPage.text.isBlank()) {
                stopReason = "read_failed"
                break
            }

            val curLines = splitNonEmptyLines(nextPage.text)
            val newNotice = nextPage.limitNotice?.takeIf { it.isNotBlank() }
                ?: LimitNoticeDetector.findNewNotice(prevLines, curLines)
            if (!newNotice.isNullOrBlank()) {
                limitNotice = newNotice
                stopReason = "rate_limit"
                break
            }

            pagesVisited++
            val appended = accumulator.appendPage(nextPage.text)
            prevLines = curLines

            if (nextPage.untilMatched || matchesUntil(untilTrimmed, nextPage.text, accumulator)) {
                untilMatched = true
                stopReason = "until_matched"
                break
            }
            if (appended.reachedLimit) {
                stopReason = "char_limit"
                break
            }
            if (appended.addedLines == 0) {
                stalls++
                if (effect?.effect == UiEffect.NO_EFFECT || stalls >= MAX_CONSECUTIVE_STALLS) {
                    stopReason = "end_of_list"
                    break
                }
            } else {
                stalls = 0
            }
        }

        if (stopReason.isEmpty()) {
            stopReason = "max_pages"
        }

        return CollectOutcome(
            ok = true,
            paymentSheetCue = paymentSheetCue,
            packageName = initialPkg,
            text = accumulator.buildText(),
            pageCount = accumulator.pageCount.coerceAtLeast(1),
            pagesVisited = pagesVisited,
            charCount = accumulator.totalChars,
            stopReason = stopReason,
            untilMatched = untilMatched,
            limitNotice = limitNotice,
        )
    }

    fun shouldRefreshFinalDump(stopReason: String, isCancelled: Boolean): Boolean =
        !isCancelled &&
            stopReason != "cancelled" &&
            stopReason != "sensitive_app" &&
            stopReason != "payment_sheet" &&
            stopReason != "app_changed" &&
            stopReason != "unknown_app"

    private fun matchesUntil(
        untilTrimmed: String?,
        pageText: String,
        accumulator: FloatingLongCaptureLogic.TextPageAccumulator,
    ): Boolean {
        if (untilTrimmed == null) return false
        return pageText.contains(untilTrimmed, ignoreCase = true) ||
            accumulator.buildText().contains(untilTrimmed, ignoreCase = true)
    }

    private fun splitNonEmptyLines(raw: String): List<String> =
        raw.lineSequence()
            .map { it.trim() }
            .filter { it.isNotEmpty() }
            .toList()
}
