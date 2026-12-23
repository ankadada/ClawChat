package com.anka.clawbot

import kotlin.math.roundToInt

/**
 * Pure geometry, display-change repositioning, and privacy-filtering helpers
 * for ClawChat's system floating assist ball. Kept free of Android framework
 * types so every rule can be verified directly by fast JVM unit tests.
 */
internal object FloatingAssistLogic {
    const val PEEK_DELAY_MS = 2000L
    const val MAX_SCREEN_TEXT_CHARS = 4000
    const val MAX_PANEL_WIDTH_DP = 420f
    const val MIN_MEANINGFUL_TEXT_CHARS = 40
    const val MIN_SPARSE_TEXT_CHARS = 60
    const val MAX_SCREENSHOT_DIMENSION = 1280
    const val MAX_SCREENSHOT_BYTES = 350 * 1024

    private val SENSITIVE_PACKAGE_EXACT = setOf(
        "com.eg.android.alipaygphone",
        "com.unionpay",
        "com.icbc",
        "com.chinamworld.main",
        "com.android.bankabc",
        "com.chinamworld.bocmbci",
        "cmb.pb",
        "com.yitong.mbank.psbc",
        "com.ecitic.bank.mobile",
        "com.spdbccc.app",
        "com.cebbank.mobile.cemb",
        "com.pingan.paces.ccms",
        "com.paypal.android.p2pmobile",
        "com.venmo",
    )

    private val SENSITIVE_PACKAGE_KEYWORDS = listOf(
        "bank",
        "wallet",
        "alipay",
        "unionpay",
        "creditcard",
        "tenpay",
        "wechatpay",
        "payment",
    )

    data class ScreenTextItem(
        val text: String,
        val top: Int,
        val visible: Boolean = true,
        val isPassword: Boolean = false,
        val bottom: Int = top,
    )

    /**
     * Returns true for banking, wallet, and payment apps where on-demand
     * screen capture must be blocked to protect financial credentials.
     */
    fun isSensitivePackage(packageName: String?): Boolean {
        val pkg = packageName?.trim()?.lowercase().orEmpty()
        if (pkg.isEmpty()) return false
        if (pkg in SENSITIVE_PACKAGE_EXACT) return true
        return SENSITIVE_PACKAGE_KEYWORDS.any { pkg.contains(it) }
    }

    /**
     * Decides whether on-demand screen recognition should automatically fall
     * back to Android 11+ visual screenshot capture (e.g. WeChat chat bubbles,
     * mini-programs, XWeb articles, or canvas/image screens where accessibility
     * returns empty text or only sparse navigation chrome).
     *
     * Never falls back when the foreground app is a blocked sensitive app or
     * when the Accessibility Service itself is disabled.
     */
    fun shouldFallbackToScreenshot(
        extractedText: String,
        blocked: Boolean,
        needsAccessibility: Boolean,
    ): Boolean {
        if (blocked || needsAccessibility) return false
        val trimmed = extractedText.trim()
        if (trimmed.length < MIN_MEANINGFUL_TEXT_CHARS) return true
        val nonEmptyLines = trimmed.lineSequence().count { it.isNotBlank() }
        return nonEmptyLines <= 2 && trimmed.length < MIN_SPARSE_TEXT_CHARS
    }

    /**
     * Scales screenshot dimensions proportionally so the longest edge stays
     * within [maxDim] without upscaling small frames.
     */
    fun computeScaledDimensions(
        width: Int,
        height: Int,
        maxDim: Int = MAX_SCREENSHOT_DIMENSION,
    ): Pair<Int, Int> {
        if (width <= 0 || height <= 0 || maxDim <= 0) return 0 to 0
        val longest = maxOf(width, height)
        if (longest <= maxDim) return width to height
        val scale = maxDim.toFloat() / longest.toFloat()
        val scaledW = (width * scale).roundToInt().coerceAtLeast(1)
        val scaledH = (height * scale).roundToInt().coerceAtLeast(1)
        return scaledW to scaledH
    }

    /**
     * Extracts clean, deduplicated, top-to-bottom visible text from screen
     * nodes while strictly omitting password fields and bounding length.
     */
    fun extractVisibleScreenText(
        items: List<ScreenTextItem>,
        maxChars: Int = MAX_SCREEN_TEXT_CHARS,
        dedupeLines: Boolean = true,
    ): String {
        if (items.isEmpty() || maxChars <= 0) return ""
        val sorted = items
            .asSequence()
            .filter { it.visible && !it.isPassword }
            .map { it.top to normalizeLine(it.text) }
            .filter { it.second.isNotEmpty() }
            .sortedBy { it.first }
            .toList()

        val seen = if (dedupeLines) HashSet<String>(sorted.size) else null
        val sb = StringBuilder()
        for ((_, line) in sorted) {
            if (seen != null && !seen.add(line)) continue
            if (sb.isNotEmpty()) {
                if (sb.length + 1 >= maxChars) break
                sb.append('\n')
            }
            val remaining = maxChars - sb.length
            if (remaining <= 0) break
            if (line.length <= remaining) {
                sb.append(line)
            } else {
                val end = if (remaining > 0 && Character.isHighSurrogate(line[remaining - 1])) {
                    remaining - 1
                } else {
                    remaining
                }
                if (end > 0) sb.append(line, 0, end)
                break
            }
        }
        return sb.toString()
    }

    private fun normalizeLine(raw: String): String =
        raw.replace(Regex("[\\r\\t]+"), " ")
            .replace(Regex("\\s*\\n\\s*"), " ")
            .replace(Regex(" {2,}"), " ")
            .trim()

    /** True when the ball's horizontal center is closer to the left edge. */
    fun dockLeft(x: Int, ballSize: Int, screenW: Int): Boolean =
        x + ballSize / 2 < screenW / 2

    /** Horizontal resting X coordinate (full margin or half-hidden edge peek). */
    fun edgeX(
        left: Boolean,
        ballSize: Int,
        screenW: Int,
        margin: Int,
        peek: Boolean,
    ): Int = if (left) {
        if (peek) -(ballSize / 2) else margin
    } else {
        if (peek) screenW - (ballSize / 2) else (screenW - ballSize - margin).coerceAtLeast(0)
    }

    /** Clamps vertical Y coordinate inside safe top/bottom insets. */
    fun clampY(
        y: Int,
        ballSize: Int,
        screenH: Int,
        topInset: Int,
        bottomInset: Int,
    ): Int {
        val minY = topInset.coerceAtLeast(0)
        val maxY = (screenH - ballSize - bottomInset).coerceAtLeast(minY)
        return y.coerceIn(minY, maxY)
    }

    /**
     * Repositions the floating ball cleanly across foldable outer/inner screen
     * switches and orientation changes while preserving edge side and relative
     * vertical position.
     */
    fun repositionForDisplayChange(
        oldY: Int,
        oldScreenH: Int,
        newScreenW: Int,
        newScreenH: Int,
        dockedLeft: Boolean,
        ballSize: Int,
        margin: Int,
        topInset: Int,
        bottomInset: Int,
        peek: Boolean,
    ): Pair<Int, Int> {
        val safeOldH = oldScreenH.coerceAtLeast(1)
        val ratio = (oldY.toFloat() / safeOldH.toFloat()).coerceIn(0f, 1f)
        val targetX = edgeX(
            left = dockedLeft,
            ballSize = ballSize,
            screenW = newScreenW,
            margin = margin,
            peek = peek,
        )
        val targetY = clampY(
            y = (ratio * newScreenH).roundToInt(),
            ballSize = ballSize,
            screenH = newScreenH,
            topInset = topInset,
            bottomInset = bottomInset,
        )
        return targetX to targetY
    }

    /** True when the dragged ball center is inside the bottom dismiss circle. */
    fun isInDismissZone(
        ballCenterX: Float,
        ballCenterY: Float,
        dismissCenterX: Float,
        dismissCenterY: Float,
        radius: Float,
    ): Boolean {
        val dx = ballCenterX - dismissCenterX
        val dy = ballCenterY - dismissCenterY
        return dx * dx + dy * dy <= radius * radius
    }

    /**
     * Places the compact quick-action menu right beside the floating ball and
     * clamps it cleanly inside screen safe bounds.
     */
    fun computeMenuPosition(
        ballX: Int,
        ballY: Int,
        ballSize: Int,
        menuW: Int,
        menuH: Int,
        screenW: Int,
        screenH: Int,
        gap: Int,
        topInset: Int,
        bottomInset: Int,
        dockedLeft: Boolean,
    ): Pair<Int, Int> {
        val rawX = if (dockedLeft) {
            ballX.coerceAtLeast(gap) + ballSize + gap
        } else {
            ballX.coerceAtMost(screenW - ballSize - gap) - gap - menuW
        }
        val maxX = (screenW - menuW - gap).coerceAtLeast(gap)
        val x = rawX.coerceIn(gap, maxX)

        val minY = (topInset + gap).coerceAtLeast(gap)
        val maxY = (screenH - menuH - bottomInset - gap).coerceAtLeast(minY)
        val y = ballY.coerceIn(minY, maxY)
        return x to y
    }

    /**
     * Responsive floating answer panel width: fills narrow phone screens with
     * balanced margins and caps at 420dp on unfolded foldables / tablets.
     */
    fun computePanelWidth(screenW: Int, density: Float): Int {
        val safeDensity = density.coerceAtLeast(1f)
        val marginPx = (14f * safeDensity).roundToInt()
        val maxWidthPx = (MAX_PANEL_WIDTH_DP * safeDensity).roundToInt()
        val available = (screenW - marginPx * 2).coerceAtLeast(240)
        return available.coerceAtMost(maxWidthPx)
    }

    /**
     * Responsive max height for the scrollable streaming answer body inside the
     * floating panel. Shrinks cleanly on landscape screens or when the follow-up
     * input + soft keyboard are open so action buttons remain visible.
     */
    fun computePanelMaxBodyHeight(
        screenH: Int,
        density: Float,
        inputVisible: Boolean,
    ): Int {
        val safeDensity = density.coerceAtLeast(1f)
        val safeScreenH = screenH.coerceAtLeast(1)
        val fraction = if (inputVisible) 0.24f else 0.38f
        val minPx = (110f * safeDensity).roundToInt()
        val maxPx = ((if (inputVisible) 240f else 340f) * safeDensity).roundToInt()
        val screenCap = (safeScreenH * 0.42f).roundToInt().coerceAtLeast(minPx)
        return (safeScreenH * fraction).roundToInt()
            .coerceIn(minPx, maxPx)
            .coerceAtMost(screenCap)
    }

    /**
     * Suppresses reopening the quick menu on ball ACTION_UP when the menu was
     * open at ACTION_DOWN or closed milliseconds earlier by ACTION_OUTSIDE from
     * that same tap on the ball.
     */
    fun shouldSuppressMenuReopenOnTap(
        menuOpenOnDown: Boolean,
        elapsedSinceOutsideCloseMs: Long,
        thresholdMs: Long = 250L,
    ): Boolean = menuOpenOnDown || (elapsedSinceOutsideCloseMs in 0L..thresholdMs)

    /**
     * Hide the floating ball while ClawChat itself is in the foreground so it
     * never obscures ChatScreen controls, unless an overlay panel/menu is active.
     */
    fun shouldHideBall(
        hostAppForeground: Boolean,
        hasOverlayCardOpen: Boolean,
    ): Boolean = hostAppForeground && !hasOverlayCardOpen
}
