package com.anka.clawbot

import android.accessibilityservice.AccessibilityService
import android.graphics.Rect
import android.os.Build
import android.os.Bundle
import android.view.accessibility.AccessibilityNodeInfo

/**
 * Executes on-demand `android_ui` actions for [ClawAccessibilityService],
 * integrating:
 * 1. [IrreversibleActionGuard] pre-execution hard gate for pay/order/send/delete/submit.
 * 2. [UiSnapshotRefStabilizer] + [UiScreenDiff] for stable `node_id`s and compact deltas.
 * 3. [UiActionSettlement] + [UiActionEffectAnalyzer] + [LimitNoticeDetector].
 * 4. [PhoneTakeoverCoordinator] + [PhoneTakeoverNotifier] human-in-the-loop pause/resume.
 */
internal class AccessibilityActionDelegate(
    private val service: ClawAccessibilityService,
) {
    @Volatile
    private var lastSnapshot: List<ClawAccessibilityService.SnapshotNode> = emptyList()

    @Volatile
    private var lastSnapshotMeta: SnapshotMeta? = null

    @Volatile
    private var lastSnapshotSessionKey: String? = null

    @Volatile
    private var lastDeliveredDump: DeliveredDumpBaseline? = null

    private val refStabilizer = UiSnapshotRefStabilizer()

    fun reset() {
        lastSnapshot = emptyList()
        lastSnapshotMeta = null
        lastSnapshotSessionKey = null
        lastDeliveredDump = null
        refStabilizer.reset()
    }

    fun executeAction(action: String, params: Map<String, Any?>): Map<String, Any?> {
        return try {
            when (action) {
                "status" -> mapOf(
                    "ok" to true,
                    "enabled" to true,
                    "packageName" to service.currentPackageName(),
                )
                "dump" -> dumpUiTree(params)
                "click" -> performClick(params, longClick = false)
                "long_click" -> performClick(params, longClick = true)
                "type" -> performType(params)
                "scroll" -> performScroll(params)
                "swipe" -> performSwipe(params)
                "collect" -> AccessibilityCollectRunner.run(service, this, params)
                "collect_cancel" -> {
                    val opId = params["operationId"]?.toString().orEmpty()
                    mapOf("ok" to true, "cancelled" to UiListCollector.requestCancel(opId))
                }
                "invalidate_dump" -> {
                    val sid = params["session_id"]?.toString().orEmpty()
                    if (sid.isEmpty() || lastDeliveredDump?.sessionKey == sid) {
                        lastDeliveredDump = null
                    }
                    mapOf("ok" to true)
                }
                "wait" -> performWait(params)
                "global" -> performGlobal(params)
                "overlay_status" -> service.handleOverlayStatus(params)
                "takeover_wait" -> performTakeoverWait(params)
                "capture_text" -> service.captureVisibleScreenText(
                    excludePackage = params["excludePackage"]?.toString() ?: service.packageName,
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

    internal fun blockedSensitiveResult(): Map<String, Any?>? {
        val (pkg, blocked) = service.inspectForegroundPackageForCapture(excludePackage = "")
        if (!blocked) return null
        return mapOf(
            "ok" to false,
            "blocked" to true,
            "suggestTakeover" to true,
            "packageName" to pkg,
            "error" to "为保护隐私，支付与银行类应用不支持无障碍自动化操作。可调用 action=\"request_takeover\" 交由用户手动完成。",
        )
    }

    private fun captureCurrentSnapshot(
        sessionKey: String = "",
        expectedPackage: String? = null,
        allowCrossPackageFallback: Boolean = true,
        shouldCommit: () -> Boolean = { true },
    ): Triple<String, List<ClawAccessibilityService.SnapshotNode>, Pair<Int, Int>>? {
        val roots = service.resolveTargetApplicationRoots(excludePackage = "")
        if (roots.isEmpty()) return null
        val metrics = service.resources.displayMetrics
        val screenRect = Rect(0, 0, metrics.widthPixels, metrics.heightPixels)
        val collected = mutableListOf<ClawAccessibilityService.SnapshotNode>()
        try {
            val primaryPkg = roots.first().packageName?.toString().orEmpty()
                .ifBlank { if (allowCrossPackageFallback) service.lastKnownPackageName() else "" }
            if (roots.any { FloatingAssistLogic.isSensitivePackage(it.packageName?.toString().orEmpty()) }) {
                return null
            }
            if (!expectedPackage.isNullOrBlank() && primaryPkg != expectedPackage) {
                return null
            }
            if (!allowCrossPackageFallback && primaryPkg.isBlank()) {
                return null
            }
            if (!shouldCommit()) return null
            if (primaryPkg.isNotBlank()) service.updateLastPackageName(primaryPkg)
            collectFromRoots(roots, primaryPkg, collected, screenRect, allowCrossPackageFallback)
            if (!shouldCommit()) return null
            val stabilized = refStabilizer.assign(
                packageName = primaryPkg,
                rawNodes = collected,
                screenWidth = metrics.widthPixels,
                screenHeight = metrics.heightPixels,
                sessionKey = sessionKey,
            )
            val primaryWinId = roots.first().windowId
            if (!shouldCommit()) return null
            lastSnapshot = stabilized
            lastSnapshotSessionKey = sessionKey
            lastSnapshotMeta = SnapshotMeta(
                packageName = primaryPkg,
                windowId = primaryWinId,
                generation = service.currentWindowGeneration(primaryWinId),
                capturedAtMs = System.currentTimeMillis(),
            )
            return Triple(primaryPkg, stabilized, metrics.widthPixels to metrics.heightPixels)
        } finally {
            recycleAll(roots)
        }
    }

    internal fun captureLightTreeState(
        expectedPackage: String? = null,
        allowCrossPackageFallback: Boolean = true,
    ): UiLightTreeState? =
        AccessibilityCollectRunner.captureLightTreeAndPayment(
            service, this, expectedPackage, allowCrossPackageFallback, checkPayment = false,
        )?.state

    private fun captureCurrentNodesReadOnly(): List<ClawAccessibilityService.SnapshotNode> {
        val roots = service.resolveTargetApplicationRoots(excludePackage = "")
        if (roots.isEmpty()) return emptyList()
        val metrics = service.resources.displayMetrics
        val screenRect = Rect(0, 0, metrics.widthPixels, metrics.heightPixels)
        val collected = ArrayList<ClawAccessibilityService.SnapshotNode>(64)
        try {
            val primaryPkg = roots.first().packageName?.toString().orEmpty()
                .ifBlank { service.lastKnownPackageName() }
            collectFromRoots(roots, primaryPkg, collected, screenRect)
            return collected
        } finally {
            recycleAll(roots)
        }
    }

    private fun snapshotFromLiveNode(node: AccessibilityNodeInfo): ClawAccessibilityService.SnapshotNode {
        val bounds = Rect()
        node.getBoundsInScreen(bounds)
        val simpleClass = (node.className?.toString() ?: "View").substringAfterLast('.')
        val showingHint = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && node.isShowingHintText
        val hintText = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            node.hintText?.toString()?.trim()?.take(80).orEmpty()
        } else {
            ""
        }
        return ClawAccessibilityService.SnapshotNode(
            id = 0,
            className = simpleClass,
            text = (node.text?.toString() ?: "").trim().take(120),
            desc = (node.contentDescription?.toString() ?: "").trim().take(120),
            bounds = bounds,
            clickable = node.isClickable,
            editable = node.isEditable,
            scrollable = node.isScrollable,
            checked = node.isChecked,
            resourceId = node.viewIdResourceName?.trim()?.take(80).orEmpty(),
            focused = node.isFocused,
            enabled = node.isEnabled,
            selected = node.isSelected,
            showingHint = showingHint,
            hintText = hintText,
        )
    }

    internal fun collectFromRoots(
        roots: List<AccessibilityNodeInfo>,
        primaryPkg: String,
        out: MutableList<ClawAccessibilityService.SnapshotNode>,
        screenRect: Rect,
        allowCrossPackageFallback: Boolean = true,
    ) {
        val samePkgRoots = roots.filter {
            val p = it.packageName?.toString().orEmpty()
            primaryPkg.isEmpty() || p == primaryPkg
        }
        for (root in samePkgRoots) {
            if (out.size >= ClawAccessibilityService.MAX_SNAPSHOT_NODES) break
            AccessibilityTreeCollector.collectNodes(root, out, screenRect, depth = 0)
        }
        if (allowCrossPackageFallback && out.isEmpty()) {
            for (root in roots) {
                if (root in samePkgRoots) continue
                if (out.size >= ClawAccessibilityService.MAX_SNAPSHOT_NODES) break
                AccessibilityTreeCollector.collectNodes(root, out, screenRect, depth = 0)
            }
        }
    }

    internal fun dumpUiTree(
        params: Map<String, Any?>,
        expectedPackage: String? = null,
        allowCrossPackageFallback: Boolean = true,
        abortOnPaymentSheet: Boolean = false,
        commitIfAllowed: (() -> Unit) -> Boolean = { fn -> fn(); true },
    ): Map<String, Any?> {
        blockedSensitiveResult()?.let { return it }
        val sessionKey = params["session_id"]?.toString().orEmpty()
        val forceFull = (params["full"] as? Boolean) == true
        val roots = service.resolveTargetApplicationRoots(excludePackage = "")
        if (roots.isEmpty()) {
            return mapOf("ok" to false, "error" to "No active window available.")
        }
        val metrics = service.resources.displayMetrics
        val screenRect = Rect(0, 0, metrics.widthPixels, metrics.heightPixels)
        val collected = mutableListOf<ClawAccessibilityService.SnapshotNode>()
        val primaryPkg: String
        val primaryWinId: Int
        val winGen: Long
        val shouldAbortPayment = abortOnPaymentSheet || (params["abort_on_payment_sheet"] as? Boolean) == true
        val effectiveAllowCrossPkg = allowCrossPackageFallback && !shouldAbortPayment
        val paymentCue: String?
        try {
            if (roots.any { FloatingAssistLogic.isSensitivePackage(it.packageName?.toString().orEmpty()) }) {
                return blockedSensitiveResult() ?: mapOf("ok" to false, "blocked" to true, "error" to "Sensitive app blocked.")
            }
            primaryPkg = roots.first().packageName?.toString().orEmpty()
                .ifBlank { if (effectiveAllowCrossPkg) service.lastKnownPackageName() else "" }
            if ((!expectedPackage.isNullOrBlank() && primaryPkg != expectedPackage) ||
                (!effectiveAllowCrossPkg && primaryPkg.isBlank())
            ) {
                return mapOf("ok" to false, "error" to "Foreground app changed before final screen refresh.")
            }
            primaryWinId = roots.first().windowId
            winGen = service.currentWindowGeneration(primaryWinId)
            collectFromRoots(roots, primaryPkg, collected, screenRect, effectiveAllowCrossPkg)
            val samePkgRoots = roots.filter { primaryPkg.isEmpty() || it.packageName?.toString().orEmpty() == primaryPkg }
            val (treeCue, scanTruncated) = AccessibilityTreeCollector.detectPaymentSheetWithStatus(
                roots = samePkgRoots,
                screenRect = screenRect,
                screenHeight = metrics.heightPixels,
            )
            paymentCue = treeCue
                ?: IrreversibleActionGuard.detectPaymentSheet(collected, metrics.heightPixels)
                ?: if (shouldAbortPayment && scanTruncated) "incomplete safety scan" else null
        } finally {
            recycleAll(roots)
        }
        if (shouldAbortPayment && paymentCue != null) {
            return mapOf(
                "ok" to false,
                "blocked" to true,
                "suggestTakeover" to true,
                "paymentSheetDetected" to true,
                "paymentSheetCue" to paymentCue,
                "packageName" to primaryPkg,
                "error" to "检测到支付/结算页面（$paymentCue），已停止自动收集。请调用 action=\"request_takeover\" 交由用户处理。",
            )
        }
        val staged = refStabilizer.stage(primaryPkg, collected, metrics.widthPixels, metrics.heightPixels, sessionKey)
        val snapshot = staged.assigned
        val dims = metrics.widthPixels to metrics.heightPixels
        val now = System.currentTimeMillis()
        val diff = UiScreenDiff.compute(
            prev = lastDeliveredDump,
            curPackage = primaryPkg,
            curSessionKey = sessionKey,
            curNodes = snapshot,
            screenWidth = dims.first,
            screenHeight = dims.second,
            nowMs = now,
            forceFull = forceFull,
        )
        val committed = commitIfAllowed {
            if (primaryPkg.isNotBlank()) service.updateLastPackageName(primaryPkg)
            refStabilizer.commit(staged)
            lastSnapshot = snapshot
            lastSnapshotSessionKey = sessionKey
            lastSnapshotMeta = SnapshotMeta(primaryPkg, primaryWinId, winGen, now)
            lastDeliveredDump = DeliveredDumpBaseline(primaryPkg, sessionKey, snapshot, dims.first, dims.second, now)
        }
        if (!committed) return mapOf("ok" to false, "error" to "Cancelled before committing screen baseline.")
        return buildMap {
            put("ok", true)
            put("diffMode", diff.mode)
            put("packageName", primaryPkg)
            put("screenWidth", dims.first)
            put("screenHeight", dims.second)
            put("totalNodes", snapshot.size)
            when (diff.mode) {
                UiScreenDiff.MODE_FULL -> put("nodes", snapshot.map { it.toMap() })
                UiScreenDiff.MODE_DELTA -> {
                    put("added", diff.added.map { it.toMap() })
                    put(
                        "removed",
                        diff.removed.map { mapOf("id" to it.id, "text" to it.text, "desc" to it.desc) },
                    )
                    put("changed", diff.changed.map { it.toMap() })
                    put("unchangedCount", diff.unchangedCount)
                    if (diff.shiftX != 0) put("shiftX", diff.shiftX)
                    if (diff.shiftY != 0) put("shiftY", diff.shiftY)
                }
                else -> put("unchangedCount", diff.unchangedCount)
            }
            if (paymentCue != null) {
                put("paymentSheetDetected", true)
                put("paymentSheetCue", paymentCue)
            }
        }
    }

    private fun performScreenshot(params: Map<String, Any?>): Map<String, Any?> {
        blockedSensitiveResult()?.let { return it }
        val excludePackage = params["excludePackage"]?.toString() ?: service.packageName
        val annotate = (params["annotate"] as? Boolean) ?: true
        val sessionKey = params["session_id"]?.toString().orEmpty()
        val captured = if (annotate) captureCurrentSnapshot(sessionKey) else null
        val snapshotNodes = captured?.second.orEmpty()
        val overlay = service.currentOverlay()
        val hidOverlay = overlay?.isVisible() == true
        if (hidOverlay) {
            overlay?.setTemporarilyHidden(true)
            service.sleepQuietly(60L)
        }
        return try {
            val res = ScreenCaptureHelper.captureScreenshotSync(
                service = service,
                excludePackage = excludePackage,
                annotate = annotate,
                overlayNodes = snapshotNodes,
            )
            if (res["ok"] == true && annotate && captured != null && snapshotNodes.isNotEmpty()) {
                lastDeliveredDump = DeliveredDumpBaseline(
                    packageName = captured.first,
                    sessionKey = sessionKey,
                    nodes = snapshotNodes,
                    screenWidth = captured.third.first,
                    screenHeight = captured.third.second,
                    capturedAtMs = System.currentTimeMillis(),
                )
                res + ("nodes" to snapshotNodes.map { it.toMap() })
            } else {
                res
            }
        } finally {
            if (hidOverlay) overlay?.setTemporarilyHidden(false)
        }
    }

    private fun performWait(params: Map<String, Any?>): Map<String, Any?> {
        val durationMs = ((params["duration_ms"] as? Number)?.toLong() ?: 1000L).coerceIn(100L, 5000L)
        if ((params["until_settled"] as? Boolean) == true) {
            val before = captureLightTreeState()
            val eventsBefore = service.currentUiEventCount()
            val effect = settleAndAnalyze(before, eventsBefore, capMs = durationMs)
            val pkg = effect.foregroundPackage.ifBlank { service.currentPackageName() }
            return mapOf(
                "ok" to true,
                "packageName" to pkg,
                "message" to "Waited ${effect.waitedMs}ms (cap ${durationMs}ms). Foreground package: ${pkg.ifBlank { "unknown" }}.",
            ) + effect.toExtraFields()
        }
        service.sleepQuietly(durationMs)
        val pkg = service.currentPackageName()
        return mapOf(
            "ok" to true,
            "packageName" to pkg,
            "message" to "Waited ${durationMs}ms. Foreground package: ${pkg.ifBlank { "unknown" }}.",
        )
    }

    private fun checkSnapshotFreshnessIfTargetingSnapshot(
        params: Map<String, Any?>,
        usesSnapshot: Boolean,
    ): Map<String, Any?>? {
        if (!usesSnapshot || (params["force"] as? Boolean) == true) return null
        val roots = service.resolveTargetApplicationRoots(excludePackage = "")
        val (curPkg, curWinId) = try {
            val primary = roots.firstOrNull()
            (primary?.packageName?.toString().orEmpty().ifBlank { service.lastKnownPackageName() }) to
                (primary?.windowId ?: -1)
        } finally {
            recycleAll(roots)
        }
        val curGen = if (curWinId >= 0) service.currentWindowGeneration(curWinId) else 0L
        val check = SnapshotFreshnessPolicy.check(lastSnapshotMeta, curPkg, curWinId, curGen, System.currentTimeMillis())
        return if (check.fresh) null else mapOf(
            "ok" to false,
            "stale" to true,
            "error" to "stale_snapshot: ${check.reason}. Run dump or screenshot again before clicking/typing.",
        )
    }

    private fun performClick(params: Map<String, Any?>, longClick: Boolean): Map<String, Any?> {
        blockedSensitiveResult()?.let { return it }
        val nodeId = (params["node_id"] as? Number)?.toInt()
        val matchText = (params["text"] as? String)?.trim()
        checkSnapshotFreshnessIfTargetingSnapshot(
            params,
            usesSnapshot = nodeId != null || !matchText.isNullOrEmpty(),
        )?.let { return it }
        val x = (params["x"] as? Number)?.toInt()
        val y = (params["y"] as? Number)?.toInt()

        val snapshot = lastSnapshot
        val target: ClawAccessibilityService.SnapshotNode? = when {
            nodeId != null -> snapshot.firstOrNull { it.id == nodeId }
            !matchText.isNullOrEmpty() -> AccessibilitySnapshotMatcher.findByText(snapshot, matchText)
            else -> null
        }

        val tapX: Float
        val tapY: Float
        val label: String
        if (target != null) {
            tapX = (target.bounds.left + target.bounds.right) / 2f
            tapY = (target.bounds.top + target.bounds.bottom) / 2f
            label = target.displayName.ifEmpty { "node #${target.id}" }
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

        val metrics = service.resources.displayMetrics
        if ((params["confirmed_irreversible"] as? Boolean) != true) {
            // For raw (x, y) taps or empty cached snapshots, inspect a fresh read-only tree
            // so stale snapshots can never bypass the irreversible safety gate.
            val guardNodes = if (target == null || snapshot.isEmpty()) {
                captureCurrentNodesReadOnly().ifEmpty { snapshot }
            } else {
                snapshot
            }
            val hit = IrreversibleActionGuard.classifyClick(
                nodes = guardNodes,
                target = target,
                tapX = tapX.toInt(),
                tapY = tapY.toInt(),
                rawTextQuery = matchText,
                screenWidth = metrics.widthPixels,
                screenHeight = metrics.heightPixels,
            )
            if (hit != null) {
                return requiresConfirmationResult(hit, service.currentPackageName())
            }
        }

        val beforeState = captureLightTreeState()
        val eventsBefore = service.currentUiEventCount()
        val duration = if (longClick) 650L else 60L
        val topGuardPx = metrics.density * 110f
        val overlay = service.currentOverlay()
        val hidOverlay = tapY < topGuardPx && overlay?.isVisible() == true
        if (hidOverlay) {
            overlay?.setTemporarilyHidden(true)
            service.sleepQuietly(35L)
        }
        val ok = try {
            service.dispatchTapGesture(tapX, tapY, duration)
        } finally {
            if (hidOverlay) overlay?.setTemporarilyHidden(false)
        }
        if (!ok) return mapOf("ok" to false, "error" to "Gesture dispatch failed.")

        val base = mapOf(
            "ok" to true,
            "message" to "${if (longClick) "Long-clicked" else "Clicked"} $label at (${tapX.toInt()},${tapY.toInt()}).",
        )
        if ((params["settle"] as? Boolean) == false) return base
        val effect = settleAndAnalyze(beforeState, eventsBefore, capMs = UiActionSettlement.DEFAULT_CAP_MS)
        return base + effect.toExtraFields()
    }

    private fun parseOptionalPositiveInt(params: Map<String, Any?>, key: String): Pair<Boolean, Int?> {
        if (!params.containsKey(key) || params[key] == null) return true to null
        val raw = params[key]
        val value = when (raw) {
            is Int -> raw
            is Long -> if (raw in 1..Int.MAX_VALUE) raw.toInt() else return false to null
            is Short -> raw.toInt()
            is Byte -> raw.toInt()
            else -> return false to null
        }
        return if (value > 0) true to value else false to null
    }

    private fun matchesSnapshotIdentity(
        live: AccessibilityNodeInfo,
        target: ClawAccessibilityService.SnapshotNode,
    ): Boolean {
        if (!live.isVisibleToUser || !live.isEnabled) return false
        if (target.resourceId.isNotEmpty() &&
            live.viewIdResourceName?.trim()?.take(80).orEmpty() != target.resourceId
        ) {
            return false
        }
        if (target.className.isNotEmpty()) {
            val liveShort = live.className?.toString()?.substringAfterLast('.').orEmpty()
            val targetShort = target.className.substringAfterLast('.')
            if (liveShort != targetShort) return false
        }
        return true
    }

    private fun performType(params: Map<String, Any?>): Map<String, Any?> {
        blockedSensitiveResult()?.let { return it }
        val text = params["text"] as? String
            ?: return mapOf("ok" to false, "error" to "Parameter 'text' is required for type.")
        val (nodeIdValid, nodeId) = parseOptionalPositiveInt(params, "node_id")
        if (!nodeIdValid) {
            return mapOf("ok" to false, "error" to "Parameter 'node_id' must be a positive integer.")
        }
        if (nodeId != null) {
            val callerSession = params["session_id"]?.toString()?.trim().orEmpty()
            val snapSession = lastSnapshotSessionKey
            if (callerSession.isNotEmpty() && snapSession != null && callerSession != snapSession) {
                return mapOf(
                    "ok" to false,
                    "error" to "Snapshot belongs to another session. Call dump to refresh before typing.",
                )
            }
        }
        checkSnapshotFreshnessIfTargetingSnapshot(params, usesSnapshot = nodeId != null)?.let { return it }
        val submit = (params["submit"] as? Boolean) ?: false
        val mode = (params["mode"] as? String)?.trim()?.lowercase() ?: "replace"

        val roots = service.resolveTargetApplicationRoots(excludePackage = "")
        if (roots.isEmpty()) return mapOf("ok" to false, "error" to "No active window available.")
        try {
            val snapshotTarget = if (nodeId != null) {
                lastSnapshot.firstOrNull { it.id == nodeId }
                    ?: return mapOf(
                        "ok" to false,
                        "error" to "Node #$nodeId not found in latest snapshot. Call dump to refresh before typing.",
                    )
            } else {
                null
            }
            val node = if (snapshotTarget != null) {
                roots.firstNotNullOfOrNull { r ->
                    AccessibilityTreeCollector.findLiveNodeByBounds(r, snapshotTarget.bounds, editableOnly = true)
                } ?: roots.firstNotNullOfOrNull { r ->
                    AccessibilityTreeCollector.findLiveNodeByBounds(r, snapshotTarget.bounds, editableOnly = false)
                } ?: return mapOf(
                    "ok" to false,
                    "error" to "Target node #$nodeId no longer matches a visible enabled control on screen. Call dump to refresh before typing.",
                )
            } else {
                roots.firstNotNullOfOrNull { r -> r.findFocus(AccessibilityNodeInfo.FOCUS_INPUT) }
                    ?: roots.firstNotNullOfOrNull { r -> AccessibilityTreeCollector.findFirstEditableNode(r, depth = 0) }
            }
            if (node == null) {
                return mapOf("ok" to false, "error" to "No editable text field found. Tap the input field first or pass node_id from dump.")
            }
            try {
                if (snapshotTarget != null && !matchesSnapshotIdentity(node, snapshotTarget)) {
                    return mapOf(
                        "ok" to false,
                        "error" to "Target node #$nodeId no longer matches a visible enabled control on screen. Call dump to refresh before typing.",
                    )
                }
                if (node.isPassword) {
                    return mapOf("ok" to false, "blocked" to true, "error" to "Password fields are protected from automated text entry.")
                }
                val showingHint = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && node.isShowingHintText
                val currentText = if (showingHint) "" else (node.text?.toString() ?: "")
                val plan = TextEditPlanner.compute(mode, currentText, text, node.textSelectionStart, node.textSelectionEnd, false)
                    ?: return mapOf("ok" to false, "error" to "Invalid type mode '$mode' or unsupported text selection.")

                if (submit && (params["confirmed_irreversible"] as? Boolean) != true) {
                    val metrics = service.resources.displayMetrics
                    val guardNodes = if (snapshotTarget != null && lastSnapshot.isNotEmpty()) {
                        lastSnapshot
                    } else {
                        captureCurrentNodesReadOnly().ifEmpty { lastSnapshot }
                    }
                    val liveTarget = snapshotFromLiveNode(node)
                    val hit = IrreversibleActionGuard.classifyTypeSubmit(
                        nodes = guardNodes,
                        target = liveTarget,
                        screenWidth = metrics.widthPixels,
                        screenHeight = metrics.heightPixels,
                    )
                    if (hit != null) {
                        return requiresConfirmationResult(hit, service.currentPackageName())
                    }
                }

                val beforeState = captureLightTreeState()
                val eventsBefore = service.currentUiEventCount()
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
                var submitted = false
                val msg = if (!submit) {
                    "Entered ${text.length} chars (mode=$mode)."
                } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    service.sleepQuietly(80L)
                    submitted = node.performAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.id)
                    if (submitted) "Entered ${text.length} chars and submitted via IME enter."
                    else "Entered ${text.length} chars (target did not accept IME enter; tap the Search/Send button)."
                } else {
                    "Entered ${text.length} chars (IME enter requires Android 11+; tap the Search/Send button)."
                }
                val base = buildMap<String, Any?> {
                    put("ok", true)
                    if (submit) put("submitted", submitted)
                    put("message", msg)
                }
                if ((params["settle"] as? Boolean) == false) return base
                val cap = if (submit) UiActionSettlement.DEFAULT_CAP_MS else UiActionSettlement.TYPE_ONLY_CAP_MS
                val effect = settleAndAnalyze(beforeState, eventsBefore, capMs = cap)
                return base + effect.toExtraFields()
            } finally {
                if (roots.none { it === node }) node.recycle()
            }
        } finally {
            recycleAll(roots)
        }
    }

    private fun performScroll(params: Map<String, Any?>): Map<String, Any?> {
        blockedSensitiveResult()?.let { return it }
        val rawDirection = params["direction"]
        val direction = if (rawDirection == null) {
            "down"
        } else if (rawDirection is String) {
            rawDirection.lowercase()
        } else {
            return mapOf(
                "ok" to false,
                "error" to "Parameter 'direction' must be a string: up, down, left, or right.",
            )
        }
        val metrics = service.resources.displayMetrics
        val w = metrics.widthPixels.toFloat()
        val h = metrics.heightPixels.toFloat()
        val (x1, y1, x2, y2) = when (direction) {
            "up" -> listOf(w * 0.5f, h * 0.30f, w * 0.5f, h * 0.75f)
            "down" -> listOf(w * 0.5f, h * 0.75f, w * 0.5f, h * 0.30f)
            "left" -> listOf(w * 0.25f, h * 0.5f, w * 0.80f, h * 0.5f)
            "right" -> listOf(w * 0.80f, h * 0.5f, w * 0.25f, h * 0.5f)
            else -> return mapOf(
                "ok" to false,
                "error" to "Invalid scroll direction: $direction. Expected up, down, left, or right.",
            )
        }
        val beforeState = captureLightTreeState()
        val eventsBefore = service.currentUiEventCount()
        val ok = service.dispatchSwipeGesture(x1, y1, x2, y2, 320L)
        if (!ok) return mapOf("ok" to false, "error" to "Scroll gesture failed.")
        val base = mapOf("ok" to true, "message" to "Scrolled $direction.")
        if ((params["settle"] as? Boolean) == false) return base
        val effect = settleAndAnalyze(beforeState, eventsBefore, capMs = UiActionSettlement.FAST_CAP_MS)
        return base + effect.toExtraFields()
    }

    private fun performSwipe(params: Map<String, Any?>): Map<String, Any?> {
        blockedSensitiveResult()?.let { return it }
        val x1 = (params["x1"] as? Number)?.toFloat()
        val y1 = (params["y1"] as? Number)?.toFloat()
        val x2 = (params["x2"] as? Number)?.toFloat()
        val y2 = (params["y2"] as? Number)?.toFloat()
        if (x1 == null || y1 == null || x2 == null || y2 == null) {
            return mapOf("ok" to false, "error" to "x1, y1, x2, y2 are required for swipe.")
        }
        val metrics = service.resources.displayMetrics
        if ((params["confirmed_irreversible"] as? Boolean) != true) {
            val guardNodes = captureCurrentNodesReadOnly().ifEmpty { lastSnapshot }
            val hit = IrreversibleActionGuard.classifySwipe(
                nodes = guardNodes,
                x1 = x1,
                y1 = y1,
                x2 = x2,
                y2 = y2,
                screenWidth = metrics.widthPixels,
                screenHeight = metrics.heightPixels,
            )
            if (hit != null) {
                return requiresConfirmationResult(hit, service.currentPackageName())
            }
        }
        val duration = ((params["duration_ms"] as? Number)?.toLong() ?: 300L).coerceIn(100L, 2000L)
        val beforeState = captureLightTreeState()
        val eventsBefore = service.currentUiEventCount()
        val ok = service.dispatchSwipeGesture(x1, y1, x2, y2, duration)
        if (!ok) return mapOf("ok" to false, "error" to "Swipe gesture failed.")
        val base = mapOf(
            "ok" to true,
            "message" to "Swiped (${x1.toInt()},${y1.toInt()}) -> (${x2.toInt()},${y2.toInt()}).",
        )
        if ((params["settle"] as? Boolean) == false) return base
        val effect = settleAndAnalyze(beforeState, eventsBefore, capMs = UiActionSettlement.FAST_CAP_MS)
        return base + effect.toExtraFields()
    }

    private fun performGlobal(params: Map<String, Any?>): Map<String, Any?> {
        val name = ((params["global_action"] as? String) ?: "").lowercase()
        val code = when (name) {
            "back" -> AccessibilityService.GLOBAL_ACTION_BACK
            "home" -> AccessibilityService.GLOBAL_ACTION_HOME
            "recents" -> AccessibilityService.GLOBAL_ACTION_RECENTS
            "notifications" -> AccessibilityService.GLOBAL_ACTION_NOTIFICATIONS
            "quick_settings" -> AccessibilityService.GLOBAL_ACTION_QUICK_SETTINGS
            else -> return mapOf("ok" to false, "error" to "Unknown global_action: $name")
        }
        val beforeState = captureLightTreeState()
        val eventsBefore = service.currentUiEventCount()
        val ok = service.performGlobalAction(code)
        if (!ok) return mapOf("ok" to false, "error" to "Global action '$name' failed.")
        val base = mapOf("ok" to true, "message" to "Performed global action: $name.")
        if ((params["settle"] as? Boolean) == false) return base
        val effect = settleAndAnalyze(beforeState, eventsBefore, capMs = UiActionSettlement.DEFAULT_CAP_MS)
        return base + effect.toExtraFields()
    }

    private fun performTakeoverWait(params: Map<String, Any?>): Map<String, Any?> {
        val requestId = params["requestId"]?.toString()?.trim().orEmpty()
        if (requestId.isEmpty()) {
            return mapOf("ok" to false, "error" to "Parameter 'requestId' is required for takeover_wait.")
        }
        val sessionId = params["sessionId"]?.toString()?.trim().orEmpty().ifEmpty { "default" }
        val reason = params["reason"]?.toString()?.trim().orEmpty()
            .ifEmpty { "请完成当前页面的手动操作（如验证、登录或支付）" }
        val timeoutMs = ((params["timeoutMs"] as? Number)?.toLong() ?: TakeoverRegistry.DEFAULT_TIMEOUT_MS)
            .coerceIn(5_000L, 15 * 60_000L)

        val overlay = service.ensureOverlay()
        val decision = PhoneTakeoverCoordinator.awaitDecision(
            requestId = requestId,
            sessionId = sessionId,
            reason = reason,
            timeoutMs = timeoutMs,
            onStart = {
                overlay.showTakeover(requestId, sessionId, reason)
                PhoneTakeoverNotifier.show(service, sessionId, requestId, reason)
            },
            onFinish = { finalDecision ->
                val hideOverlay = finalDecision == TakeoverRegistry.DECISION_CANCELLED ||
                    finalDecision == TakeoverRegistry.DECISION_TIMEOUT
                overlay.clearTakeover(requestId, hideOverlay = hideOverlay)
                PhoneTakeoverNotifier.cancel(service, sessionId)
            },
        )
        if (decision == TakeoverRegistry.DECISION_DONE ||
            decision == TakeoverRegistry.DECISION_SKIPPED
        ) {
            // Allow notification shade collapse / transition to finish before Dart re-dumps.
            service.sleepQuietly(350L)
        }
        return mapOf(
            "ok" to true,
            "requestId" to requestId,
            "decision" to decision,
        )
    }

    private fun settleAndAnalyze(
        before: UiLightTreeState?,
        eventCountBefore: Long,
        capMs: Long,
    ): UiActionEffect {
        val outcome = UiActionSettlement.awaitSettled(
            before = before,
            eventCountBefore = eventCountBefore,
            capMs = capMs,
            sleepMs = { ms -> service.sleepQuietly(ms) },
            readTree = { captureLightTreeState() },
            readEventCount = { service.currentUiEventCount() },
            readLastEventAtMs = { service.lastUiEventTimestampMs() },
        )
        return UiActionEffectAnalyzer.analyze(before, outcome)
    }

    private fun requiresConfirmationResult(
        hit: IrreversibleHit,
        pkg: String,
    ): Map<String, Any?> = mapOf(
        "ok" to false,
        "requiresConfirmation" to true,
        "irreversible" to true,
        "category" to hit.category.name.lowercase(),
        "categoryLabel" to hit.category.zhLabel,
        "targetLabel" to hit.targetLabel,
        "reason" to hit.reason,
        "paymentSheetDetected" to hit.paymentSheetDetected,
        "packageName" to pkg,
        "error" to "高危不可逆操作已拦截（${hit.category.zhLabel}：${hit.reason}），需用户单独确认后才能执行。",
    )

    internal fun recycleAll(roots: List<AccessibilityNodeInfo>) {
        for (root in roots) {
            try {
                root.recycle()
            } catch (_: Exception) {
            }
        }
    }
}
