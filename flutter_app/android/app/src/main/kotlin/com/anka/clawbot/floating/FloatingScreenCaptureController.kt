package com.anka.clawbot

import android.os.SystemClock
import android.view.View

// ── Two-Layer Screen Capture Orchestration (Accessibility + Vision Fallback) ──

internal fun FloatingAssistService.hasCapturedScreenContext(): Boolean =
    currentScreenText.isNotBlank() ||
        currentScreenImageBase64.isNotBlank() ||
        currentScreenImages.isNotEmpty()

internal fun FloatingAssistService.launchScreenAction(
    mode: String,
    forceVision: Boolean = false,
) {
    val gen = ++captureGeneration
    activeMode = mode
    currentPrompt = ""
    currentTurnUserLabel = when (mode) {
        "summarize" -> "请总结当前屏幕内容"
        "translate" -> "请翻译当前屏幕内容"
        "vision" -> "请结合画面识别并总结当前屏幕内容"
        else -> "请分析当前屏幕内容"
    }
    currentResponseText = ""
    resetLongCaptureBuffers()
    currentSourcePackage = ""
    includeScreenInAsk = true
    userScrolledOutputUp = false
    conversationTurns.clear()
    lastTurnCommitted = false

    val capture = ClawAccessibilityService.captureScreenTextForFloating(
        excludePackage = packageName,
        maxChars = FloatingAssistLogic.MAX_SCREEN_TEXT_CHARS,
    )
    val textOk = capture["ok"] == true
    val blocked = capture["blocked"] == true
    val needsA11y = capture["needsAccessibility"] == true
    val extractedText = if (textOk) capture["text"]?.toString().orEmpty() else ""
    val pkg = capture["packageName"]?.toString().orEmpty()

    if (blocked || needsA11y) {
        openOrResetPanel(mode = mode, showInput = false)
        showCaptureFailureNotice(
            message = capture["error"]?.toString() ?: "无法读取当前屏幕内容",
            needsA11y = needsA11y,
        )
        setPanelLoading(false)
        return
    }

    val shouldUseVision = forceVision || FloatingAssistLogic.shouldFallbackToScreenshot(
        extractedText = extractedText,
        blocked = false,
        needsAccessibility = false,
    )

    if (!shouldUseVision && extractedText.isNotBlank()) {
        longTextAccumulator.appendPage(extractedText)
        currentScreenText = longTextAccumulator.buildText()
        currentCapturedPageCount = longTextAccumulator.pageCount.coerceAtLeast(1)
        currentSourcePackage = pkg
        openOrResetPanel(mode = mode, showInput = false)
        startStreamingRequest(
            mode = mode,
            prompt = "",
            screenText = currentScreenText,
            pageCount = currentCapturedPageCount,
            packageName = currentSourcePackage,
            includeScreen = true,
            history = emptyList(),
        )
        return
    }

    // Layer 2: hide our own overlay briefly so SurfaceFlinger renders a clean
    // underlying frame (e.g. WeChat chat, mini-program, image, or chart).
    captureCleanScreenshotAsync(generation = gen) { shot ->
        if (captureGeneration != gen) return@captureCleanScreenshotAsync
        val shotOk = shot["ok"] == true
        val shotBlocked = shot["blocked"] == true
        val shotNeedsA11y = shot["needsAccessibility"] == true
        val shotPkg = shot["packageName"]?.toString().orEmpty().ifBlank { pkg }

        openOrResetPanel(mode = mode, showInput = false)

        if (shotBlocked || shotNeedsA11y) {
            showCaptureFailureNotice(
                message = shot["error"]?.toString() ?: "无法截取当前屏幕画面",
                needsA11y = shotNeedsA11y,
            )
            setPanelLoading(false)
            return@captureCleanScreenshotAsync
        }

        if (shotOk) {
            val b64 = shot["imageBase64"]?.toString().orEmpty()
            currentScreenText = extractedText
            currentScreenImageBase64 = b64
            currentScreenImageMime = shot["mimeType"]?.toString().orEmpty().ifBlank { "image/jpeg" }
            currentScreenImages.clear()
            if (b64.isNotBlank()) currentScreenImages.add(b64)
            currentCapturedPageCount = 1
            lastVisionFingerprint = shot["fingerprint"] as? IntArray
            currentSourcePackage = shotPkg
            startStreamingRequest(
                mode = mode,
                prompt = "",
                screenText = currentScreenText,
                screenImageBase64 = currentScreenImageBase64,
                screenImageMime = currentScreenImageMime,
                screenImages = currentScreenImages.toList(),
                pageCount = 1,
                packageName = currentSourcePackage,
                includeScreen = true,
                history = emptyList(),
            )
            return@captureCleanScreenshotAsync
        }

        // Screenshot failed (e.g. Android 10 or FLAG_SECURE), but sparse
        // accessibility text is still available -> fall back to text cleanly.
        if (extractedText.isNotBlank()) {
            longTextAccumulator.appendPage(extractedText)
            currentScreenText = longTextAccumulator.buildText()
            currentCapturedPageCount = longTextAccumulator.pageCount.coerceAtLeast(1)
            currentSourcePackage = shotPkg
            startStreamingRequest(
                mode = mode,
                prompt = "",
                screenText = currentScreenText,
                pageCount = currentCapturedPageCount,
                packageName = currentSourcePackage,
                includeScreen = true,
                history = emptyList(),
            )
            return@captureCleanScreenshotAsync
        }

        val err = shot["error"]?.toString()
            ?: capture["error"]?.toString()
            ?: "未在当前页面读取到内容，请重试"
        showCaptureFailureNotice(message = err, needsA11y = false)
        setPanelLoading(false)
        updateFooterForSettledState()
    }
}

internal fun FloatingAssistService.captureCleanScreenshotAsync(
    generation: Int,
    onDone: (Map<String, Any?>) -> Unit,
) {
    closeMenu()
    val wasBallVisible = ballView?.visibility == View.VISIBLE
    val wasPanelVisible = panelRoot?.visibility == View.VISIBLE
    val settleDelayMs = if (wasPanelVisible) 220L else 120L
    if (wasBallVisible) ballView?.visibility = View.INVISIBLE
    if (wasPanelVisible) panelRoot?.visibility = View.INVISIBLE

    fun restoreOverlayVisibility() {
        if (wasPanelVisible) panelRoot?.visibility = View.VISIBLE
        if (wasBallVisible) updateBallVisibilityForHost()
    }

    mainHandler.postDelayed({
        if (captureGeneration != generation || !FloatingAssistService.isRunning()) {
            restoreOverlayVisibility()
            return@postDelayed
        }
        ClawAccessibilityService.captureScreenImageForFloating(
            excludePackage = packageName,
            computeFingerprint = true,
        ) { result ->
            mainHandler.post {
                lastScreenshotElapsedMs = SystemClock.elapsedRealtime()
                restoreOverlayVisibility()
                if (captureGeneration == generation && FloatingAssistService.isRunning()) {
                    onDone(result)
                }
            }
        }
    }, settleDelayMs)
}

internal fun FloatingAssistService.captureScreenForAskAttach() {
    val gen = ++captureGeneration
    val capture = ClawAccessibilityService.captureScreenTextForFloating(
        excludePackage = packageName,
        maxChars = FloatingAssistLogic.MAX_SCREEN_TEXT_CHARS,
    )
    val textOk = capture["ok"] == true
    val blocked = capture["blocked"] == true
    val needsA11y = capture["needsAccessibility"] == true
    val extractedText = if (textOk) capture["text"]?.toString().orEmpty() else ""
    val pkg = capture["packageName"]?.toString().orEmpty()

    if (blocked || needsA11y) {
        showCaptureFailureNotice(
            message = capture["error"]?.toString() ?: "无法读取当前屏幕内容",
            needsA11y = needsA11y,
        )
        return
    }

    if (!FloatingAssistLogic.shouldFallbackToScreenshot(extractedText, false, false) &&
        extractedText.isNotBlank()
    ) {
        longTextAccumulator.clear()
        longTextAccumulator.appendPage(extractedText)
        currentScreenText = longTextAccumulator.buildText()
        currentCapturedPageCount = longTextAccumulator.pageCount.coerceAtLeast(1)
        currentSourcePackage = pkg
        hidePanelNotice()
        includeScreenInAsk = true
        refreshAttachChipUi()
        refreshCapturedContextBarUi()
        return
    }

    // Fall back to visual screenshot for WeChat / image / mini-program screens.
    hideSoftKeyboard()
    captureCleanScreenshotAsync(generation = gen) { shot ->
        if (captureGeneration != gen || panelRoot == null) return@captureCleanScreenshotAsync
        if (shot["ok"] == true) {
            val b64 = shot["imageBase64"]?.toString().orEmpty()
            currentScreenText = extractedText
            currentScreenImageBase64 = b64
            currentScreenImageMime = shot["mimeType"]?.toString().orEmpty().ifBlank { "image/jpeg" }
            currentScreenImages.clear()
            if (b64.isNotBlank()) currentScreenImages.add(b64)
            currentCapturedPageCount = 1
            lastVisionFingerprint = shot["fingerprint"] as? IntArray
            currentSourcePackage = shot["packageName"]?.toString().orEmpty().ifBlank { pkg }
            hidePanelNotice()
            includeScreenInAsk = true
            refreshAttachChipUi()
            refreshCapturedContextBarUi()
        } else if (extractedText.isNotBlank()) {
            longTextAccumulator.clear()
            longTextAccumulator.appendPage(extractedText)
            currentScreenText = longTextAccumulator.buildText()
            currentCapturedPageCount = longTextAccumulator.pageCount.coerceAtLeast(1)
            currentSourcePackage = pkg
            hidePanelNotice()
            includeScreenInAsk = true
            refreshAttachChipUi()
            refreshCapturedContextBarUi()
        } else {
            showCaptureFailureNotice(
                message = shot["error"]?.toString()
                    ?: capture["error"]?.toString()
                    ?: "无法读取当前屏幕内容",
                needsA11y = shot["needsAccessibility"] == true,
            )
        }
    }
}

private fun FloatingAssistService.showCaptureFailureNotice(
    message: String,
    needsA11y: Boolean,
) {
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
}
