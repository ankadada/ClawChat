package com.anka.clawbot

import android.accessibilityservice.AccessibilityService
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.SystemClock
import android.text.TextUtils
import android.util.Log
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView

// ── 3-Layer Long Screen Capture (Offscreen Sniff + Auto-Scroll + Manual Append) ──

internal fun FloatingAssistService.resetLongCaptureBuffers() {
    currentScreenText = ""
    currentScreenImageBase64 = ""
    currentScreenImageMime = ""
    currentScreenImages.clear()
    currentCapturedPageCount = 0
    longTextAccumulator.clear()
    lastVisionFingerprint = null
}

internal fun FloatingAssistService.launchLongReadAction() {
    stopLongCaptureOverlayOnly()
    closeMenu()
    closePanel(cancelRequest = true, clearHistory = true)
    resetLongCaptureBuffers()
    val gen = ++captureGeneration

    activeMode = "long_read"
    currentPrompt = ""
    currentTurnUserLabel = "请综合整篇长读屏内容做完整总结"
    currentResponseText = ""
    currentSourcePackage = ""
    includeScreenInAsk = true
    userScrolledOutputUp = false
    conversationTurns.clear()
    lastTurnCommitted = false
    longCaptureActive = true
    longCaptureStopRequested = false

    val wasBallVisible = ballView?.visibility == View.VISIBLE
    if (wasBallVisible) ballView?.visibility = View.INVISIBLE
    showLongCaptureProgressPill("正在探测整页内容...")

    Thread {
        // Layer 1: Zero-scroll off-screen accessibility tree sniff (0.1s fast path).
        val offscreen = ClawAccessibilityService.captureScreenTextForFloating(
            excludePackage = packageName,
            maxChars = FloatingLongCaptureLogic.MAX_LONG_TEXT_CHARS,
            includeOffscreen = true,
        )
        mainHandler.post {
            if (captureGeneration != gen || !FloatingAssistService.isRunning()) return@post
            val blocked = offscreen["blocked"] == true
            val needsA11y = offscreen["needsAccessibility"] == true
            if (blocked || needsA11y) {
                finishLongCaptureWithError(
                    message = offscreen["error"]?.toString() ?: "无法读取当前屏幕内容",
                    needsA11y = needsA11y,
                )
                return@post
            }
            val fullText = if (offscreen["ok"] == true) offscreen["text"]?.toString().orEmpty() else ""
            val maxBottom = (offscreen["maxBottom"] as? Number)?.toInt() ?: 0
            val screenH = (offscreen["screenHeight"] as? Number)?.toInt() ?: displaySize().second
            val pkg = offscreen["packageName"]?.toString().orEmpty()
            if (FloatingLongCaptureLogic.isCompleteOffscreenCapture(fullText, maxBottom, screenH)) {
                val estPages = FloatingLongCaptureLogic.estimateVirtualPages(maxBottom, screenH)
                longTextAccumulator.seedFullText(fullText, estPages)
                currentScreenText = longTextAccumulator.buildText()
                currentCapturedPageCount = longTextAccumulator.pageCount
                currentSourcePackage = pkg
                finishLongCaptureAndSummarize()
                return@post
            }

            // Layer 2: Auto-scroll capture — capture Screen #1 and choose Text vs Vision channel.
            startLayer2AutoScrollCapture(gen = gen, fallbackPkg = pkg)
        }
    }.apply { isDaemon = true }.start()
}

private fun FloatingAssistService.startLayer2AutoScrollCapture(
    gen: Int,
    fallbackPkg: String,
) {
    if (longCaptureStopRequested) {
        if (hasCapturedScreenContext()) {
            finishLongCaptureAndSummarize()
        } else {
            cancelLongCaptureWithoutSummary()
        }
        return
    }
    val firstTextRes = ClawAccessibilityService.captureScreenTextForFloating(
        excludePackage = packageName,
        maxChars = FloatingAssistLogic.MAX_SCREEN_TEXT_CHARS,
        includeOffscreen = false,
    )
    if (firstTextRes["blocked"] == true || firstTextRes["needsAccessibility"] == true) {
        finishLongCaptureWithError(
            message = firstTextRes["error"]?.toString() ?: "无法读取当前屏幕内容",
            needsA11y = firstTextRes["needsAccessibility"] == true,
        )
        return
    }
    val screen1Text = if (firstTextRes["ok"] == true) firstTextRes["text"]?.toString().orEmpty() else ""
    val initialPkg = firstTextRes["packageName"]?.toString().orEmpty().ifBlank { fallbackPkg }
    currentSourcePackage = initialPkg

    val useVision = FloatingAssistLogic.shouldFallbackToScreenshot(
        extractedText = screen1Text,
        blocked = false,
        needsAccessibility = false,
    )
    if (!useVision && screen1Text.isNotBlank()) {
        val out = longTextAccumulator.appendPage(screen1Text)
        currentScreenText = longTextAccumulator.buildText()
        currentCapturedPageCount = out.pageCount
        updateLongCaptureProgressPill(
            "正在长读屏 第 ${out.pageCount}/${FloatingLongCaptureLogic.MAX_LONG_TEXT_PAGES} 屏 (${out.totalChars}字) · 点此停止并总结",
        )
        scheduleNextTextAutoScroll(gen = gen, initialPkg = initialPkg, stallCount = 0)
        return
    }

    // Vision Multi-Frame Channel (WeChat / XWeb / mini-programs / image articles)
    updateLongCaptureProgressPill("正在视觉长读屏 第 1/${FloatingLongCaptureLogic.MAX_LONG_VISION_PAGES} 屏 · 点此停止并总结")
    captureLongVisionFrame(gen = gen, retriedRateLimit = false) { shot ->
        if (captureGeneration != gen || !longCaptureActive) return@captureLongVisionFrame
        if (shot["blocked"] == true || shot["needsAccessibility"] == true) {
            resetLongCaptureBuffers()
            finishLongCaptureWithError(
                message = shot["error"]?.toString() ?: "无法截取当前屏幕画面",
                needsA11y = shot["needsAccessibility"] == true,
            )
            return@captureLongVisionFrame
        }
        val b64 = shot["imageBase64"]?.toString().orEmpty()
        if (shot["ok"] == true && b64.isNotBlank()) {
            currentScreenText = screen1Text
            currentScreenImages.add(b64)
            currentScreenImageBase64 = b64
            currentScreenImageMime = shot["mimeType"]?.toString().orEmpty().ifBlank { "image/jpeg" }
            currentSourcePackage = shot["packageName"]?.toString().orEmpty().ifBlank { initialPkg }
            currentCapturedPageCount = currentScreenImages.size
            lastVisionFingerprint = shot["fingerprint"] as? IntArray
            scheduleNextVisionAutoScroll(gen = gen, initialPkg = currentSourcePackage, stallCount = 0)
        } else if (screen1Text.isNotBlank()) {
            val out = longTextAccumulator.appendPage(screen1Text)
            currentScreenText = longTextAccumulator.buildText()
            currentCapturedPageCount = out.pageCount
            finishLongCaptureAndSummarize()
        } else {
            finishLongCaptureWithError(
                message = shot["error"]?.toString() ?: "未读取到屏幕内容，请重试",
                needsA11y = false,
            )
        }
    }
}

private fun FloatingAssistService.scheduleNextTextAutoScroll(
    gen: Int,
    initialPkg: String,
    stallCount: Int,
) {
    if (captureGeneration != gen || !longCaptureActive) return
    if (longCaptureStopRequested ||
        longTextAccumulator.pageCount >= FloatingLongCaptureLogic.MAX_LONG_TEXT_PAGES ||
        longTextAccumulator.totalChars >= FloatingLongCaptureLogic.MAX_LONG_TEXT_CHARS
    ) {
        finishLongCaptureAndSummarize()
        return
    }
    ClawAccessibilityService.performScrollDownForFloating { scrolled ->
        mainHandler.postDelayed({
            if (captureGeneration != gen || !longCaptureActive) return@postDelayed
            if (longCaptureStopRequested || !scrolled) {
                finishLongCaptureAndSummarize()
                return@postDelayed
            }
            val next = ClawAccessibilityService.captureScreenTextForFloating(
                excludePackage = packageName,
                maxChars = FloatingAssistLogic.MAX_SCREEN_TEXT_CHARS,
                includeOffscreen = false,
            )
            if (next["blocked"] == true) {
                resetLongCaptureBuffers()
                finishLongCaptureWithError(
                    message = next["error"]?.toString() ?: "检测到隐私/支付界面，已自动中止长读屏",
                    needsA11y = false,
                )
                return@postDelayed
            }
            val curPkg = next["packageName"]?.toString().orEmpty()
            if (initialPkg.isNotEmpty() && curPkg.isNotEmpty() && curPkg != initialPkg) {
                finishLongCaptureAndSummarize()
                return@postDelayed
            }
            val pageText = if (next["ok"] == true) next["text"]?.toString().orEmpty() else ""
            val outcome = longTextAccumulator.appendPage(pageText)
            currentScreenText = longTextAccumulator.buildText()
            currentCapturedPageCount = outcome.pageCount
            val nextStalls = if (outcome.addedLines == 0) stallCount + 1 else 0
            updateLongCaptureProgressPill(
                "正在长读屏 第 ${outcome.pageCount}/${FloatingLongCaptureLogic.MAX_LONG_TEXT_PAGES} 屏 (${outcome.totalChars}字) · 点此停止并总结",
            )
            if (nextStalls >= FloatingLongCaptureLogic.MAX_CONSECUTIVE_STALLS || outcome.reachedLimit) {
                finishLongCaptureAndSummarize()
            } else {
                scheduleNextTextAutoScroll(gen = gen, initialPkg = initialPkg, stallCount = nextStalls)
            }
        }, 380L)
    }
}

private fun FloatingAssistService.scheduleNextVisionAutoScroll(
    gen: Int,
    initialPkg: String,
    stallCount: Int,
) {
    if (captureGeneration != gen || !longCaptureActive) return
    if (longCaptureStopRequested ||
        currentScreenImages.size >= FloatingLongCaptureLogic.MAX_LONG_VISION_PAGES
    ) {
        finishLongCaptureAndSummarize()
        return
    }
    ClawAccessibilityService.performScrollDownForFloating { scrolled ->
        val elapsed = SystemClock.elapsedRealtime() - lastScreenshotElapsedMs
        val waitMs = maxOf(420L, FloatingLongCaptureLogic.MIN_SCREENSHOT_INTERVAL_MS - elapsed)
        mainHandler.postDelayed({
            if (captureGeneration != gen || !longCaptureActive) return@postDelayed
            if (longCaptureStopRequested || !scrolled) {
                finishLongCaptureAndSummarize()
                return@postDelayed
            }
            captureLongVisionFrame(gen = gen, retriedRateLimit = false) { shot ->
                if (captureGeneration != gen || !longCaptureActive) return@captureLongVisionFrame
                if (shot["blocked"] == true) {
                    resetLongCaptureBuffers()
                    finishLongCaptureWithError(
                        message = shot["error"]?.toString() ?: "检测到隐私/支付界面，已自动中止长读屏",
                        needsA11y = false,
                    )
                    return@captureLongVisionFrame
                }
                val curPkg = shot["packageName"]?.toString().orEmpty()
                if (initialPkg.isNotEmpty() && curPkg.isNotEmpty() && curPkg != initialPkg) {
                    finishLongCaptureAndSummarize()
                    return@captureLongVisionFrame
                }
                val b64 = shot["imageBase64"]?.toString().orEmpty()
                if (shot["ok"] != true || b64.isBlank()) {
                    finishLongCaptureAndSummarize()
                    return@captureLongVisionFrame
                }
                val curFp = shot["fingerprint"] as? IntArray
                val sameFrame = FloatingLongCaptureLogic.areFrameSignaturesSimilar(lastVisionFingerprint, curFp)
                val nextStalls = if (sameFrame) {
                    stallCount + 1
                } else {
                    currentScreenImages.add(b64)
                    currentCapturedPageCount = currentScreenImages.size
                    lastVisionFingerprint = curFp
                    0
                }
                updateLongCaptureProgressPill(
                    "正在视觉长读屏 第 ${currentScreenImages.size}/${FloatingLongCaptureLogic.MAX_LONG_VISION_PAGES} 屏 · 点此停止并总结",
                )
                if (nextStalls >= FloatingLongCaptureLogic.MAX_CONSECUTIVE_STALLS ||
                    currentScreenImages.size >= FloatingLongCaptureLogic.MAX_LONG_VISION_PAGES
                ) {
                    finishLongCaptureAndSummarize()
                } else {
                    scheduleNextVisionAutoScroll(gen = gen, initialPkg = initialPkg, stallCount = nextStalls)
                }
            }
        }, waitMs)
    }
}

private fun FloatingAssistService.captureLongVisionFrame(
    gen: Int,
    retriedRateLimit: Boolean,
    onDone: (Map<String, Any?>) -> Unit,
) {
    val pill = longProgressRoot
    val wasPillVisible = pill?.visibility == View.VISIBLE
    if (wasPillVisible) pill?.visibility = View.INVISIBLE
    mainHandler.postDelayed({
        if (captureGeneration != gen || !FloatingAssistService.isRunning()) {
            if (wasPillVisible) pill?.visibility = View.VISIBLE
            return@postDelayed
        }
        ClawAccessibilityService.captureScreenImageForFloating(
            excludePackage = packageName,
            maxDimension = FloatingLongCaptureLogic.MAX_LONG_FRAME_DIMENSION,
            maxBytes = FloatingLongCaptureLogic.MAX_LONG_FRAME_BYTES,
            computeFingerprint = true,
        ) { res ->
            mainHandler.post {
                lastScreenshotElapsedMs = SystemClock.elapsedRealtime()
                if (wasPillVisible) pill?.visibility = View.VISIBLE
                if (captureGeneration != gen || !FloatingAssistService.isRunning()) return@post
                val errCode = (res["errorCode"] as? Number)?.toInt()
                if (res["ok"] != true &&
                    !retriedRateLimit &&
                    errCode == AccessibilityService.ERROR_TAKE_SCREENSHOT_INTERVAL_TIME_SHORT
                ) {
                    mainHandler.postDelayed({
                        if (captureGeneration == gen && longCaptureActive) {
                            captureLongVisionFrame(gen = gen, retriedRateLimit = true, onDone = onDone)
                        }
                    }, 650L)
                    return@post
                }
                onDone(res)
            }
        }
    }, 80L)
}

internal fun FloatingAssistService.requestStopLongCaptureAndSummarize() {
    if (!longCaptureActive) return
    longCaptureStopRequested = true
    updateLongCaptureProgressPill("正在收尾并准备总结...")
    if (hasCapturedScreenContext()) {
        finishLongCaptureAndSummarize()
    }
}

internal fun FloatingAssistService.cancelLongCaptureWithoutSummary() {
    captureGeneration++
    stopLongCaptureOverlayOnly()
    resetLongCaptureBuffers()
    updateBallVisibilityForHost()
}

private fun FloatingAssistService.finishLongCaptureAndSummarize() {
    if (!longCaptureActive) return
    stopLongCaptureOverlayOnly()
    captureGeneration++
    updateBallVisibilityForHost()
    if (!hasCapturedScreenContext()) {
        openOrResetPanel(mode = "long_read", showInput = false)
        showPanelNotice("未采集到足够的屏幕内容，请重试")
        setPanelLoading(false)
        updateFooterForSettledState()
        return
    }
    val pages = currentCapturedPageCount.coerceAtLeast(1)
    currentTurnUserLabel = "请综合已采集的 ${pages} 屏内容做完整总结"
    openOrResetPanel(mode = "long_read", showInput = false)
    refreshCapturedContextBarUi()
    startStreamingRequest(
        mode = "long_read",
        prompt = "",
        screenText = currentScreenText,
        screenImageBase64 = currentScreenImageBase64,
        screenImageMime = currentScreenImageMime,
        screenImages = currentScreenImages.toList(),
        pageCount = pages,
        packageName = currentSourcePackage,
        includeScreen = true,
        history = emptyList(),
    )
}

private fun FloatingAssistService.finishLongCaptureWithError(
    message: String,
    needsA11y: Boolean,
) {
    stopLongCaptureOverlayOnly()
    captureGeneration++
    updateBallVisibilityForHost()
    openOrResetPanel(mode = "long_read", showInput = false)
    showPanelNotice(
        message = message,
        actionLabel = if (needsA11y) "去开启无障碍" else null,
        onAction = if (needsA11y) {
            {
                closePanel(cancelRequest = true)
                openAccessibilitySettings()
            }
        } else {
            null
        },
    )
    setPanelLoading(false)
    updateFooterForSettledState()
}

// ── Layer 3: Manual "+ 续读此屏" & "合并总结" ──────────────────

internal fun FloatingAssistService.appendCurrentScreenManually() {
    if (isStreaming || longCaptureActive || panelRoot == null) return
    val gen = ++captureGeneration
    hideSoftKeyboard()
    hidePanelNotice()
    val wasPanelVisible = panelRoot?.visibility == View.VISIBLE
    val wasBallVisible = ballView?.visibility == View.VISIBLE
    if (wasPanelVisible) panelRoot?.visibility = View.INVISIBLE
    if (wasBallVisible) ballView?.visibility = View.INVISIBLE

    fun restoreUi() {
        if (wasPanelVisible) panelRoot?.visibility = View.VISIBLE
        if (wasBallVisible) updateBallVisibilityForHost()
        refreshCapturedContextBarUi()
        refreshAttachChipUi()
    }

    mainHandler.postDelayed({
        if (captureGeneration != gen || panelRoot == null) {
            restoreUi()
            return@postDelayed
        }
        val cap = ClawAccessibilityService.captureScreenTextForFloating(
            excludePackage = packageName,
            maxChars = FloatingAssistLogic.MAX_SCREEN_TEXT_CHARS,
            includeOffscreen = false,
        )
        if (cap["blocked"] == true || cap["needsAccessibility"] == true) {
            restoreUi()
            showPanelNotice(cap["error"]?.toString() ?: "无法读取当前屏幕内容")
            return@postDelayed
        }
        val text = if (cap["ok"] == true) cap["text"]?.toString().orEmpty() else ""
        val pkg = cap["packageName"]?.toString().orEmpty()
        val preferVision = currentScreenImages.isNotEmpty() ||
            FloatingAssistLogic.shouldFallbackToScreenshot(text, blocked = false, needsAccessibility = false)

        if (!preferVision && text.isNotBlank()) {
            if (longTextAccumulator.isEmpty() && currentScreenText.isNotBlank()) {
                longTextAccumulator.appendPage(currentScreenText)
            }
            val outcome = longTextAccumulator.appendPage(text)
            restoreUi()
            if (outcome.addedLines == 0) {
                showPanelNotice("未检测到新增文字，请先向下滑动文章后再点「+ 续读」")
            } else {
                currentScreenText = longTextAccumulator.buildText()
                currentCapturedPageCount = outcome.pageCount.coerceAtLeast(1)
                if (currentSourcePackage.isBlank()) currentSourcePackage = pkg
                includeScreenInAsk = true
                refreshCapturedContextBarUi()
                refreshAttachChipUi()
            }
            return@postDelayed
        }

        if (currentScreenImages.size >= FloatingLongCaptureLogic.MAX_LONG_VISION_PAGES) {
            restoreUi()
            showPanelNotice("已达单次最多 ${FloatingLongCaptureLogic.MAX_LONG_VISION_PAGES} 屏截图上限，请点击「合并总结」")
            return@postDelayed
        }
        val elapsed = SystemClock.elapsedRealtime() - lastScreenshotElapsedMs
        val waitMs = maxOf(0L, FloatingLongCaptureLogic.MIN_SCREENSHOT_INTERVAL_MS - elapsed)
        captureManualAppendVisionFrame(
            gen = gen,
            fallbackPkg = pkg,
            waitMs = waitMs,
            restoreUi = ::restoreUi,
        )
    }, 140L)
}

private fun FloatingAssistService.captureManualAppendVisionFrame(
    gen: Int,
    fallbackPkg: String,
    waitMs: Long,
    restoreUi: () -> Unit,
) {
    mainHandler.postDelayed({
        if (captureGeneration != gen || panelRoot == null) {
            restoreUi()
            return@postDelayed
        }
        ClawAccessibilityService.captureScreenImageForFloating(
            excludePackage = packageName,
            maxDimension = FloatingLongCaptureLogic.MAX_LONG_FRAME_DIMENSION,
            maxBytes = FloatingLongCaptureLogic.MAX_LONG_FRAME_BYTES,
            computeFingerprint = true,
        ) { shot ->
            mainHandler.post {
                lastScreenshotElapsedMs = SystemClock.elapsedRealtime()
                restoreUi()
                if (captureGeneration != gen || panelRoot == null) return@post
                val b64 = shot["imageBase64"]?.toString().orEmpty()
                if (shot["ok"] != true || b64.isBlank()) {
                    showPanelNotice(shot["error"]?.toString() ?: "续读截屏失败，请稍后重试")
                    return@post
                }
                val fp = shot["fingerprint"] as? IntArray
                if (FloatingLongCaptureLogic.areFrameSignaturesSimilar(lastVisionFingerprint, fp)) {
                    showPanelNotice("当前屏与上一屏几乎相同，请向下滑动后再点「+ 续读」")
                    return@post
                }
                currentScreenImages.add(b64)
                if (currentScreenImageBase64.isBlank()) {
                    currentScreenImageBase64 = b64
                }
                currentScreenImageMime = shot["mimeType"]?.toString().orEmpty().ifBlank { "image/jpeg" }
                if (currentSourcePackage.isBlank()) {
                    currentSourcePackage = shot["packageName"]?.toString().orEmpty().ifBlank { fallbackPkg }
                }
                lastVisionFingerprint = fp
                currentCapturedPageCount = maxOf(currentCapturedPageCount + 1, currentScreenImages.size)
                includeScreenInAsk = true
                refreshCapturedContextBarUi()
                refreshAttachChipUi()
            }
        }
    }, waitMs)
}

internal fun FloatingAssistService.triggerMergedLongSummary() {
    if (!hasCapturedScreenContext() || isStreaming) return
    hideSoftKeyboard()
    hidePanelNotice()
    activeMode = "long_read"
    panelModeBadge?.text = modeDisplayTitle("long_read")
    val pages = currentCapturedPageCount.coerceAtLeast(1)
    currentPrompt = ""
    currentTurnUserLabel = "请综合已采集的 ${pages} 屏内容做完整总结"
    currentResponseText = ""
    userScrolledOutputUp = false
    conversationTurns.clear()
    lastTurnCommitted = false
    refreshCapturedContextBarUi()
    startStreamingRequest(
        mode = "long_read",
        prompt = "",
        screenText = currentScreenText,
        screenImageBase64 = currentScreenImageBase64,
        screenImageMime = currentScreenImageMime,
        screenImages = currentScreenImages.toList(),
        pageCount = pages,
        packageName = currentSourcePackage,
        includeScreen = true,
        history = emptyList(),
    )
}

internal fun FloatingAssistService.refreshCapturedContextBarUi() {
    val row = panelContextRow ?: return
    val show = hasCapturedScreenContext() && (activeMode != "ask" || includeScreenInAsk)
    row.visibility = if (show) View.VISIBLE else View.GONE
    if (!show) return
    val pages = currentCapturedPageCount.coerceAtLeast(1)
    val labelText = when {
        currentScreenImages.isNotEmpty() &&
            currentScreenText.length >= FloatingAssistLogic.MIN_MEANINGFUL_TEXT_CHARS ->
            "已读 $pages 屏 (${currentScreenImages.size}图 · ${currentScreenText.length}字)"
        currentScreenImages.isNotEmpty() -> "已读 ${currentScreenImages.size} 屏截图"
        currentScreenText.isNotBlank() -> "已读 $pages 屏 · ${currentScreenText.length}字"
        else -> "已附带当前屏"
    }
    panelContextLabel?.text = labelText
    val canAppend = !isStreaming &&
        (currentScreenImages.isEmpty() || currentScreenImages.size < FloatingLongCaptureLogic.MAX_LONG_VISION_PAGES) &&
        currentScreenText.length < FloatingLongCaptureLogic.MAX_LONG_TEXT_CHARS
    panelAppendPageBtn?.visibility = if (canAppend) View.VISIBLE else View.GONE
    panelMergeSummaryBtn?.visibility =
        if (!isStreaming && (pages >= 2 || currentScreenImages.size >= 2)) View.VISIBLE else View.GONE
}

// ── Top Progress / Emergency-Stop Pill Overlay ────────────────

internal fun FloatingAssistService.showLongCaptureProgressPill(text: String) {
    if (!FloatingAssistService.hasOverlayPermission(this)) return
    val existingLabel = longProgressLabel
    if (longProgressRoot != null && existingLabel != null) {
        existingLabel.text = text
        return
    }
    val p = currentPalette()
    val (topInset, _) = safeVerticalInsets()

    val label = TextView(this).apply {
        this.text = text
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f)
        setTextColor(Color.WHITE)
        typeface = Typeface.DEFAULT_BOLD
        maxLines = 1
        ellipsize = TextUtils.TruncateAt.END
        setOnClickListener { requestStopLongCaptureAndSummarize() }
    }
    val cancelBtn = TextView(this).apply {
        this.text = "✕"
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f)
        setTextColor(Color.parseColor("#E5E7EB"))
        gravity = Gravity.CENTER
        setPadding(dp(8), dp(2), dp(4), dp(2))
        setOnClickListener { cancelLongCaptureWithoutSummary() }
    }
    val pill = LinearLayout(this).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
        background = GradientDrawable().apply {
            setColor(Color.parseColor("#E6111827"))
            cornerRadius = dpF(999f)
            setStroke(dp(1), p.accent)
        }
        elevation = dpF(8f)
        setPadding(dp(14), dp(8), dp(10), dp(8))
        addView(label, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT))
        addView(cancelBtn)
    }
    val root = FrameLayout(this).apply {
        addView(pill, FrameLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT))
    }
    val lp = WindowManager.LayoutParams(
        WindowManager.LayoutParams.WRAP_CONTENT,
        WindowManager.LayoutParams.WRAP_CONTENT,
        WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
        WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
            WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
        PixelFormat.TRANSLUCENT,
    ).apply {
        gravity = Gravity.TOP or Gravity.CENTER_HORIZONTAL
        y = topInset + dp(10)
    }
    try {
        wm.addView(root, lp)
        longProgressRoot = root
        longProgressLabel = label
    } catch (e: Exception) {
        Log.w(FloatingAssistService.TAG, "Failed to show long capture pill: ${e.message}")
    }
}

internal fun FloatingAssistService.updateLongCaptureProgressPill(text: String) {
    longProgressLabel?.text = text
}

internal fun FloatingAssistService.stopLongCaptureOverlayOnly() {
    longCaptureActive = false
    longCaptureStopRequested = false
    val root = longProgressRoot
    longProgressRoot = null
    longProgressLabel = null
    if (root != null) {
        safeRemoveView(root)
    }
}
