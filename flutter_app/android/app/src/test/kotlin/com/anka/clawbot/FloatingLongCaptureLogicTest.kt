package com.anka.clawbot

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class FloatingLongCaptureLogicTest {

    @Test
    fun textPageAccumulatorMergesOverlapAndStripsStickyChrome() {
        val acc = FloatingLongCaptureLogic.TextPageAccumulator(maxChars = 2000)

        val page1 = listOf(
            "公众号 · 深度科技",
            "第一段：背景介绍与问题提出",
            "第二段：现有方案的核心瓶颈",
            "第三段：三层长读屏架构概览",
            "第四段：首尾重叠去重算法细节",
            "赞 128 · 收藏 · 分享",
        ).joinToString("\n")
        val o1 = acc.appendPage(page1)
        assertEquals(6, o1.addedLines)
        assertEquals(1, o1.pageCount)

        // Page 2 repeats sticky top header + sticky bottom bar + 2 overlapping paragraphs.
        val page2 = listOf(
            "公众号 · 深度科技",
            "第三段：三层长读屏架构概览",
            "第四段：首尾重叠去重算法细节",
            "第五段：视觉多帧截屏与触底检测",
            "第六段：手动续读与合并总结体验",
            "赞 128 · 收藏 · 分享",
        ).joinToString("\n")
        val o2 = acc.appendPage(page2)
        assertEquals(2, o2.addedLines)
        assertEquals(2, o2.pageCount)

        // Page 3 reaches end of article (identical content -> 0 added lines).
        val o3 = acc.appendPage(page2)
        assertEquals(0, o3.addedLines)
        assertEquals(2, o3.pageCount)

        val merged = acc.buildText()
        assertTrue(merged.contains("第一段：背景介绍与问题提出"))
        assertTrue(merged.contains("第五段：视觉多帧截屏与触底检测"))
        assertTrue(merged.contains("第六段：手动续读与合并总结体验"))
        // Sticky header must appear only once (from page 1), not duplicated,
        // and confirmed sticky footer is popped cleanly from mid-article.
        assertEquals(1, Regex("公众号 · 深度科技").findAll(merged).count())
        assertFalse(merged.contains("赞 128 · 收藏 · 分享"))
        // Overlapping paragraphs must appear only once.
        assertEquals(1, Regex("第四段：首尾重叠去重算法细节").findAll(merged).count())
    }

    @Test
    fun popsConfirmedStickyFooterBeforeOverlapAlignmentOnLongPages() {
        val acc = FloatingLongCaptureLogic.TextPageAccumulator(maxChars = 8000)
        val body1 = (1..16).map { "长文第 $it 段核心论述内容" }
        val footer = "赞 99 · 评论 · 分享"
        acc.appendPage((body1 + footer).joinToString("\n"))

        val overlap = body1.takeLast(5)
        val body2New = (17..22).map { "长文第 $it 段核心论述内容" }
        val o2 = acc.appendPage((overlap + body2New + footer).joinToString("\n"))

        assertEquals(6, o2.addedLines)
        assertEquals(2, o2.pageCount)
        val merged = acc.buildText()
        assertFalse(merged.contains(footer))
        for (idx in 1..22) {
            assertEquals(1, Regex("长文第 $idx 段核心论述内容").findAll(merged).count())
        }
    }

    @Test
    fun textPageAccumulatorRespectsMaxCharsCap() {
        val acc = FloatingLongCaptureLogic.TextPageAccumulator(maxChars = 40)
        val o1 = acc.appendPage("Line one is twenty chars!\nLine two pushes well past forty characters limit.")
        assertTrue(o1.reachedLimit)
        assertTrue(acc.buildText().length <= 40)
    }

    @Test
    fun zeroScrollOffscreenHeuristicsAndPageEstimation() {
        val shortText = "A".repeat(500)
        val longText = "文".repeat(2200)
        assertFalse(FloatingLongCaptureLogic.isCompleteOffscreenCapture(shortText, 5000, 2400))
        assertFalse(FloatingLongCaptureLogic.isCompleteOffscreenCapture(longText, 2600, 2400))
        assertTrue(FloatingLongCaptureLogic.isCompleteOffscreenCapture(longText, 4800, 2400))
        assertEquals(2, FloatingLongCaptureLogic.estimateVirtualPages(4800, 2400))
        assertEquals(
            FloatingLongCaptureLogic.MAX_LONG_TEXT_PAGES,
            FloatingLongCaptureLogic.estimateVirtualPages(100_000, 2400),
        )
    }

    @Test
    fun frameSignatureSimilarityDetectsStallsAndScrollMovement() {
        val frameA = IntArray(64) { (it * 3) % 255 }
        val frameJitter = IntArray(64) { ((it * 3) + 2) % 255 }
        val frameScrolled = IntArray(64) { ((it * 7) + 90) % 255 }

        assertTrue(FloatingLongCaptureLogic.areFrameSignaturesSimilar(frameA, frameJitter))
        assertFalse(FloatingLongCaptureLogic.areFrameSignaturesSimilar(frameA, frameScrolled))
        assertFalse(FloatingLongCaptureLogic.areFrameSignaturesSimilar(null, frameA))
        assertFalse(FloatingLongCaptureLogic.areFrameSignaturesSimilar(IntArray(10), frameA))
    }

    @Test
    fun computeScrollSwipeCoordsKeepsCenterXAndSafeVerticalMargin() {
        val c = FloatingLongCaptureLogic.computeScrollSwipeCoords(1080, 2400)
        assertEquals(540f, c.startX, 0.5f)
        assertEquals(540f, c.endX, 0.5f)
        assertTrue(c.startY > c.endY)
        assertTrue(c.startY in 1600f..2000f)
        assertTrue(c.endY in 400f..700f)
    }
}
