package com.anka.clawbot

import java.util.concurrent.atomic.AtomicReference

/**
 * Android orchestration glue for `android_ui(action="collect")`.
 *
 * Enforces:
 * - Single-root foreground, sensitive-app, and payment-sheet checks directly
 *   on captured content (cross-package fallback disabled).
 * - Atomic staged final baseline commit guarded by the shared cancellation lock.
 * - Read-only intermediate reads so `lastDeliveredDump` updates at most once.
 * - Local exception isolation on the final refresh so collected text survives.
 */
internal object AccessibilityCollectRunner {
    internal data class PreScrollCapture(
        val state: UiLightTreeState,
        val paymentSheetCue: String?,
        val windowBounds: android.graphics.Rect,
    )

    /**
     * Captures a read-only tree fingerprint, optional payment-sheet cue, and
     * target window bounds from the same resolved roots without mutating state.
     */
    internal fun captureLightTreeAndPayment(
        service: ClawAccessibilityService,
        delegate: AccessibilityActionDelegate,
        expectedPackage: String? = null,
        allowCrossPackageFallback: Boolean = true,
        checkPayment: Boolean = true,
    ): PreScrollCapture? {
        val roots = service.resolveTargetApplicationRoots(excludePackage = "")
        if (roots.isEmpty()) return null
        val metrics = service.resources.displayMetrics
        val screenRect = android.graphics.Rect(0, 0, metrics.widthPixels, metrics.heightPixels)
        val collected = ArrayList<ClawAccessibilityService.SnapshotNode>(64)
        return try {
            if (roots.any { FloatingAssistLogic.isSensitivePackage(it.packageName?.toString().orEmpty()) }) {
                return null
            }
            val primaryPkg = roots.first().packageName?.toString().orEmpty()
                .ifBlank { if (allowCrossPackageFallback) service.lastKnownPackageName() else "" }
            if (!expectedPackage.isNullOrBlank() && primaryPkg != expectedPackage) return null
            if (!allowCrossPackageFallback && primaryPkg.isBlank()) return null
            val samePkgRoots = roots.filter {
                val p = it.packageName?.toString().orEmpty()
                primaryPkg.isEmpty() || p == primaryPkg
            }
            val primaryWinId = roots.first().windowId
            val rawWin = android.graphics.Rect()
            samePkgRoots.firstOrNull()?.getBoundsInScreen(rawWin)
            val intersected = intersectRectFields(rawWin, screenRect) ?: android.graphics.Rect()
            delegate.collectFromRoots(roots, primaryPkg, collected, screenRect, allowCrossPackageFallback)
            val cue = if (checkPayment) {
                val (treeCue, scanTruncated) = AccessibilityTreeCollector.detectPaymentSheetWithStatus(
                    roots = samePkgRoots,
                    screenRect = screenRect,
                    screenHeight = metrics.heightPixels,
                )
                treeCue ?: if (!allowCrossPackageFallback && scanTruncated) "incomplete safety scan" else null
            } else {
                null
            }
            PreScrollCapture(
                state = UiLightTreeState.fromSnapshot(primaryPkg, primaryWinId, collected),
                paymentSheetCue = cue,
                windowBounds = intersected,
            )
        } finally {
            delegate.recycleAll(roots)
        }
    }

    internal fun intersectRectFields(
        target: android.graphics.Rect,
        screen: android.graphics.Rect,
    ): android.graphics.Rect? {
        if (screen.right <= screen.left || screen.bottom <= screen.top) return null
        if (target.right <= target.left || target.bottom <= target.top) return null
        val l = maxOf(target.left, screen.left)
        val t = maxOf(target.top, screen.top)
        val r = minOf(target.right, screen.right)
        val b = minOf(target.bottom, screen.bottom)
        if (r <= l || b <= t) return null
        return android.graphics.Rect().apply {
            left = l
            top = t
            right = r
            bottom = b
        }
    }

    internal fun computeSafeWindowSwipe(
        left: Int,
        top: Int,
        right: Int,
        bottom: Int,
    ): FloatingLongCaptureLogic.SwipeCoords? {
        val w = right - left
        val h = bottom - top
        if (w < 100 || h < 200) return null
        val inset = (h.toFloat() * 0.22f).coerceAtLeast(24f)
        val startY = bottom.toFloat() - inset
        val endY = top.toFloat() + inset
        if (startY <= endY) return null
        val x = (left + right) * 0.5f
        return FloatingLongCaptureLogic.SwipeCoords(x, startY, x, endY)
    }

    internal fun computeSafeWindowSwipe(bounds: android.graphics.Rect): FloatingLongCaptureLogic.SwipeCoords? =
        computeSafeWindowSwipe(bounds.left, bounds.top, bounds.right, bounds.bottom)

    fun run(
        service: ClawAccessibilityService,
        delegate: AccessibilityActionDelegate,
        params: Map<String, Any?>,
    ): Map<String, Any?> {
        delegate.blockedSensitiveResult()?.let { return it }
        val maxPages = UiListCollector.parseMaxPages(params["max_pages"])
            ?: return mapOf("ok" to false, "error" to "Parameter 'max_pages' must be an integer.")
        val until = params["until"]?.toString()
        val sessionKey = params["session_id"]?.toString().orEmpty()
        val operationId = params["operation_id"]?.toString()?.trim().orEmpty()

        fun readForeground(): UiListCollector.ForegroundState {
            val (pkg, blocked) = service.inspectForegroundPackageForCapture(excludePackage = "")
            return if (blocked) {
                UiListCollector.ForegroundState(
                    packageName = pkg,
                    blocked = true,
                    error = "为保护隐私，支付与银行类应用不支持无障碍自动化操作。",
                )
            } else {
                UiListCollector.ForegroundState(packageName = pkg)
            }
        }

        val cancelFlag = UiListCollector.registerCancellation(operationId)
        fun isCancelledNow(): Boolean = cancelFlag.get() || Thread.currentThread().isInterrupted

        return try {
            val outcome = UiListCollector.collect(
                maxPages = maxPages,
                until = until,
                isCancelled = ::isCancelledNow,
                readForeground = ::readForeground,
                readPage = { targetPkg ->
                    val fg = readForeground()
                    when {
                        fg.blocked -> UiListCollector.PageReadResult(
                            ok = false,
                            blocked = true,
                            packageName = fg.packageName,
                            error = fg.error,
                        )
                        targetPkg.isNotEmpty() && (fg.packageName.isEmpty() || fg.packageName != targetPkg) ->
                            UiListCollector.PageReadResult(
                                ok = false,
                                appChanged = true,
                                packageName = fg.packageName,
                                error = "Foreground app changed.",
                            )
                        else -> {
                            val expected = targetPkg.ifEmpty { fg.packageName }
                            val read = service.captureVisibleScreenText(
                                excludePackage = "",
                                maxChars = UiListCollector.MAX_PAGE_CHARS,
                                includeOffscreen = false,
                                dedupeLines = false,
                                expectedPackage = expected.ifEmpty { null },
                                allowCrossPackageFallback = false,
                                untilText = until,
                                checkPaymentSheet = true,
                            )
                            UiListCollector.PageReadResult(
                                ok = read["ok"] == true,
                                blocked = read["blocked"] == true,
                                appChanged = read["appChanged"] == true,
                                packageName = read["packageName"]?.toString().orEmpty(),
                                text = read["text"]?.toString().orEmpty(),
                                limitNotice = read["limitNotice"]?.toString(),
                                untilMatched = read["untilMatched"] == true,
                                paymentSheetCue = read["paymentSheetCue"]?.toString(),
                                error = read["error"]?.toString(),
                            )
                        }
                    }
                },
                scrollDownAndSettle = { targetPkg ->
                    val fgBefore = readForeground()
                    if (fgBefore.blocked) {
                        UiListCollector.ScrollStepResult(ok = false, blocked = true, error = fgBefore.error)
                    } else if (targetPkg.isEmpty() || fgBefore.packageName != targetPkg) {
                        UiListCollector.ScrollStepResult(ok = false, appChanged = true, error = "Foreground app changed.")
                    } else {
                        val preCapture = captureLightTreeAndPayment(
                            service,
                            delegate,
                            expectedPackage = targetPkg,
                            allowCrossPackageFallback = false,
                        )
                        val beforeState = preCapture?.state
                        val beforePaymentCue = preCapture?.paymentSheetCue
                        val swipe = preCapture?.let { computeSafeWindowSwipe(it.windowBounds) }
                        when {
                            beforePaymentCue != null -> UiListCollector.ScrollStepResult(
                                ok = false,
                                blocked = true,
                                paymentSheetCue = beforePaymentCue,
                            )
                            beforeState == null || beforeState.packageName != targetPkg -> {
                                val fgCheck = readForeground()
                                if (fgCheck.blocked) {
                                    UiListCollector.ScrollStepResult(ok = false, blocked = true, error = fgCheck.error)
                                } else {
                                    UiListCollector.ScrollStepResult(ok = false, appChanged = true, error = "Foreground app changed.")
                                }
                            }
                            beforeState.meaningfulLabeledCount <= 0 -> UiListCollector.ScrollStepResult(
                                ok = false,
                                error = "No visible target content available for scrolling.",
                            )
                            swipe == null -> UiListCollector.ScrollStepResult(
                                ok = false,
                                error = "Target window bounds unavailable or too small for safe scrolling.",
                            )
                            isCancelledNow() -> UiListCollector.ScrollStepResult(ok = false, error = "Collection cancelled.")
                            else -> {
                                val eventsBefore = service.currentUiEventCount()
                                val ok = service.dispatchSwipeGesture(swipe.startX, swipe.startY, swipe.endX, swipe.endY, 320L)
                                if (!ok) {
                                    UiListCollector.ScrollStepResult(ok = false, error = "Scroll gesture failed.")
                                } else {
                                    val abort = AtomicReference<String?>(null)
                                    val abortCue = AtomicReference<String?>(null)
                                    val settle = UiActionSettlement.awaitSettled(
                                        before = beforeState,
                                        eventCountBefore = eventsBefore,
                                        capMs = UiActionSettlement.FAST_CAP_MS,
                                        sleepMs = { ms -> service.sleepQuietly(ms) },
                                        readTree = {
                                            val fg = readForeground()
                                            when {
                                                fg.blocked -> {
                                                    abort.set("sensitive_app")
                                                    null
                                                }
                                                fg.packageName.isEmpty() || fg.packageName != targetPkg -> {
                                                    abort.set("app_changed")
                                                    null
                                                }
                                                else -> {
                                                    val next = captureLightTreeAndPayment(
                                                        service,
                                                        delegate,
                                                        expectedPackage = targetPkg,
                                                        allowCrossPackageFallback = false,
                                                    )
                                                    if (next?.paymentSheetCue != null) {
                                                        abort.set("payment_sheet")
                                                        abortCue.set(next.paymentSheetCue)
                                                        null
                                                    } else {
                                                        next?.state
                                                    }
                                                }
                                            }
                                        },
                                        readEventCount = { service.currentUiEventCount() },
                                        readLastEventAtMs = { service.lastUiEventTimestampMs() },
                                    )
                                    when (abort.get()) {
                                        "payment_sheet" -> UiListCollector.ScrollStepResult(
                                            ok = false,
                                            blocked = true,
                                            paymentSheetCue = abortCue.get(),
                                        )
                                        "sensitive_app" -> UiListCollector.ScrollStepResult(ok = false, blocked = true)
                                        "app_changed" -> UiListCollector.ScrollStepResult(ok = false, appChanged = true)
                                        else -> UiListCollector.ScrollStepResult(
                                            ok = true,
                                            effect = UiActionEffectAnalyzer.analyze(beforeState, settle),
                                        )
                                    }
                                }
                            }
                        }
                    }
                },
            )

            if (!outcome.ok) {
                return if (!outcome.paymentSheetCue.isNullOrBlank()) {
                    mapOf(
                        "ok" to false,
                        "blocked" to true,
                        "suggestTakeover" to true,
                        "paymentSheetDetected" to true,
                        "paymentSheetCue" to outcome.paymentSheetCue,
                        "packageName" to outcome.packageName,
                        "stopReason" to outcome.stopReason,
                        "error" to (outcome.error ?: "检测到支付/结算页面，已停止自动收集。"),
                    )
                } else if (outcome.blocked) {
                    delegate.blockedSensitiveResult() ?: mapOf(
                        "ok" to false,
                        "blocked" to true,
                        "suggestTakeover" to true,
                        "packageName" to outcome.packageName,
                        "error" to (outcome.error ?: "Sensitive app blocked."),
                    )
                } else {
                    mapOf(
                        "ok" to false,
                        "packageName" to outcome.packageName,
                        "stopReason" to outcome.stopReason,
                        "error" to (outcome.error ?: "Failed to collect list text."),
                    )
                }
            }

            val screenDump: Map<String, Any?>? = if (
                UiListCollector.shouldRefreshFinalDump(outcome.stopReason, isCancelledNow())
            ) {
                try {
                    val fgFinal = readForeground()
                    when {
                        isCancelledNow() -> null
                        fgFinal.blocked -> mapOf(
                            "ok" to false,
                            "blocked" to true,
                            "suggestTakeover" to true,
                            "packageName" to fgFinal.packageName,
                            "error" to (fgFinal.error ?: "Sensitive app blocked."),
                        )
                        fgFinal.packageName.isBlank() || fgFinal.packageName != outcome.packageName -> mapOf(
                            "ok" to false,
                            "packageName" to fgFinal.packageName,
                            "error" to "Foreground app changed before final screen refresh.",
                        )
                        else -> delegate.dumpUiTree(
                            mapOf("session_id" to sessionKey),
                            expectedPackage = outcome.packageName,
                            allowCrossPackageFallback = false,
                            abortOnPaymentSheet = true,
                            commitIfAllowed = { commitFn ->
                                UiListCollector.tryCommitIfNotCancelled(
                                    cancelFlag,
                                    extraCancelled = { Thread.currentThread().isInterrupted },
                                    commitAction = commitFn,
                                )
                            },
                        )
                    }
                } catch (e: Exception) {
                    mapOf("ok" to false, "error" to (e.message ?: "Final screen refresh failed."))
                }
            } else {
                null
            }

            buildMap {
                put("ok", true)
                put("packageName", outcome.packageName)
                put("text", outcome.text)
                put("pageCount", outcome.pageCount)
                put("pagesVisited", outcome.pagesVisited)
                put("charCount", outcome.charCount)
                put("stopReason", outcome.stopReason)
                if (outcome.untilMatched) put("untilMatched", true)
                if (!outcome.limitNotice.isNullOrBlank()) put("limitNotice", outcome.limitNotice)
                val finalPayCue = outcome.paymentSheetCue ?: screenDump?.get("paymentSheetCue")?.toString()
                if (!finalPayCue.isNullOrBlank() || screenDump?.get("paymentSheetDetected") == true) {
                    put("blocked", true)
                    put("suggestTakeover", true)
                    put("paymentSheetDetected", true)
                    if (!finalPayCue.isNullOrBlank()) put("paymentSheetCue", finalPayCue)
                }
                if (screenDump != null) put("screenDump", screenDump)
            }
        } finally {
            UiListCollector.clearCancellation(operationId, cancelFlag)
        }
    }
}
