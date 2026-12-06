package com.anka.clawbot

import kotlin.math.abs
import kotlin.math.roundToInt

/**
 * Pure JVM-testable orchestration logic for 3-layer Long Screen Reading:
 * 1) Zero-scroll off-screen node sniffing heuristics,
 * 2) Multi-screen text overlap deduplication with sticky header/footer stripping,
 * 3) Compact grayscale luma signature similarity for visual end-of-page detection,
 * 4) Safe center-screen swipe geometry avoiding edge navigation gestures.
 */
internal object FloatingLongCaptureLogic {
    const val MAX_LONG_TEXT_CHARS = 24_000
    const val MAX_LONG_TEXT_PAGES = 15
    const val MAX_LONG_VISION_PAGES = 6
    const val MAX_LONG_FRAME_DIMENSION = 960
    const val MAX_LONG_FRAME_BYTES = 160 * 1024
    const val ZERO_SCROLL_MIN_CHARS = 1800
    const val ZERO_SCROLL_MIN_BOTTOM_RATIO = 1.65f
    const val MAX_CONSECUTIVE_STALLS = 2
    const val MIN_SCREENSHOT_INTERVAL_MS = 1150L
    const val FRAME_SIMILARITY_MAD_THRESHOLD = 4

    data class SwipeCoords(
        val startX: Float,
        val startY: Float,
        val endX: Float,
        val endY: Float,
    )

    data class AppendOutcome(
        val addedLines: Int,
        val addedChars: Int,
        val totalChars: Int,
        val pageCount: Int,
        val reachedLimit: Boolean,
    )

    /**
     * Computes a safe center-axis vertical scroll gesture covering ~56% of the
     * viewport so consecutive screens keep ~40% overlap for reliable alignment
     * while avoiding Android edge-back gestures and top/bottom system bars.
     */
    fun computeScrollSwipeCoords(screenW: Int, screenH: Int): SwipeCoords {
        val w = screenW.coerceAtLeast(100).toFloat()
        val h = screenH.coerceAtLeast(200).toFloat()
        val x = w * 0.50f
        return SwipeCoords(
            startX = x,
            startY = h * 0.78f,
            endX = x,
            endY = h * 0.22f,
        )
    }

    /**
     * Returns true when a zero-scroll off-screen accessibility tree walk already
     * captured a multi-screen article cleanly, avoiding unnecessary scrolling.
     */
    fun isCompleteOffscreenCapture(
        text: String,
        maxBottomPx: Int,
        screenHeightPx: Int,
    ): Boolean {
        if (screenHeightPx <= 0) return false
        val len = text.trim().length
        if (len < ZERO_SCROLL_MIN_CHARS) return false
        return maxBottomPx.toFloat() >= screenHeightPx.toFloat() * ZERO_SCROLL_MIN_BOTTOM_RATIO
    }

    /** Estimates how many viewports a zero-scroll off-screen capture spans. */
    fun estimateVirtualPages(maxBottomPx: Int, screenHeightPx: Int): Int {
        val safeH = screenHeightPx.coerceAtLeast(1)
        return (maxBottomPx.toFloat() / safeH.toFloat())
            .roundToInt()
            .coerceIn(1, MAX_LONG_TEXT_PAGES)
    }

    /**
     * Compares two sampled grayscale content-strip signatures using Mean
     * Absolute Difference (0..255). Tolerates minor clock/cursor/compression
     * jitter while reliably detecting real scroll movement.
     */
    fun areFrameSignaturesSimilar(
        a: IntArray?,
        b: IntArray?,
        threshold: Int = FRAME_SIMILARITY_MAD_THRESHOLD,
    ): Boolean {
        if (a == null || b == null || a.isEmpty() || a.size != b.size) return false
        var totalDiff = 0L
        for (i in a.indices) {
            totalDiff += abs(a[i] - b[i])
        }
        val mad = totalDiff.toDouble() / a.size.toDouble()
        return mad <= threshold.toDouble()
    }

    /**
     * Stateful text accumulator for consecutive scrolled screens. Strips
     * repeating sticky headers/footers (e.g. app title bar, bottom like/share
     * bar), aligns suffix/prefix overlaps, and deduplicates sliding tails.
     */
    class TextPageAccumulator(
        val maxChars: Int = MAX_LONG_TEXT_CHARS,
    ) {
        private val accumulatedLines = ArrayList<String>()
        private var stickyHeaderCandidates: List<String> = emptyList()
        private var stickyFooterCandidates: List<String> = emptyList()
        private var strippedFooterFromFirstPage: Boolean = false
        var pageCount: Int = 0
            private set
        var totalChars: Int = 0
            private set

        fun isEmpty(): Boolean = accumulatedLines.isEmpty()

        fun clear() {
            accumulatedLines.clear()
            stickyHeaderCandidates = emptyList()
            stickyFooterCandidates = emptyList()
            strippedFooterFromFirstPage = false
            pageCount = 0
            totalChars = 0
        }

        fun seedFullText(fullText: String, pages: Int) {
            clear()
            val lines = splitLines(fullText)
            if (lines.isEmpty()) return
            appendNovelLines(lines)
            if (accumulatedLines.isNotEmpty()) {
                pageCount = pages.coerceIn(1, MAX_LONG_TEXT_PAGES)
            }
        }

        fun appendPage(pageText: String): AppendOutcome {
            val rawLines = splitLines(pageText)
            if (rawLines.isEmpty()) {
                return AppendOutcome(
                    addedLines = 0,
                    addedChars = 0,
                    totalChars = totalChars,
                    pageCount = pageCount,
                    reachedLimit = totalChars >= maxChars,
                )
            }

            if (accumulatedLines.isEmpty()) {
                if (rawLines.size >= 6) {
                    stickyHeaderCandidates = rawLines.take(3).map(::normalizeKey)
                    stickyFooterCandidates = rawLines.takeLast(3).map(::normalizeKey)
                }
                val (addedLines, addedChars) = appendNovelLines(rawLines)
                if (addedLines > 0) pageCount = 1
                return AppendOutcome(
                    addedLines = addedLines,
                    addedChars = addedChars,
                    totalChars = totalChars,
                    pageCount = pageCount,
                    reachedLimit = totalChars >= maxChars,
                )
            }

            val (stripped, confirmedFooterKeys) = stripStickyChrome(rawLines)
            if (confirmedFooterKeys.isNotEmpty() && !strippedFooterFromFirstPage) {
                popTrailingStickyFooterFromAccumulated(confirmedFooterKeys)
                strippedFooterFromFirstPage = true
            }
            if (stripped.isEmpty()) {
                return AppendOutcome(
                    addedLines = 0,
                    addedChars = 0,
                    totalChars = totalChars,
                    pageCount = pageCount,
                    reachedLimit = totalChars >= maxChars,
                )
            }

            val overlap = findOverlapPrefixLength(stripped)
            val afterOverlap = if (overlap > 0) stripped.subList(overlap, stripped.size) else stripped

            val tailWindow = accumulatedLines
                .takeLast(12)
                .mapTo(HashSet()) { normalizeKey(it) }
            val novel = ArrayList<String>(afterOverlap.size)
            for (line in afterOverlap) {
                val key = normalizeKey(line)
                if (key.isEmpty() || tailWindow.contains(key)) continue
                novel.add(line)
                tailWindow.add(key)
            }

            val (addedLines, addedChars) = appendNovelLines(novel)
            if (addedLines > 0) {
                pageCount++
            }
            return AppendOutcome(
                addedLines = addedLines,
                addedChars = addedChars,
                totalChars = totalChars,
                pageCount = pageCount,
                reachedLimit = totalChars >= maxChars,
            )
        }

        fun buildText(): String {
            if (accumulatedLines.isEmpty()) return ""
            val joined = accumulatedLines.joinToString("\n")
            return if (joined.length <= maxChars) joined else joined.substring(0, maxChars)
        }

        private fun stripStickyChrome(lines: List<String>): Pair<List<String>, List<String>> {
            var start = 0
            var end = lines.size
            val matchedFooterKeys = ArrayList<String>(3)
            if (stickyHeaderCandidates.isNotEmpty()) {
                val headerSet = stickyHeaderCandidates.toHashSet()
                var strippedHead = 0
                while (start < end && strippedHead < 3 && headerSet.contains(normalizeKey(lines[start]))) {
                    start++
                    strippedHead++
                }
            }
            if (stickyFooterCandidates.isNotEmpty()) {
                val footerSet = stickyFooterCandidates.toHashSet()
                var strippedTail = 0
                while (end > start && strippedTail < 3) {
                    val key = normalizeKey(lines[end - 1])
                    if (!footerSet.contains(key)) break
                    matchedFooterKeys.add(key)
                    end--
                    strippedTail++
                }
            }
            val cleaned = if (start >= end) emptyList() else lines.subList(start, end)
            return cleaned to matchedFooterKeys
        }

        private fun popTrailingStickyFooterFromAccumulated(confirmedFooterKeys: List<String>) {
            if (confirmedFooterKeys.isEmpty() || accumulatedLines.isEmpty()) return
            val confirmedSet = confirmedFooterKeys.toHashSet()
            var popped = 0
            while (accumulatedLines.isNotEmpty() &&
                popped < confirmedFooterKeys.size &&
                confirmedSet.contains(normalizeKey(accumulatedLines.last()))
            ) {
                val removed = accumulatedLines.removeAt(accumulatedLines.lastIndex)
                val sep = if (accumulatedLines.isNotEmpty()) 1 else 0
                totalChars = (totalChars - removed.length - sep).coerceAtLeast(0)
                popped++
            }
        }

        private fun findOverlapPrefixLength(incoming: List<String>): Int {
            val maxWindow = minOf(24, accumulatedLines.size, incoming.size)
            for (k in maxWindow downTo 1) {
                var matched = true
                val accOffset = accumulatedLines.size - k
                for (i in 0 until k) {
                    if (normalizeKey(accumulatedLines[accOffset + i]) != normalizeKey(incoming[i])) {
                        matched = false
                        break
                    }
                }
                if (matched) return k
            }
            return 0
        }

        private fun appendNovelLines(lines: List<String>): Pair<Int, Int> {
            var addedLines = 0
            var addedChars = 0
            for (line in lines) {
                val sep = if (accumulatedLines.isNotEmpty()) 1 else 0
                val remaining = maxChars - totalChars - sep
                if (remaining <= 0) break
                val clipped = if (line.length <= remaining) line else line.substring(0, remaining)
                if (clipped.isEmpty()) break
                accumulatedLines.add(clipped)
                totalChars += sep + clipped.length
                addedLines++
                addedChars += clipped.length
                if (totalChars >= maxChars) break
            }
            return addedLines to addedChars
        }

        private fun splitLines(raw: String): List<String> =
            raw.lineSequence()
                .map { it.trim() }
                .filter { it.isNotEmpty() }
                .toList()

        private fun normalizeKey(line: String): String =
            line.replace(Regex("\\s+"), " ").trim().lowercase()
    }
}
