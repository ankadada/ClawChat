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
        private val preserveRepeatedLines: Boolean = false,
    ) {
        private val accumulatedLines = ArrayList<String>()
        private var firstPageRawKeys: List<String> = emptyList()
        private var confirmedHeaderLen: Int = 0
        private var confirmedFooterLen: Int = 0
        private var lastRawPageKeys: List<String> = emptyList()
        private var strippedFooterFromFirstPage: Boolean = false
        var pageCount: Int = 0
            private set
        var totalChars: Int = 0
            private set

        fun isEmpty(): Boolean = accumulatedLines.isEmpty()

        fun clear() {
            accumulatedLines.clear()
            firstPageRawKeys = emptyList()
            confirmedHeaderLen = 0
            confirmedFooterLen = 0
            lastRawPageKeys = emptyList()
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

            val rawKeys = rawLines.map(::normalizeKey)
            if (accumulatedLines.isEmpty()) {
                if (rawLines.size >= 6) {
                    firstPageRawKeys = rawKeys
                }
                lastRawPageKeys = rawKeys
                val (addedLines, addedChars, exhausted) = appendNovelLines(rawLines)
                if (addedLines > 0) pageCount = 1
                return AppendOutcome(
                    addedLines = addedLines,
                    addedChars = addedChars,
                    totalChars = totalChars,
                    pageCount = pageCount,
                    reachedLimit = exhausted || totalChars >= maxChars,
                )
            }

            if (rawKeys == lastRawPageKeys) {
                return AppendOutcome(
                    addedLines = 0,
                    addedChars = 0,
                    totalChars = totalChars,
                    pageCount = pageCount,
                    reachedLimit = totalChars >= maxChars,
                )
            }
            lastRawPageKeys = rawKeys

            // Prefer direct overlap (raw, or after removing only confirmed
            // header prefix) before treating trailing lines as sticky chrome.
            val afterOverlap = resolveOverlapAfterHeader(rawLines, rawKeys)

            if (afterOverlap.isEmpty()) {
                return AppendOutcome(
                    addedLines = 0,
                    addedChars = 0,
                    totalChars = totalChars,
                    pageCount = pageCount,
                    reachedLimit = totalChars >= maxChars,
                )
            }

            val novel = if (preserveRepeatedLines) {
                afterOverlap.filter { normalizeKey(it).isNotEmpty() }
            } else {
                val tailWindow = accumulatedLines
                    .takeLast(12)
                    .mapTo(HashSet()) { normalizeKey(it) }
                ArrayList<String>(afterOverlap.size).also { out ->
                    for (line in afterOverlap) {
                        val key = normalizeKey(line)
                        if (key.isEmpty() || tailWindow.contains(key)) continue
                        out.add(line)
                        tailWindow.add(key)
                    }
                }
            }

            val (addedLines, addedChars, exhausted) = appendNovelLines(novel)
            if (addedLines > 0) {
                pageCount++
            }
            return AppendOutcome(
                addedLines = addedLines,
                addedChars = addedChars,
                totalChars = totalChars,
                pageCount = pageCount,
                reachedLimit = exhausted || totalChars >= maxChars,
            )
        }

        fun buildText(): String {
            if (accumulatedLines.isEmpty()) return ""
            val joined = accumulatedLines.joinToString("\n")
            return if (joined.length <= maxChars) joined else joined.substring(0, maxChars)
        }

        private fun resolveOverlapAfterHeader(
            rawLines: List<String>,
            rawKeys: List<String>,
        ): List<String> {
            if (preserveRepeatedLines && firstPageRawKeys.isNotEmpty() && rawKeys.isNotEmpty()) {
                // Choose the anchored (headerLen, footerLen) pair that maximizes
                // body overlap; on ties prefer smaller footerLen then headerLen
                // so repeated order rows (price/status) are never misread as chrome.
                val maxH = if (confirmedHeaderLen > 0) {
                    minOf(confirmedHeaderLen, rawKeys.size)
                } else {
                    minOf(3, firstPageRawKeys.size, rawKeys.size)
                }
                var bestH = 0
                var bestF = 0
                var bestOv = -1
                val accKeys = accumulatedLines.map(::normalizeKey)
                val firstSize = firstPageRawKeys.size
                val rawSize = rawKeys.size
                for (h in 0..maxH) {
                    if (h > 0 && rawKeys[h - 1] != firstPageRawKeys[h - 1]) break
                    val maxF = if (confirmedFooterLen > 0) {
                        minOf(confirmedFooterLen, rawSize - h)
                    } else {
                        minOf(3, firstSize - h, rawSize - h)
                    }
                    val footerMatchesConfirmed = confirmedFooterLen > 0 &&
                        maxF == confirmedFooterLen &&
                        rawKeys.subList(rawSize - maxF, rawSize) == firstPageRawKeys.takeLast(maxF)
                    val startF = if (footerMatchesConfirmed) confirmedFooterLen else 0
                    for (f in startF..maxF) {
                        if (f > 0 && rawKeys[rawSize - f] != firstPageRawKeys[firstSize - f]) break
                        val effAccEnd = if (f > 0 &&
                            !strippedFooterFromFirstPage &&
                            accKeys.size >= f &&
                            accKeys.subList(accKeys.size - f, accKeys.size) == firstPageRawKeys.takeLast(f)
                        ) {
                            accKeys.size - f
                        } else {
                            accKeys.size
                        }
                        val bodyEnd = rawSize - f
                        val ov = findOverlapLenKeys(accKeys, effAccEnd, rawKeys, h, bodyEnd)
                        val better = ov > bestOv ||
                            (ov == bestOv && (f < bestF || (f == bestF && h < bestH)))
                        if (better) {
                            bestOv = ov
                            bestH = h
                            bestF = f
                        }
                    }
                }
                if (bestOv > 0) {
                    if (bestH > 0 && confirmedHeaderLen == 0) confirmedHeaderLen = bestH
                    if (bestF > 0 && confirmedFooterLen == 0) confirmedFooterLen = bestF
                    if (bestF > 0 && !strippedFooterFromFirstPage) {
                        popTrailingFooterIfExact(firstPageRawKeys.takeLast(bestF))
                        strippedFooterFromFirstPage = true
                    }
                    val end = rawLines.size - bestF
                    val body = if (bestH >= end) emptyList() else rawLines.subList(bestH, end)
                    return if (bestOv >= body.size) emptyList() else body.subList(bestOv, body.size)
                }
                // Zero overlap in repeated-line preservation mode: never
                // destructively confirm footer content from matching suffixes.
                val stripH = if (confirmedHeaderLen > 0) {
                    var h = 0
                    val limit = minOf(confirmedHeaderLen, rawKeys.size)
                    while (h < limit && rawKeys[h] == firstPageRawKeys[h]) h++
                    h
                } else {
                    0
                }
                return if (stripH >= rawLines.size) emptyList() else rawLines.subList(stripH, rawLines.size)
            }
            val stripped = stripStickyChromeAnchored(rawLines, rawKeys)
            val overlap = findOverlapPrefixLength(stripped)
            return if (overlap > 0) stripped.subList(overlap, stripped.size) else stripped
        }

        private fun findOverlapLenKeys(
            accKeys: List<String>,
            accEnd: Int,
            incomingKeys: List<String>,
            incStart: Int,
            incEnd: Int,
        ): Int {
            val incLen = incEnd - incStart
            if (accEnd <= 0 || incLen <= 0) return 0
            val maxWindow = minOf(24, accEnd, incLen)
            for (k in maxWindow downTo 1) {
                var matched = true
                val accOffset = accEnd - k
                for (i in 0 until k) {
                    if (accKeys[accOffset + i] != incomingKeys[incStart + i]) {
                        matched = false
                        break
                    }
                }
                if (matched) return k
            }
            return 0
        }

        private fun stripStickyChromeAnchored(
            lines: List<String>,
            rawKeys: List<String>,
        ): List<String> {
            if (firstPageRawKeys.isEmpty() || rawKeys.isEmpty()) return lines
            val minBoundaryMatch = if (preserveRepeatedLines) 2 else 1

            val headerLen = if (confirmedHeaderLen > 0) {
                val maxH = minOf(confirmedHeaderLen, rawKeys.size)
                var matched = 0
                while (matched < maxH && rawKeys[matched] == firstPageRawKeys[matched]) {
                    matched++
                }
                matched
            } else {
                val maxH = minOf(3, firstPageRawKeys.size, rawKeys.size)
                var matched = 0
                while (matched < maxH && rawKeys[matched] == firstPageRawKeys[matched]) {
                    matched++
                }
                if (matched >= minBoundaryMatch) {
                    confirmedHeaderLen = matched
                    matched
                } else {
                    0
                }
            }

            val availableForFooter = rawKeys.size - headerLen
            val footerLen = if (confirmedFooterLen > 0) {
                val maxF = minOf(confirmedFooterLen, availableForFooter)
                var matched = 0
                while (matched < maxF &&
                    rawKeys[rawKeys.size - 1 - matched] == firstPageRawKeys[firstPageRawKeys.size - 1 - matched]
                ) {
                    matched++
                }
                matched
            } else {
                val maxF = minOf(3, firstPageRawKeys.size - headerLen, availableForFooter)
                var matched = 0
                while (matched < maxF &&
                    rawKeys[rawKeys.size - 1 - matched] == firstPageRawKeys[firstPageRawKeys.size - 1 - matched]
                ) {
                    matched++
                }
                if (matched >= minBoundaryMatch) {
                    confirmedFooterLen = matched
                    matched
                } else {
                    0
                }
            }

            if (footerLen > 0 && !strippedFooterFromFirstPage) {
                val expectedFooterKeys = firstPageRawKeys.takeLast(footerLen)
                popTrailingFooterIfExact(expectedFooterKeys)
                strippedFooterFromFirstPage = true
            }

            val end = lines.size - footerLen
            return if (headerLen >= end) emptyList() else lines.subList(headerLen, end)
        }

        private fun popTrailingFooterIfExact(expectedKeys: List<String>) {
            val k = expectedKeys.size
            if (k == 0 || accumulatedLines.size < k) return
            val offset = accumulatedLines.size - k
            for (i in 0 until k) {
                if (normalizeKey(accumulatedLines[offset + i]) != expectedKeys[i]) return
            }
            repeat(k) {
                val removed = accumulatedLines.removeAt(accumulatedLines.lastIndex)
                val sep = if (accumulatedLines.isNotEmpty()) 1 else 0
                totalChars = (totalChars - removed.length - sep).coerceAtLeast(0)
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

        private fun appendNovelLines(lines: List<String>): Triple<Int, Int, Boolean> {
            var addedLines = 0
            var addedChars = 0
            var exhausted = false
            for (line in lines) {
                val sep = if (accumulatedLines.isNotEmpty()) 1 else 0
                val remaining = maxChars - totalChars - sep
                if (remaining <= 0) {
                    exhausted = true
                    break
                }
                val truncated = line.length > remaining
                val clipped = if (!truncated) {
                    line
                } else {
                    val end = if (remaining > 0 && Character.isHighSurrogate(line[remaining - 1])) {
                        remaining - 1
                    } else {
                        remaining
                    }
                    line.substring(0, end)
                }
                if (clipped.isEmpty()) {
                    exhausted = true
                    break
                }
                accumulatedLines.add(clipped)
                totalChars += sep + clipped.length
                addedLines++
                addedChars += clipped.length
                if (truncated || totalChars >= maxChars) {
                    exhausted = true
                    break
                }
            }
            return Triple(addedLines, addedChars, exhausted)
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
