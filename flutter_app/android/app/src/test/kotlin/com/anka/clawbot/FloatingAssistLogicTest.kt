package com.anka.clawbot

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class FloatingAssistLogicTest {

    @Test
    fun isSensitivePackageBlocksPaymentAndBankingAppsOnly() {
        assertTrue(FloatingAssistLogic.isSensitivePackage("com.eg.android.alipaygphone"))
        assertTrue(FloatingAssistLogic.isSensitivePackage("com.unionpay"))
        assertTrue(FloatingAssistLogic.isSensitivePackage("cmb.pb"))
        assertTrue(FloatingAssistLogic.isSensitivePackage("com.example.mybank.app"))
        assertTrue(FloatingAssistLogic.isSensitivePackage("com.acme.crypto.wallet"))
        assertFalse(FloatingAssistLogic.isSensitivePackage("com.tencent.mm"))
        assertFalse(FloatingAssistLogic.isSensitivePackage("com.android.chrome"))
        assertFalse(FloatingAssistLogic.isSensitivePackage(""))
        assertFalse(FloatingAssistLogic.isSensitivePackage(null))
    }

    @Test
    fun extractVisibleScreenTextSkipsPasswordsInvisibleNodesAndDeduplicatesTopToBottom() {
        val items = listOf(
            FloatingAssistLogic.ScreenTextItem("底部按钮", top = 800),
            FloatingAssistLogic.ScreenTextItem("secret123", top = 300, isPassword = true),
            FloatingAssistLogic.ScreenTextItem("隐藏文案", top = 200, visible = false),
            FloatingAssistLogic.ScreenTextItem("第一段标题", top = 100),
            FloatingAssistLogic.ScreenTextItem("第一段标题", top = 110),
            FloatingAssistLogic.ScreenTextItem("正文\n换行  内容", top = 400),
        )
        val result = FloatingAssistLogic.extractVisibleScreenText(items)
        assertEquals("第一段标题\n正文 换行 内容\n底部按钮", result)
        assertFalse(result.contains("secret123"))
        assertFalse(result.contains("隐藏文案"))
    }

    @Test
    fun extractVisibleScreenTextRespectsMaxCharsBound() {
        val items = listOf(
            FloatingAssistLogic.ScreenTextItem("A".repeat(30), top = 10),
            FloatingAssistLogic.ScreenTextItem("B".repeat(30), top = 20),
        )
        val clipped = FloatingAssistLogic.extractVisibleScreenText(items, maxChars = 40)
        assertEquals(40, clipped.length)
        assertTrue(clipped.startsWith("A".repeat(30) + "\n"))
    }

    @Test
    fun dockLeftAndEdgeXHandleNormalAndPeekStates() {
        assertTrue(FloatingAssistLogic.dockLeft(x = 100, ballSize = 100, screenW = 1080))
        assertFalse(FloatingAssistLogic.dockLeft(x = 700, ballSize = 100, screenW = 1080))

        assertEquals(20, FloatingAssistLogic.edgeX(left = true, ballSize = 100, screenW = 1080, margin = 20, peek = false))
        assertEquals(-50, FloatingAssistLogic.edgeX(left = true, ballSize = 100, screenW = 1080, margin = 20, peek = true))
        assertEquals(960, FloatingAssistLogic.edgeX(left = false, ballSize = 100, screenW = 1080, margin = 20, peek = false))
        assertEquals(1030, FloatingAssistLogic.edgeX(left = false, ballSize = 100, screenW = 1080, margin = 20, peek = true))
    }

    @Test
    fun repositionForDisplayChangeAdaptsCleanlyAcrossFoldableOuterAndInnerScreens() {
        // Folded 1060x2376 -> Unfolded 2156x2344, docked right and peeking
        val (nx, ny) = FloatingAssistLogic.repositionForDisplayChange(
            oldY = 1188,
            oldScreenH = 2376,
            newScreenW = 2156,
            newScreenH = 2344,
            dockedLeft = false,
            ballSize = 138,
            margin = 30,
            topInset = 90,
            bottomInset = 72,
            peek = true,
        )
        assertEquals(2156 - 69, nx)
        assertEquals(1172, ny)

        // Unfolded -> Folded landscape clamp inside safe top/bottom insets
        val (lx, ly) = FloatingAssistLogic.repositionForDisplayChange(
            oldY = 2200,
            oldScreenH = 2344,
            newScreenW = 2376,
            newScreenH = 1060,
            dockedLeft = true,
            ballSize = 138,
            margin = 30,
            topInset = 80,
            bottomInset = 60,
            peek = false,
        )
        assertEquals(30, lx)
        assertTrue(ly <= 1060 - 138 - 60)
        assertTrue(ly >= 80)
    }

    @Test
    fun computePanelWidthCapsAt420DpOnUnfoldedFoldable() {
        // Narrow phone: 353dp @ 3x = 1059px -> 1059 - 28*3 = 975px
        assertEquals(975, FloatingAssistLogic.computePanelWidth(screenW = 1059, density = 3f))
        // Unfolded foldable: 718dp @ 3x = 2154px -> capped at 420*3 = 1260px
        assertEquals(1260, FloatingAssistLogic.computePanelWidth(screenW = 2154, density = 3f))
    }

    @Test
    fun computeMenuPositionClampsInsideScreenBounds() {
        val (xRight, yRight) = FloatingAssistLogic.computeMenuPosition(
            ballX = 950,
            ballY = 2000,
            ballSize = 120,
            menuW = 500,
            menuH = 600,
            screenW = 1080,
            screenH = 2200,
            gap = 24,
            topInset = 80,
            bottomInset = 60,
            dockedLeft = false,
        )
        assertTrue(xRight >= 24 && xRight + 500 <= 1080 - 24)
        assertTrue(yRight >= 104 && yRight + 600 <= 2200 - 84)
    }

    @Test
    fun shouldHideBallHidesInClawChatForegroundUnlessCardOpen() {
        assertTrue(FloatingAssistLogic.shouldHideBall(hostAppForeground = true, hasOverlayCardOpen = false))
        assertFalse(FloatingAssistLogic.shouldHideBall(hostAppForeground = true, hasOverlayCardOpen = true))
        assertFalse(FloatingAssistLogic.shouldHideBall(hostAppForeground = false, hasOverlayCardOpen = false))
    }

    @Test
    fun computePanelMaxBodyHeightShrinksForInputAndLandscape() {
        val portraitReadOnly = FloatingAssistLogic.computePanelMaxBodyHeight(
            screenH = 2376,
            density = 3f,
            inputVisible = false,
        )
        val portraitWithInput = FloatingAssistLogic.computePanelMaxBodyHeight(
            screenH = 2376,
            density = 3f,
            inputVisible = true,
        )
        val landscapeWithInput = FloatingAssistLogic.computePanelMaxBodyHeight(
            screenH = 1060,
            density = 3f,
            inputVisible = true,
        )
        assertTrue(portraitReadOnly > portraitWithInput)
        assertTrue(portraitWithInput >= landscapeWithInput)
        assertTrue(landscapeWithInput >= 330)
        assertTrue(landscapeWithInput <= 450)
    }

    @Test
    fun shouldSuppressMenuReopenOnTapPreventsBounceAfterOutsideClose() {
        assertTrue(
            FloatingAssistLogic.shouldSuppressMenuReopenOnTap(
                menuOpenOnDown = true,
                elapsedSinceOutsideCloseMs = 5000L,
            ),
        )
        assertTrue(
            FloatingAssistLogic.shouldSuppressMenuReopenOnTap(
                menuOpenOnDown = false,
                elapsedSinceOutsideCloseMs = 35L,
            ),
        )
        assertFalse(
            FloatingAssistLogic.shouldSuppressMenuReopenOnTap(
                menuOpenOnDown = false,
                elapsedSinceOutsideCloseMs = 600L,
            ),
        )
        assertFalse(
            FloatingAssistLogic.shouldSuppressMenuReopenOnTap(
                menuOpenOnDown = false,
                elapsedSinceOutsideCloseMs = -1L,
            ),
        )
    }

    @Test
    fun captureScreenTextForFloatingPromptsAccessibilityWhenServiceOffline() {
        val result = ClawAccessibilityService.captureScreenTextForFloating()
        assertEquals(false, result["ok"])
        assertEquals(true, result["needsAccessibility"])
    }

    @Test
    fun shouldFallbackToScreenshotHandlesWeChatSparseChromeRichTextAndBlocks() {
        // Empty or sparse WeChat chrome (< 40 chars / <= 2 short lines) triggers visual fallback
        assertTrue(FloatingAssistLogic.shouldFallbackToScreenshot("", blocked = false, needsAccessibility = false))
        assertTrue(FloatingAssistLogic.shouldFallbackToScreenshot("微信\n按住 说话", blocked = false, needsAccessibility = false))
        assertTrue(FloatingAssistLogic.shouldFallbackToScreenshot("张三\n更多功能按钮", blocked = false, needsAccessibility = false))

        // Rich extracted text does not need screenshot fallback
        val rich = "第一条消息内容足够长，包含完整的上下文信息。\n第二条消息补充了关键时间地点。\n第三条消息确认最终安排。"
        assertFalse(FloatingAssistLogic.shouldFallbackToScreenshot(rich, blocked = false, needsAccessibility = false))

        // Blocked sensitive apps and offline accessibility NEVER fall back to screenshot
        assertFalse(FloatingAssistLogic.shouldFallbackToScreenshot("", blocked = true, needsAccessibility = false))
        assertFalse(FloatingAssistLogic.shouldFallbackToScreenshot("", blocked = false, needsAccessibility = true))
    }

    @Test
    fun computeScaledDimensionsPreservesAspectRatioWithoutUpscaling() {
        // Portrait 1080x2400 -> longest edge 1280 => 576x1280
        assertEquals(576 to 1280, FloatingAssistLogic.computeScaledDimensions(1080, 2400, 1280))
        // Landscape 2400x1080 -> 1280x576
        assertEquals(1280 to 576, FloatingAssistLogic.computeScaledDimensions(2400, 1080, 1280))
        // Already smaller than maxDim -> unchanged (no upscaling)
        assertEquals(720 to 1080, FloatingAssistLogic.computeScaledDimensions(720, 1080, 1280))
        // Invalid zero/negative inputs fail safely
        assertEquals(0 to 0, FloatingAssistLogic.computeScaledDimensions(0, 1080, 1280))
        assertEquals(0 to 0, FloatingAssistLogic.computeScaledDimensions(1080, -1, 1280))
    }
}
