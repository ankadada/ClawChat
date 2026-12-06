package com.anka.clawbot

import android.animation.Animator
import android.animation.AnimatorListenerAdapter
import android.animation.ValueAnimator
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.res.Configuration
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PixelFormat
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.SystemClock
import android.text.InputType
import android.text.TextUtils
import android.util.Log
import android.util.TypedValue
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.view.WindowInsets
import android.view.WindowManager
import android.view.animation.DecelerateInterpolator
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.ScrollView
import android.widget.TextView
import kotlin.math.abs
import kotlin.math.roundToInt

// ── In-Place Streaming Answer Panel ───────────────────────────

internal fun FloatingAssistService.openOrResetPanel(mode: String, showInput: Boolean) {
    if (!FloatingAssistService.hasOverlayPermission(this)) return
    cancelPeek()
    closePanel(cancelRequest = true, clearHistory = false)

    val p = currentPalette()
    val (screenW, screenH) = displaySize()
    val (topInset, _) = safeVerticalInsets()
    val panelWidth = FloatingAssistLogic.computePanelWidth(
        screenW,
        resources.displayMetrics.density,
    )

    val card = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL
        background = GradientDrawable().apply {
            setColor(p.surface)
            cornerRadius = dpF(20f)
            setStroke(dp(1), p.border)
        }
        elevation = dpF(12f)
        setPadding(dp(14), dp(12), dp(14), dp(12))
    }

    // 1) Header Row: Mode badge + Model badge + Close button
    val header = LinearLayout(this).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
    }
    val modeBadge = TextView(this).apply {
        text = modeDisplayTitle(mode)
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
        setTextColor(p.accent)
        typeface = Typeface.DEFAULT_BOLD
        background = GradientDrawable().apply {
            setColor(p.accentSoft)
            cornerRadius = dpF(999f)
        }
        setPadding(dp(10), dp(4), dp(10), dp(4))
    }
    val modelBadge = TextView(this).apply {
        text = FloatingAssistService.cachedModelLabel.ifBlank { "ClawChat" }
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 11.5f)
        setTextColor(p.mutedText)
        maxLines = 1
        ellipsize = TextUtils.TruncateAt.END
        setPadding(dp(8), 0, dp(8), 0)
    }
    val closeBtn = TextView(this).apply {
        text = "✕"
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
        setTextColor(p.mutedText)
        gravity = Gravity.CENTER
        background = GradientDrawable().apply {
            setColor(p.surfaceAlt)
            shape = GradientDrawable.OVAL
        }
        setOnClickListener { closePanel(cancelRequest = true) }
    }
    header.addView(modeBadge)
    header.addView(
        modelBadge,
        LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f),
    )
    header.addView(closeBtn, LinearLayout.LayoutParams(dp(28), dp(28)))
    card.addView(header)

    // 1.5) Compact Multi-Screen Context Bar (+ 续读此屏 / 合并总结)
    val contextLabel = TextView(this).apply {
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 11.5f)
        setTextColor(p.mutedText)
        maxLines = 1
        ellipsize = TextUtils.TruncateAt.END
    }
    val appendPageBtn = buildActionPill(p, "+ 续读此屏", filled = false) {
        appendCurrentScreenManually()
    }.apply { setPadding(dp(9), dp(4), dp(9), dp(4)) }
    val mergeSummaryBtn = buildActionPill(p, "合并总结", filled = true) {
        triggerMergedLongSummary()
    }.apply {
        setPadding(dp(9), dp(4), dp(9), dp(4))
        visibility = View.GONE
    }
    val contextRow = LinearLayout(this).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
        visibility = View.GONE
        addView(contextLabel, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        addView(appendPageBtn)
        addView(mergeSummaryBtn, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
            marginStart = dp(6)
        })
    }
    card.addView(
        contextRow,
        LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
            topMargin = dp(8)
        },
    )

    // 2) Notice / Error Box (initially GONE)
    val noticeText = TextView(this).apply {
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f)
        setTextColor(p.errorText)
    }
    val noticeAction = TextView(this).apply {
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f)
        setTextColor(p.onAccent)
        typeface = Typeface.DEFAULT_BOLD
        background = GradientDrawable().apply {
            setColor(p.accent)
            cornerRadius = dpF(8f)
        }
        setPadding(dp(10), dp(6), dp(10), dp(6))
        visibility = View.GONE
    }
    val noticeBox = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL
        background = GradientDrawable().apply {
            setColor(p.errorBg)
            cornerRadius = dpF(12f)
        }
        setPadding(dp(10), dp(8), dp(10), dp(8))
        visibility = View.GONE
        addView(noticeText)
        addView(
            noticeAction,
            LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(8) },
        )
    }
    card.addView(
        noticeBox,
        LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT,
        ).apply { topMargin = dp(10) },
    )

    // 3) Input Section (visible in `ask` mode or when tapping `追问`)
    val inputEdit = EditText(this).apply {
        hint = "直接向 ClawChat 提问..."
        setHintTextColor(p.mutedText)
        setTextColor(p.text)
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
        // Keep IME_ACTION_SEND active while still wrapping cleanly up to 3 lines.
        inputType = InputType.TYPE_CLASS_TEXT or
            InputType.TYPE_TEXT_FLAG_CAP_SENTENCES
        setHorizontallyScrolling(false)
        maxLines = 3
        imeOptions = EditorInfo.IME_ACTION_SEND
        background = GradientDrawable().apply {
            setColor(p.surfaceAlt)
            cornerRadius = dpF(12f)
            setStroke(dp(1), p.border)
        }
        setPadding(dp(12), dp(9), dp(12), dp(9))
        setOnEditorActionListener { _, actionId, event ->
            if (actionId == EditorInfo.IME_ACTION_SEND ||
                (event?.keyCode == KeyEvent.KEYCODE_ENTER && event.action == KeyEvent.ACTION_DOWN)
            ) {
                submitAskInput()
                true
            } else {
                false
            }
        }
    }
    val attachChip = TextView(this).apply {
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
        setPadding(dp(10), dp(5), dp(10), dp(5))
        setOnClickListener { toggleAttachScreenChip() }
    }
    val sendBtn = TextView(this).apply {
        text = "发送"
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f)
        setTextColor(p.onAccent)
        typeface = Typeface.DEFAULT_BOLD
        gravity = Gravity.CENTER
        background = GradientDrawable().apply {
            setColor(p.accent)
            cornerRadius = dpF(999f)
        }
        setPadding(dp(14), dp(6), dp(14), dp(6))
        setOnClickListener {
            if (isStreaming) {
                cancelActiveRequest(notifyDart = true)
            } else {
                submitAskInput()
            }
        }
    }
    val inputActionRow = LinearLayout(this).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
        addView(attachChip)
        addView(
            View(this@openOrResetPanel),
            LinearLayout.LayoutParams(0, dp(1), 1f),
        )
        addView(sendBtn)
    }
    val inputContainer = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL
        visibility = if (showInput) View.VISIBLE else View.GONE
        addView(
            inputEdit,
            LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ),
        )
        addView(
            inputActionRow,
            LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(8) },
        )
    }
    card.addView(
        inputContainer,
        LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT,
        ).apply { topMargin = dp(10) },
    )

    // 4) Loading Status Row
    val spinner = ProgressBar(this).apply {
        isIndeterminate = true
    }
    val loadingLabel = TextView(this).apply {
        text = loadingHintForMode(mode)
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
        setTextColor(p.mutedText)
        setPadding(dp(8), 0, 0, 0)
    }
    val loadingRow = LinearLayout(this).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
        visibility = View.GONE
        addView(spinner, LinearLayout.LayoutParams(dp(16), dp(16)))
        addView(loadingLabel)
    }
    card.addView(
        loadingRow,
        LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT,
        ).apply { topMargin = dp(10) },
    )

    // 5) Scrollable Streaming Answer Body
    val outputText = TextView(this).apply {
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
        setTextColor(p.text)
        setLineSpacing(dpF(2f), 1.25f)
        setTextIsSelectable(false)
        visibility = View.GONE
    }
    panelMaxBodyH = FloatingAssistLogic.computePanelMaxBodyHeight(
        screenH = screenH,
        density = resources.displayMetrics.density,
        inputVisible = showInput,
    )
    val scrollView = object : ScrollView(this) {
        override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
            val boundedH = MeasureSpec.makeMeasureSpec(
                panelMaxBodyH.coerceAtLeast(dp(110)),
                MeasureSpec.AT_MOST,
            )
            super.onMeasure(widthMeasureSpec, boundedH)
        }
    }.apply {
        isVerticalScrollBarEnabled = true
        overScrollMode = View.OVER_SCROLL_IF_CONTENT_SCROLLS
        addView(
            outputText,
            FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ),
        )
        setOnScrollChangeListener { v, _, scrollY, _, _ ->
            val sv = v as ScrollView
            val child = sv.getChildAt(0) ?: return@setOnScrollChangeListener
            val distBottom = child.bottom - (scrollY + sv.height)
            userScrolledOutputUp = distBottom > dp(36)
        }
    }
    card.addView(
        scrollView,
        LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT,
        ).apply { topMargin = dp(10) },
    )

    // 6) Footer Action Bar
    val stopBtn = buildActionPill(p, "停止", filled = false, textColor = p.errorText) {
        cancelActiveRequest(notifyDart = true)
    }.apply { visibility = View.GONE }

    val copyBtn = buildActionPill(p, "复制", filled = false) {
        copyCurrentResponse()
    }.apply { visibility = View.GONE }

    val retryBtn = buildActionPill(p, "重试", filled = false) {
        retryCurrentRequest()
    }.apply { visibility = View.GONE }

    val followUpBtn = buildActionPill(p, "追问", filled = false) {
        revealFollowUpInput()
    }.apply { visibility = View.GONE }

    val handoffBtn = buildActionPill(p, "转入对话", filled = true) {
        handoffToFullChat()
    }.apply { visibility = View.GONE }

    val footerRow = LinearLayout(this).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
        addView(stopBtn)
        addView(copyBtn, footerChipParams())
        addView(retryBtn, footerChipParams())
        addView(followUpBtn, footerChipParams())
        addView(View(this@openOrResetPanel), LinearLayout.LayoutParams(0, dp(1), 1f))
        addView(handoffBtn)
    }
    card.addView(
        footerRow,
        LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT,
        ).apply { topMargin = dp(12) },
    )

    val root = object : FrameLayout(this) {
        override fun dispatchKeyEvent(event: KeyEvent): Boolean {
            if (event.keyCode == KeyEvent.KEYCODE_BACK && event.action == KeyEvent.ACTION_UP) {
                closePanel(cancelRequest = true)
                return true
            }
            return super.dispatchKeyEvent(event)
        }
    }.apply {
        clipChildren = false
        clipToPadding = false
        addView(
            card,
            FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ),
        )
    }

    val lp = WindowManager.LayoutParams(
        panelWidth,
        WindowManager.LayoutParams.WRAP_CONTENT,
        WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
        WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
            WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
        PixelFormat.TRANSLUCENT,
    ).apply {
        gravity = Gravity.TOP or Gravity.CENTER_HORIZONTAL
        y = topInset + dp(18)
        softInputMode = WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE
    }

    panelModeBadge = modeBadge
    panelModelBadge = modelBadge
    panelContextRow = contextRow
    panelContextLabel = contextLabel
    panelAppendPageBtn = appendPageBtn
    panelMergeSummaryBtn = mergeSummaryBtn
    panelNoticeBox = noticeBox
    panelNoticeText = noticeText
    panelNoticeAction = noticeAction
    panelInputContainer = inputContainer
    panelInputEdit = inputEdit
    panelAttachChip = attachChip
    panelSendBtn = sendBtn
    panelLoadingRow = loadingRow
    panelLoadingLabel = loadingLabel
    panelScrollView = scrollView
    panelOutputText = outputText
    panelStopBtn = stopBtn
    panelCopyBtn = copyBtn
    panelRetryBtn = retryBtn
    panelFollowUpBtn = followUpBtn
    panelHandoffBtn = handoffBtn

    refreshAttachChipUi()
    refreshCapturedContextBarUi()

    card.alpha = 0f
    card.translationY = -dpF(10f)
    try {
        wm.addView(root, lp)
        panelRoot = root
        panelLp = lp
        card.animate()
            .alpha(1f)
            .translationY(0f)
            .setDuration(180)
            .setInterpolator(DecelerateInterpolator(1.6f))
            .start()
    } catch (e: Exception) {
        Log.w(FloatingAssistService.TAG, "Failed to add floating panel: ${e.message}")
        closePanel(cancelRequest = false)
    }
}

internal fun FloatingAssistService.footerChipParams(): LinearLayout.LayoutParams =
    LinearLayout.LayoutParams(
        ViewGroup.LayoutParams.WRAP_CONTENT,
        ViewGroup.LayoutParams.WRAP_CONTENT,
    ).apply {
        marginEnd = dp(6)
    }

internal fun FloatingAssistService.buildActionPill(
    p: Palette,
    label: String,
    filled: Boolean,
    textColor: Int? = null,
    onClick: () -> Unit,
): TextView {
    return TextView(this).apply {
        text = label
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f)
        setTextColor(
            textColor ?: if (filled) p.accent else p.text,
        )
        if (filled) typeface = Typeface.DEFAULT_BOLD
        background = GradientDrawable().apply {
            setColor(if (filled) p.accentSoft else p.surfaceAlt)
            cornerRadius = dpF(999f)
            setStroke(dp(1), if (filled) p.accent else p.border)
        }
        setPadding(dp(11), dp(6), dp(11), dp(6))
        setOnClickListener { onClick() }
    }
}

internal fun FloatingAssistService.refreshAttachChipUi() {
    val chip = panelAttachChip ?: return
    val p = currentPalette()
    val hasText = currentScreenText.isNotBlank()
    val hasImage = currentScreenImageBase64.isNotBlank() || currentScreenImages.isNotEmpty()
    val hasAny = hasText || hasImage
    val active = includeScreenInAsk && hasAny
    val imgCount = currentScreenImages.size.coerceAtLeast(if (currentScreenImageBase64.isNotBlank()) 1 else 0)
    chip.text = when {
        active && hasImage && imgCount > 1 -> "✓ 已附带 $imgCount 屏截图"
        active && hasImage -> "✓ 已附带屏幕截图"
        active && currentCapturedPageCount > 1 -> "✓ 已附带 $currentCapturedPageCount 屏 (${currentScreenText.length}字)"
        active -> "✓ 已附带屏幕 (${currentScreenText.length}字)"
        hasImage -> "+ 附带屏幕截图"
        hasText -> "+ 附带当前屏幕"
        else -> "+ 附带当前屏幕"
    }
    chip.setTextColor(if (active) p.accent else p.mutedText)
    chip.background = GradientDrawable().apply {
        setColor(if (active) p.accentSoft else p.surfaceAlt)
        cornerRadius = dpF(999f)
        setStroke(dp(1), if (active) p.accent else p.border)
    }
}

internal fun FloatingAssistService.toggleAttachScreenChip() {
    if (includeScreenInAsk) {
        includeScreenInAsk = false
        refreshAttachChipUi()
        refreshCapturedContextBarUi()
        return
    }
    val needsVisualUpgrade = currentScreenImageBase64.isBlank() &&
        currentScreenImages.isEmpty() &&
        FloatingAssistLogic.shouldFallbackToScreenshot(
            extractedText = currentScreenText,
            blocked = false,
            needsAccessibility = false,
        )
    if (!hasCapturedScreenContext() || needsVisualUpgrade) {
        captureScreenForAskAttach()
        return
    }
    includeScreenInAsk = true
    refreshAttachChipUi()
    refreshCapturedContextBarUi()
}

internal fun FloatingAssistService.focusPanelInput() {
    val edit = panelInputEdit ?: return
    edit.requestFocus()
    mainHandler.postDelayed({
        try {
            val imm = getSystemService(InputMethodManager::class.java)
            imm?.showSoftInput(edit, InputMethodManager.SHOW_IMPLICIT)
        } catch (_: Exception) {
        }
    }, 80)
}

internal fun FloatingAssistService.hideSoftKeyboard() {
    val edit = panelInputEdit ?: return
    try {
        val imm = getSystemService(InputMethodManager::class.java)
        imm?.hideSoftInputFromWindow(edit.windowToken, 0)
    } catch (_: Exception) {
    }
}

internal fun FloatingAssistService.snapshotConversationTurns(): List<Map<String, String>> =
    conversationTurns.map { turn ->
        hashMapOf("role" to turn.role, "text" to turn.text)
    }

internal fun FloatingAssistService.submitAskInput() {
    val text = panelInputEdit?.text?.toString()?.trim().orEmpty()
    if (text.isEmpty()) return
    hideSoftKeyboard()
    hidePanelNotice()
    activeMode = "ask"
    panelModeBadge?.text = modeDisplayTitle("ask")
    currentPrompt = text
    currentTurnUserLabel = text
    currentResponseText = ""
    userScrolledOutputUp = false
    panelInputEdit?.setText("")
    startStreamingRequest(
        mode = "ask",
        prompt = text,
        screenText = if (includeScreenInAsk) currentScreenText else "",
        screenImageBase64 = if (includeScreenInAsk) currentScreenImageBase64 else "",
        screenImageMime = if (includeScreenInAsk) currentScreenImageMime else "",
        screenImages = if (includeScreenInAsk) currentScreenImages.toList() else emptyList(),
        pageCount = if (includeScreenInAsk) currentCapturedPageCount.coerceAtLeast(1) else 1,
        packageName = currentSourcePackage,
        includeScreen = includeScreenInAsk && hasCapturedScreenContext(),
        history = snapshotConversationTurns(),
    )
}

internal fun FloatingAssistService.revealFollowUpInput() {
    panelInputContainer?.visibility = View.VISIBLE
    if (hasCapturedScreenContext()) {
        includeScreenInAsk = true
        refreshAttachChipUi()
    }
    panelMaxBodyH = FloatingAssistLogic.computePanelMaxBodyHeight(
        screenH = displaySize().second,
        density = resources.displayMetrics.density,
        inputVisible = true,
    )
    panelScrollView?.requestLayout()
    panelInputEdit?.setText("")
    panelInputEdit?.hint = if (hasCapturedScreenContext()) {
        "继续追问上一轮回答或屏幕内容..."
    } else {
        "继续追问上一轮回答..."
    }
    focusPanelInput()
}

internal fun FloatingAssistService.retryCurrentRequest() {
    hidePanelNotice()
    if (lastTurnCommitted && conversationTurns.size >= 2) {
        conversationTurns.removeAt(conversationTurns.lastIndex)
        conversationTurns.removeAt(conversationTurns.lastIndex)
        lastTurnCommitted = false
    }
    if (activeMode == "summarize" || activeMode == "long_read" || activeMode == "translate" || activeMode == "vision") {
        if (!hasCapturedScreenContext()) {
            if (activeMode == "long_read") {
                launchLongReadAction()
            } else {
                launchScreenAction(activeMode, forceVision = activeMode == "vision")
            }
            return
        }
        val pages = currentCapturedPageCount.coerceAtLeast(1)
        currentTurnUserLabel = when (activeMode) {
            "summarize" -> "请总结当前屏幕内容"
            "long_read" -> "请综合已采集的 ${pages} 屏内容做完整总结"
            "translate" -> "请翻译当前屏幕内容"
            else -> "请结合画面识别并总结当前屏幕内容"
        }
        currentResponseText = ""
        userScrolledOutputUp = false
        startStreamingRequest(
            mode = activeMode,
            prompt = "",
            screenText = currentScreenText,
            screenImageBase64 = currentScreenImageBase64,
            screenImageMime = currentScreenImageMime,
            screenImages = currentScreenImages.toList(),
            pageCount = pages,
            packageName = currentSourcePackage,
            includeScreen = true,
            history = snapshotConversationTurns(),
        )
        return
    }
    val prompt = currentPrompt.ifBlank { panelInputEdit?.text?.toString()?.trim().orEmpty() }
    if (prompt.isBlank()) {
        focusPanelInput()
        return
    }
    currentPrompt = prompt
    currentTurnUserLabel = prompt
    currentResponseText = ""
    userScrolledOutputUp = false
    startStreamingRequest(
        mode = "ask",
        prompt = prompt,
        screenText = if (includeScreenInAsk) currentScreenText else "",
        screenImageBase64 = if (includeScreenInAsk) currentScreenImageBase64 else "",
        screenImageMime = if (includeScreenInAsk) currentScreenImageMime else "",
        screenImages = if (includeScreenInAsk) currentScreenImages.toList() else emptyList(),
        pageCount = if (includeScreenInAsk) currentCapturedPageCount.coerceAtLeast(1) else 1,
        packageName = currentSourcePackage,
        includeScreen = includeScreenInAsk && hasCapturedScreenContext(),
        history = snapshotConversationTurns(),
    )
}

internal fun FloatingAssistService.copyCurrentResponse() {
    val text = currentResponseText.trim()
    if (text.isEmpty()) return
    try {
        val cm = getSystemService(ClipboardManager::class.java)
        cm?.setPrimaryClip(ClipData.newPlainText("ClawChat", text))
        val btn = panelCopyBtn ?: return
        val p = currentPalette()
        copyFeedbackRunnable?.let { mainHandler.removeCallbacks(it) }
        btn.text = "已复制 ✓"
        btn.setTextColor(p.successText)
        val reset = Runnable {
            panelCopyBtn?.text = "复制"
            panelCopyBtn?.setTextColor(currentPalette().text)
        }
        copyFeedbackRunnable = reset
        mainHandler.postDelayed(reset, 1500)
    } catch (_: Exception) {
    }
}

internal fun FloatingAssistService.handoffToFullChat() {
    val handoffHistory = ArrayList(snapshotConversationTurns())
    if (!lastTurnCommitted && currentResponseText.isNotBlank()) {
        val pendingUser = currentTurnUserLabel.ifBlank {
            currentPrompt.ifBlank { modeDisplayTitle(activeMode) }
        }
        handoffHistory.add(hashMapOf("role" to "user", "text" to pendingUser))
        handoffHistory.add(hashMapOf("role" to "assistant", "text" to currentResponseText))
    }
    val attachScreen = activeMode != "ask" || includeScreenInAsk
    val payload = hashMapOf<String, Any?>(
        "mode" to activeMode,
        "prompt" to currentPrompt,
        "screenText" to (if (attachScreen) currentScreenText else ""),
        "screenImageBase64" to (if (attachScreen) currentScreenImageBase64 else ""),
        "screenImageMime" to (if (attachScreen) currentScreenImageMime else ""),
        "screenImages" to (if (attachScreen) ArrayList(currentScreenImages) else ArrayList<String>()),
        "pageCount" to (if (attachScreen) currentCapturedPageCount.coerceAtLeast(1) else 1),
        "packageName" to currentSourcePackage,
        "responseText" to currentResponseText,
        "history" to handoffHistory,
    )
    closePanel(cancelRequest = isStreaming)
    val channel = FloatingAssistService.callbackOwnership.current?.value
    if (channel != null) {
        try {
            channel.invokeMethod("onFloatingHandoff", payload)
        } catch (_: Exception) {
        }
        bringMainActivityToFront()
    } else {
        launchMainActivityWithPendingPayload("handoff", payload)
    }
}

internal fun FloatingAssistService.showPanelNotice(
    message: String,
    actionLabel: String? = null,
    onAction: (() -> Unit)? = null,
) {
    panelNoticeText?.text = message
    val act = panelNoticeAction
    if (act != null) {
        if (!actionLabel.isNullOrBlank() && onAction != null) {
            act.text = actionLabel
            act.visibility = View.VISIBLE
            act.setOnClickListener { onAction() }
        } else {
            act.visibility = View.GONE
            act.setOnClickListener(null)
        }
    }
    panelNoticeBox?.visibility = View.VISIBLE
}

internal fun FloatingAssistService.hidePanelNotice() {
    panelNoticeBox?.visibility = View.GONE
}

internal fun FloatingAssistService.setPanelLoading(loading: Boolean, label: String? = null) {
    if (!label.isNullOrBlank()) {
        panelLoadingLabel?.text = label
    }
    panelLoadingRow?.visibility = if (loading) View.VISIBLE else View.GONE
    panelSendBtn?.text = if (isStreaming) "停止" else "发送"
    panelStopBtn?.visibility = if (isStreaming) View.VISIBLE else View.GONE
}

internal fun FloatingAssistService.updateFooterForSettledState() {
    val hasOutput = currentResponseText.isNotBlank()
    panelStopBtn?.visibility = View.GONE
    panelSendBtn?.text = "发送"
    panelCopyBtn?.visibility = if (hasOutput) View.VISIBLE else View.GONE
    panelRetryBtn?.visibility = View.VISIBLE
    panelFollowUpBtn?.visibility =
        if (hasOutput && panelInputContainer?.visibility != View.VISIBLE) View.VISIBLE else View.GONE
    panelHandoffBtn?.visibility = if (hasOutput) View.VISIBLE else View.GONE
    refreshCapturedContextBarUi()
}

internal fun FloatingAssistService.closePanel(cancelRequest: Boolean, clearHistory: Boolean = true) {
    if (cancelRequest) {
        captureGeneration++
        cancelActiveRequest(notifyDart = true)
    }
    if (clearHistory) {
        conversationTurns.clear()
        lastTurnCommitted = false
        currentTurnUserLabel = ""
        resetLongCaptureBuffers()
    }
    copyFeedbackRunnable?.let { mainHandler.removeCallbacks(it) }
    copyFeedbackRunnable = null
    hideSoftKeyboard()
    val root = panelRoot
    panelRoot = null
    panelLp = null
    panelMaxBodyH = 0
    panelModeBadge = null
    panelModelBadge = null
    panelContextRow = null
    panelContextLabel = null
    panelAppendPageBtn = null
    panelMergeSummaryBtn = null
    panelNoticeBox = null
    panelNoticeText = null
    panelNoticeAction = null
    panelInputContainer = null
    panelInputEdit = null
    panelAttachChip = null
    panelSendBtn = null
    panelLoadingRow = null
    panelLoadingLabel = null
    panelScrollView = null
    panelOutputText = null
    panelStopBtn = null
    panelCopyBtn = null
    panelRetryBtn = null
    panelFollowUpBtn = null
    panelHandoffBtn = null
    if (root != null) {
        safeRemoveView(root)
    }
    updateBallVisibilityForHost()
}

