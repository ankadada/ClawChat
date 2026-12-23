package com.anka.clawbot

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class UiListCollectorTest {
    private fun page(text: String, pkg: String = "com.example.shop") =
        UiListCollector.PageReadResult(ok = true, packageName = pkg, text = text)

    private fun scrollOk(
        effect: UiEffect = UiEffect.DONE,
        pkg: String = "com.example.shop",
        limitNotice: String? = null,
    ) = UiListCollector.ScrollStepResult(
        ok = true,
        effect = UiActionEffect(
            effect = effect,
            treeBlind = false,
            limitNotice = limitNotice,
            waitedMs = 200L,
            settled = true,
            foregroundPackage = pkg,
        ),
    )

    @Test
    fun collectsMultiplePagesWithStickyChromeAndOverlapDedup() {
        val pages = listOf(
            page(
                listOf(
                    "我的订单",
                    "订单搜索",
                    "商品 A - ¥10",
                    "商品 B - ¥20",
                    "商品 C - ¥30",
                    "首页",
                    "购物车",
                    "我的",
                ).joinToString("\n"),
            ),
            page(
                listOf(
                    "我的订单",
                    "订单搜索",
                    "商品 B - ¥20",
                    "商品 C - ¥30",
                    "商品 D - ¥40",
                    "首页",
                    "购物车",
                    "我的",
                ).joinToString("\n"),
            ),
            page(
                listOf(
                    "我的订单",
                    "订单搜索",
                    "商品 D - ¥40",
                    "商品 E - ¥50",
                    "首页",
                    "购物车",
                    "我的",
                ).joinToString("\n"),
            ),
        )
        var idx = 0
        var scrolls = 0

        val outcome = UiListCollector.collect(
            readPage = { _ -> pages[idx++] },
            scrollDownAndSettle = { _ ->
                scrolls++
                scrollOk()
            },
        )

        assertTrue(outcome.ok)
        assertEquals(UiListCollector.DEFAULT_MAX_PAGES, outcome.pagesVisited)
        assertEquals(3, outcome.pageCount)
        assertEquals(2, scrolls)
        assertEquals("max_pages", outcome.stopReason)
        assertFalse(outcome.untilMatched)
        assertNull(outcome.limitNotice)
        assertTrue(outcome.text.contains("商品 A - ¥10"))
        assertTrue(outcome.text.contains("商品 E - ¥50"))
        assertEquals(1, Regex("商品 B - ¥20").findAll(outcome.text).count())
        assertEquals(1, Regex("商品 D - ¥40").findAll(outcome.text).count())
    }

    @Test
    fun clampsMaxPagesBetweenOneAndSix() {
        var readsLow = 0
        val lowOutcome = UiListCollector.collect(
            maxPages = 0,
            readPage = { _ ->
                readsLow++
                page("第 $readsLow 项")
            },
            scrollDownAndSettle = { _ -> scrollOk() },
        )
        assertTrue(lowOutcome.ok)
        assertEquals(1, readsLow)
        assertEquals(1, lowOutcome.pagesVisited)
        assertEquals("max_pages", lowOutcome.stopReason)

        var readsHigh = 0
        val highOutcome = UiListCollector.collect(
            maxPages = 99,
            readPage = { _ ->
                readsHigh++
                page("独立行 $readsHigh")
            },
            scrollDownAndSettle = { _ -> scrollOk() },
        )
        assertTrue(highOutcome.ok)
        assertEquals(UiListCollector.MAX_PAGES_LIMIT, readsHigh)
        assertEquals(UiListCollector.MAX_PAGES_LIMIT, highOutcome.pagesVisited)
        assertEquals("max_pages", highOutcome.stopReason)
    }

    @Test
    fun stopsImmediatelyWhenUntilMatchesOnFirstOrLaterPageCaseInsensitively() {
        var scrolls1 = 0
        val onFirst = UiListCollector.collect(
            until = "NO MORE ITEMS",
            readPage = { _ -> page("Item 1\nNo More Items") },
            scrollDownAndSettle = { _ ->
                scrolls1++
                scrollOk()
            },
        )
        assertTrue(onFirst.ok)
        assertTrue(onFirst.untilMatched)
        assertEquals("until_matched", onFirst.stopReason)
        assertEquals(0, scrolls1)

        val pages = listOf(page("Item 1"), page("Item 2\n没有更多了"))
        var idx = 0
        val onSecond = UiListCollector.collect(
            maxPages = 5,
            until = " 没有更多了 ",
            readPage = { _ -> pages[idx++] },
            scrollDownAndSettle = { _ -> scrollOk() },
        )
        assertTrue(onSecond.ok)
        assertTrue(onSecond.untilMatched)
        assertEquals("until_matched", onSecond.stopReason)
        assertEquals(2, onSecond.pagesVisited)
    }

    @Test
    fun stopsOnEndOfListForNoEffectOrConsecutiveStalls() {
        var idx = 0
        val pages = listOf(page("A\nB"), page("A\nB"))
        val noEffectOutcome = UiListCollector.collect(
            maxPages = 5,
            readPage = { _ -> pages[idx++] },
            scrollDownAndSettle = { _ -> scrollOk(effect = UiEffect.NO_EFFECT) },
        )
        assertTrue(noEffectOutcome.ok)
        assertEquals("end_of_list", noEffectOutcome.stopReason)
        assertEquals(2, noEffectOutcome.pagesVisited)

        var stallIdx = 0
        val stallPages = listOf(page("A\nB"), page("A\nB"), page("A\nB"), page("C\nD"))
        val stallOutcome = UiListCollector.collect(
            maxPages = 5,
            readPage = { _ -> stallPages[stallIdx++] },
            scrollDownAndSettle = { _ -> scrollOk(effect = UiEffect.DONE) },
        )
        assertTrue(stallOutcome.ok)
        assertEquals("end_of_list", stallOutcome.stopReason)
        assertEquals(3, stallOutcome.pagesVisited)
        assertFalse(stallOutcome.text.contains("C\nD"))
    }

    @Test
    fun stopsOnSensitiveAppOnFirstPageAndMidLoopWithoutLeakingText() {
        val blockedFirst = UiListCollector.collect(
            readPage = { _ ->
                UiListCollector.PageReadResult(
                    ok = false,
                    blocked = true,
                    packageName = "com.eg.android.AlipayGphone",
                    error = "sensitive",
                )
            },
            scrollDownAndSettle = { _ -> scrollOk() },
        )
        assertFalse(blockedFirst.ok)
        assertTrue(blockedFirst.blocked)
        assertEquals("sensitive_app", blockedFirst.stopReason)

        var idx = 0
        val midOutcome = UiListCollector.collect(
            maxPages = 4,
            readPage = { _ ->
                idx++
                if (idx == 1) {
                    page("Safe Item 1", pkg = "com.example.shop")
                } else {
                    UiListCollector.PageReadResult(
                        ok = false,
                        blocked = true,
                        packageName = "com.eg.android.AlipayGphone",
                        text = "SECRET_BANK_BALANCE",
                    )
                }
            },
            scrollDownAndSettle = { _ -> scrollOk() },
        )
        assertTrue(midOutcome.ok)
        assertEquals("sensitive_app", midOutcome.stopReason)
        assertTrue(midOutcome.text.contains("Safe Item 1"))
        assertFalse(midOutcome.text.contains("SECRET_BANK_BALANCE"))
    }

    @Test
    fun stopsOnAppChangedFromEffectOrReadPage() {
        var idx = 0
        val fromEffect = UiListCollector.collect(
            maxPages = 4,
            readPage = { _ ->
                idx++
                page("Item $idx")
            },
            scrollDownAndSettle = { _ -> scrollOk(pkg = "com.other.app") },
        )
        assertTrue(fromEffect.ok)
        assertEquals("app_changed", fromEffect.stopReason)
        assertEquals(1, fromEffect.pagesVisited)

        var readIdx = 0
        val fromRead = UiListCollector.collect(
            maxPages = 4,
            readPage = { _ ->
                readIdx++
                if (readIdx == 1) page("Item 1", pkg = "com.example.shop")
                else page("Foreign text", pkg = "com.other.app")
            },
            scrollDownAndSettle = { _ -> scrollOk(pkg = "com.example.shop") },
        )
        assertTrue(fromRead.ok)
        assertEquals("app_changed", fromRead.stopReason)
        assertFalse(fromRead.text.contains("Foreign text"))
    }

    @Test
    fun stopsOnRateLimitFromEffectOrNewlyAppearedText() {
        val fromEffect = UiListCollector.collect(
            maxPages = 4,
            readPage = { _ -> page("Item 1") },
            scrollDownAndSettle = { _ -> scrollOk(limitNotice = "操作过于频繁，请稍后再试") },
        )
        assertTrue(fromEffect.ok)
        assertEquals("rate_limit", fromEffect.stopReason)
        assertEquals("操作过于频繁，请稍后再试", fromEffect.limitNotice)

        var idx = 0
        val pages = listOf(page("Item 1"), page("Item 2\n今日次数已用完，明天再来"))
        val fromText = UiListCollector.collect(
            maxPages = 4,
            readPage = { _ -> pages[idx++] },
            scrollDownAndSettle = { _ -> scrollOk() },
        )
        assertTrue(fromText.ok)
        assertEquals("rate_limit", fromText.stopReason)
        assertTrue(fromText.limitNotice?.contains("次数已用完") == true)
        assertFalse(fromText.text.contains("Item 2"))
    }

    @Test
    fun stopsOnCancellationAndCharLimit() {
        // Cancel after page 1 is accepted (before scroll): partial success.
        var checks = 0
        val cancelledBeforeScroll = UiListCollector.collect(
            maxPages = 4,
            isCancelled = { ++checks >= 3 },
            readPage = { _ -> page("Item 1") },
            scrollDownAndSettle = { _ -> scrollOk() },
        )
        assertTrue(cancelledBeforeScroll.ok)
        assertEquals("cancelled", cancelledBeforeScroll.stopReason)
        assertEquals(1, cancelledBeforeScroll.pagesVisited)

        val charLimited = UiListCollector.collect(
            maxPages = 4,
            maxChars = 20,
            readPage = { _ -> page("1234567890123456789012345") },
            scrollDownAndSettle = { _ -> scrollOk() },
        )
        assertTrue(charLimited.ok)
        assertEquals("char_limit", charLimited.stopReason)
        assertEquals(20, charLimited.charCount)
    }

    @Test
    fun stopsOnInitialPageRateLimitWithZeroSwipes() {
        var scrolls = 0
        val outcome = UiListCollector.collect(
            maxPages = 4,
            readPage = { _ -> page("列表项\n操作过于频繁，请稍后再试") },
            scrollDownAndSettle = { _ ->
                scrolls++
                scrollOk()
            },
        )
        assertTrue(outcome.ok)
        assertEquals("rate_limit", outcome.stopReason)
        assertEquals("操作过于频繁，请稍后再试", outcome.limitNotice)
        assertEquals(0, scrolls)
        assertEquals(1, outcome.pagesVisited)
    }

    @Test
    fun checksForegroundBeforeSwipeAndBeforeConsumingEffectLimitNotice() {
        var fgChecks = 0
        var scrolls = 0
        val switchedBeforeScroll = UiListCollector.collect(
            maxPages = 4,
            readForeground = {
                fgChecks++
                if (fgChecks <= 1) UiListCollector.ForegroundState("com.example.shop")
                else UiListCollector.ForegroundState("com.tencent.mm")
            },
            readPage = { _ -> page("Safe item", pkg = "com.example.shop") },
            scrollDownAndSettle = { _ ->
                scrolls++
                scrollOk()
            },
        )
        assertTrue(switchedBeforeScroll.ok)
        assertEquals("app_changed", switchedBeforeScroll.stopReason)
        assertEquals(0, scrolls)

        var bankChecks = 0
        var bankScrolls = 0
        val bankBeforeScroll = UiListCollector.collect(
            maxPages = 4,
            readForeground = {
                bankChecks++
                if (bankChecks <= 1) UiListCollector.ForegroundState("com.example.shop")
                else UiListCollector.ForegroundState("com.eg.android.AlipayGphone", blocked = true)
            },
            readPage = { _ -> page("Safe item", pkg = "com.example.shop") },
            scrollDownAndSettle = { _ ->
                bankScrolls++
                scrollOk()
            },
        )
        assertTrue(bankBeforeScroll.ok)
        assertEquals("sensitive_app", bankBeforeScroll.stopReason)
        assertEquals(0, bankScrolls)

        val foreignLimit = UiListCollector.collect(
            maxPages = 4,
            readPage = { _ -> page("Item 1", pkg = "com.example.shop") },
            scrollDownAndSettle = { _ ->
                scrollOk(pkg = "com.other.app", limitNotice = "foreign rate limit")
            },
        )
        assertTrue(foreignLimit.ok)
        assertEquals("app_changed", foreignLimit.stopReason)
        assertNull(foreignLimit.limitNotice)
    }

    @Test
    fun preservesRepeatedPricesOutsideAdjacentOverlap() {
        val pages = listOf(
            page("Order A\n¥20\nOrder B\n¥20"),
            page("Order B\n¥20\nOrder C\n¥20"),
        )
        var idx = 0
        val outcome = UiListCollector.collect(
            maxPages = 2,
            readPage = { _ -> pages[idx++] },
            scrollDownAndSettle = { _ -> scrollOk() },
        )
        assertTrue(outcome.ok)
        assertEquals(3, Regex("¥20").findAll(outcome.text).count())
        assertEquals(1, Regex("Order B").findAll(outcome.text).count())
        assertTrue(outcome.text.contains("Order C"))
    }

    @Test
    fun cancellationRegistryStopsRunAndGatesFinalDumpAndMaxPagesParsing() {
        var scrolls = 0
        val outcome = UiListCollector.runWithCancellation(
            operationId = "op-test-cancel",
            maxPages = 5,
            readPage = { _ -> page("Item 1") },
            scrollDownAndSettle = { _ ->
                scrolls++
                UiListCollector.requestCancel("op-test-cancel")
                scrollOk()
            },
        )
        assertTrue(outcome.ok)
        assertEquals("cancelled", outcome.stopReason)
        assertEquals(1, scrolls)
        assertFalse(UiListCollector.shouldRefreshFinalDump("cancelled", false))
        assertFalse(UiListCollector.shouldRefreshFinalDump("sensitive_app", false))
        assertFalse(UiListCollector.shouldRefreshFinalDump("payment_sheet", false))
        assertFalse(UiListCollector.shouldRefreshFinalDump("app_changed", false))
        assertFalse(UiListCollector.shouldRefreshFinalDump("unknown_app", false))
        assertFalse(UiListCollector.shouldRefreshFinalDump("max_pages", true))
        assertTrue(UiListCollector.shouldRefreshFinalDump("max_pages", false))
        assertFalse(UiListCollector.requestCancel("op-test-cancel"))

        assertEquals(UiListCollector.DEFAULT_MAX_PAGES, UiListCollector.parseMaxPages(null))
        assertEquals(4, UiListCollector.parseMaxPages(4))
        assertEquals(5, UiListCollector.parseMaxPages(5L))
        assertNull(UiListCollector.parseMaxPages(2.5))
        assertNull(UiListCollector.parseMaxPages("3"))
    }

    @Test
    fun handlesSinglePageCancelEarlyCancelFullLimitNoticeAndSixLineUnchangedPages() {
        // R2-02: maxPages=1 cancelled inside readPage must return cancelled, not max_pages.
        val singleCancel = UiListCollector.runWithCancellation(
            operationId = "op-single-cancel",
            maxPages = 1,
            readPage = { _ ->
                UiListCollector.requestCancel("op-single-cancel")
                page("Item 1")
            },
            scrollDownAndSettle = { _ -> scrollOk() },
        )
        assertFalse(singleCancel.ok)
        assertEquals("cancelled", singleCancel.stopReason)

        // R2-02: cancel arriving before registration still stops the operation.
        var earlyReads = 0
        assertFalse(UiListCollector.requestCancel("op-early-cancel"))
        val earlyOutcome = UiListCollector.runWithCancellation(
            operationId = "op-early-cancel",
            maxPages = 3,
            readPage = { _ ->
                earlyReads++
                page("Should not read")
            },
            scrollDownAndSettle = { _ -> scrollOk() },
        )
        assertFalse(earlyOutcome.ok)
        assertEquals("cancelled", earlyOutcome.stopReason)
        assertEquals(0, earlyReads)

        // R2-06: full-item limitNotice on page 1 stops before scrolling even if clipped text omits it.
        var noticeScrolls = 0
        val clippedLimit = UiListCollector.collect(
            maxPages = 4,
            readPage = { _ ->
                UiListCollector.PageReadResult(
                    ok = true,
                    packageName = "com.example.shop",
                    text = "Long item text...",
                    limitNotice = "操作过于频繁，请稍后再试",
                )
            },
            scrollDownAndSettle = { _ ->
                noticeScrolls++
                scrollOk()
            },
        )
        assertTrue(clippedLimit.ok)
        assertEquals("rate_limit", clippedLimit.stopReason)
        assertEquals("操作过于频繁，请稍后再试", clippedLimit.limitNotice)
        assertEquals(0, noticeScrolls)

        // R2-05: identical 6-line pages must not strip trailing entries from page 1.
        val sixLines = listOf("Order A", "Order B", "Order C", "Order D", "Order E", "Order F").joinToString("\n")
        val sameOutcome = UiListCollector.collect(
            maxPages = 5,
            readPage = { _ -> page(sixLines) },
            scrollDownAndSettle = { _ -> scrollOk(effect = UiEffect.DONE) },
        )
        assertTrue(sameOutcome.ok)
        assertEquals("end_of_list", sameOutcome.stopReason)
        for (item in listOf("Order A", "Order B", "Order C", "Order D", "Order E", "Order F")) {
            assertTrue("Expected $item to survive", sameOutcome.text.contains(item))
        }

        // R3-04: 6-line pages with repeated trailing price must not drop the last price.
        val repeatedPages = listOf(
            page(listOf("A", "¥20", "B", "¥20", "C", "¥20").joinToString("\n")),
            page(listOf("C", "¥20", "D", "¥20", "E", "¥20").joinToString("\n")),
        )
        var rIdx = 0
        val repeatedOutcome = UiListCollector.collect(
            maxPages = 2,
            readPage = { _ -> repeatedPages[rIdx++] },
            scrollDownAndSettle = { _ -> scrollOk() },
        )
        assertTrue(repeatedOutcome.ok)
        assertEquals(5, Regex("¥20").findAll(repeatedOutcome.text).count())

        // R3-01: blank initial package fails closed.
        val blankPkg = UiListCollector.collect(
            maxPages = 1,
            readForeground = { UiListCollector.ForegroundState("") },
            readPage = { _ -> page("Item 1", pkg = "") },
            scrollDownAndSettle = { _ -> scrollOk() },
        )
        assertFalse(blankPkg.ok)
        assertEquals("unknown_app", blankPkg.stopReason)

        // R3-06: pre-clipping untilMatched stops without extra scroll.
        var untilScrolls = 0
        val preClipUntil = UiListCollector.collect(
            maxPages = 4,
            until = "bottom marker",
            readPage = { _ ->
                UiListCollector.PageReadResult(
                    ok = true,
                    packageName = "com.example.shop",
                    text = "clipped text",
                    untilMatched = true,
                )
            },
            scrollDownAndSettle = { _ ->
                untilScrolls++
                scrollOk()
            },
        )
        assertTrue(preClipUntil.ok)
        assertTrue(preClipUntil.untilMatched)
        assertEquals("until_matched", preClipUntil.stopReason)
        assertEquals(0, untilScrolls)

        // R3-07: payment sheet interrupts collection on page 1 and mid-loop.
        val payFirst = UiListCollector.collect(
            maxPages = 4,
            readPage = { _ ->
                UiListCollector.PageReadResult(
                    ok = false,
                    blocked = true,
                    packageName = "com.example.shop",
                    paymentSheetCue = "立即支付",
                )
            },
            scrollDownAndSettle = { _ -> scrollOk() },
        )
        assertFalse(payFirst.ok)
        assertTrue(payFirst.blocked)
        assertEquals("payment_sheet", payFirst.stopReason)

        var pIdx = 0
        val payMid = UiListCollector.collect(
            maxPages = 4,
            readPage = { _ ->
                pIdx++
                if (pIdx == 1) page("Cart item", pkg = "com.example.shop")
                else UiListCollector.PageReadResult(
                    ok = false,
                    blocked = true,
                    packageName = "com.example.shop",
                    text = "PAY_SECRET_AMOUNT",
                    paymentSheetCue = "立即支付",
                )
            },
            scrollDownAndSettle = { _ -> scrollOk() },
        )
        assertTrue(payMid.ok)
        assertEquals("payment_sheet", payMid.stopReason)
        assertEquals("立即支付", payMid.paymentSheetCue)
        assertFalse(payMid.text.contains("PAY_SECRET_AMOUNT"))

        // R4-04: repeated 2-line order details (price + status) must not be stripped as sticky chrome.
        val twoLineRepeated = listOf(
            page(listOf("A", "¥20", "Paid", "B", "¥20", "Paid").joinToString("\n")),
            page(listOf("B", "¥20", "Paid", "C", "¥20", "Paid").joinToString("\n")),
        )
        var tIdx = 0
        val twoLineOutcome = UiListCollector.collect(
            maxPages = 2,
            readPage = { _ -> twoLineRepeated[tIdx++] },
            scrollDownAndSettle = { _ -> scrollOk() },
        )
        assertTrue(twoLineOutcome.ok)
        assertEquals(3, Regex("¥20").findAll(twoLineOutcome.text).count())
        assertEquals(3, Regex("Paid").findAll(twoLineOutcome.text).count())
        assertTrue(twoLineOutcome.text.contains("C"))

        // R4-05: unusable remaining capacity (5999/6000) reports char_limit immediately.
        val exhaustedAcc = FloatingLongCaptureLogic.TextPageAccumulator(maxChars = 10, preserveRepeatedLines = true)
        val e1 = exhaustedAcc.appendPage("123456789")
        assertFalse(e1.reachedLimit)
        val e2 = exhaustedAcc.appendPage("X")
        assertTrue(e2.reachedLimit)
        assertEquals(0, e2.addedLines)

        // R4-02: staged stabilizer does not mutate state until commit, and atomic commit gate respects cancel.
        val stabilizer = UiSnapshotRefStabilizer()
        val sampleNode = ClawAccessibilityService.SnapshotNode(
            id = 0,
            className = "TextView",
            text = "Row",
            desc = "",
            bounds = android.graphics.Rect().apply {
                left = 0
                top = 0
                right = 100
                bottom = 50
            },
            clickable = false,
            editable = false,
            scrollable = false,
            checked = false,
        )
        val staged1 = stabilizer.stage("com.example.shop", listOf(sampleNode))
        assertEquals(1, staged1.assigned.first().id)
        val staged2 = stabilizer.stage("com.example.shop", listOf(sampleNode.copy(text = "Other")))
        assertEquals(1, staged2.assigned.first().id)
        stabilizer.commit(staged1)
        val staged3 = stabilizer.stage("com.example.shop", listOf(sampleNode.copy(text = "Other")))
        assertEquals(2, staged3.assigned.first().id)

        val flag = UiListCollector.registerCancellation("op-atomic-commit")
        var didCommit = false
        assertTrue(UiListCollector.tryCommitIfNotCancelled(flag) { didCommit = true })
        assertTrue(didCommit)
        UiListCollector.requestCancel("op-atomic-commit")
        var didSecondCommit = false
        assertFalse(UiListCollector.tryCommitIfNotCancelled(flag) { didSecondCommit = true })
        assertFalse(didSecondCommit)
        UiListCollector.clearCancellation("op-atomic-commit", flag)

        // R5-04: sticky 2-line header + repeated 2-line order details preserve all 3 prices and statuses.
        val headerTwoLineRepeated = listOf(
            page(listOf("Orders", "All", "A", "¥20", "Paid", "B", "¥20", "Paid").joinToString("\n")),
            page(listOf("Orders", "All", "B", "¥20", "Paid", "C", "¥20", "Paid").joinToString("\n")),
        )
        var hIdx = 0
        val headerTwoLineOutcome = UiListCollector.collect(
            maxPages = 2,
            readPage = { _ -> headerTwoLineRepeated[hIdx++] },
            scrollDownAndSettle = { _ -> scrollOk() },
        )
        assertTrue(headerTwoLineOutcome.ok)
        assertEquals(3, Regex("¥20").findAll(headerTwoLineOutcome.text).count())
        assertEquals(3, Regex("Paid").findAll(headerTwoLineOutcome.text).count())
        assertTrue(headerTwoLineOutcome.text.contains("C"))

        // R5-06: partial surrogate-safe clipping still marks reachedLimit=true.
        val surrogateAcc = FloatingLongCaptureLogic.TextPageAccumulator(maxChars = 10, preserveRepeatedLines = true)
        surrogateAcc.appendPage("1234567")
        val partialClip = surrogateAcc.appendPage("X\uD83D\uDE00")
        assertTrue(partialClip.reachedLimit)
        assertEquals(9, partialClip.totalChars)

        // R6-05: 2-line sticky header + repeated 2-line order details + 1-line sticky footer.
        val headerFooterRepeated = listOf(
            page(listOf("Orders", "All", "A", "¥20", "Paid", "B", "¥20", "Paid", "Home").joinToString("\n")),
            page(listOf("Orders", "All", "B", "¥20", "Paid", "C", "¥20", "Paid", "Home").joinToString("\n")),
        )
        var hfIdx = 0
        val hfOutcome = UiListCollector.collect(
            maxPages = 2,
            readPage = { _ -> headerFooterRepeated[hfIdx++] },
            scrollDownAndSettle = { _ -> scrollOk() },
        )
        assertTrue(hfOutcome.ok)
        assertEquals(3, Regex("¥20").findAll(hfOutcome.text).count())
        assertEquals(3, Regex("Paid").findAll(hfOutcome.text).count())
        assertTrue(hfOutcome.text.contains("C"))
        assertFalse(hfOutcome.text.contains("Home"))

        // R6-02: payment cue in contentDescription is detected even when text is different.
        val descPayNode = ClawAccessibilityService.SnapshotNode(
            id = 1,
            className = "Button",
            text = "Continue",
            desc = "确认支付",
            bounds = android.graphics.Rect().apply {
                left = 0
                top = 1800
                right = 1080
                bottom = 2100
            },
            clickable = true,
            editable = false,
            scrollable = false,
            checked = false,
        )
        assertEquals("确认支付", IrreversibleActionGuard.detectPaymentSheet(listOf(descPayNode), 2400))

        // R6-04 + R7-03 + R7-08: split-screen bounds use pure Rect fields and reject disjoint windows.
        val upperHalf = android.graphics.Rect().apply {
            left = 0
            top = 0
            right = 1080
            bottom = 1200
        }
        val safeSwipe = AccessibilityCollectRunner.computeSafeWindowSwipe(upperHalf)
        assertTrue(safeSwipe != null && safeSwipe.startY < 1200f && safeSwipe.endY > 0f)
        val screen = android.graphics.Rect().apply {
            left = 0
            top = 0
            right = 1080
            bottom = 2400
        }
        val disjoint = android.graphics.Rect().apply {
            left = 0
            top = 2500
            right = 1080
            bottom = 3700
        }
        assertNull(AccessibilityCollectRunner.intersectRectFields(disjoint, screen))
        assertNull(AccessibilityCollectRunner.computeSafeWindowSwipe(0, 0, 1080, 150))

        // R7-01: contextual payment cue hidden behind non-empty text in contentDescription.
        val amountNode = ClawAccessibilityService.SnapshotNode(
            id = 1,
            className = "TextView",
            text = "¥99.00",
            desc = "",
            bounds = android.graphics.Rect().apply {
                left = 0
                top = 1200
                right = 400
                bottom = 1300
            },
            clickable = false,
            editable = false,
            scrollable = false,
            checked = false,
        )
        val methodDescNode = ClawAccessibilityService.SnapshotNode(
            id = 2,
            className = "TextView",
            text = "Continue",
            desc = "支付方式",
            bounds = android.graphics.Rect().apply {
                left = 0
                top = 1500
                right = 600
                bottom = 1600
            },
            clickable = false,
            editable = false,
            scrollable = false,
            checked = false,
        )
        assertEquals(
            "payment sheet with amount",
            IrreversibleActionGuard.detectPaymentSheet(listOf(amountNode, methodDescNode), 2400),
        )

        // R7-04: non-overlapping order pages with repeated price/status keep all 4 prices and statuses.
        val nonOverlappingOrders = listOf(
            page(listOf("A", "¥20", "Paid", "B", "¥20", "Paid").joinToString("\n")),
            page(listOf("C", "¥20", "Paid", "D", "¥20", "Paid").joinToString("\n")),
        )
        var noIdx = 0
        val noOutcome = UiListCollector.collect(
            maxPages = 2,
            readPage = { _ -> nonOverlappingOrders[noIdx++] },
            scrollDownAndSettle = { _ -> scrollOk() },
        )
        assertTrue(noOutcome.ok)
        assertEquals(4, Regex("¥20").findAll(noOutcome.text).count())
        assertEquals(4, Regex("Paid").findAll(noOutcome.text).count())

        // R8-01: split currency/amount row with alternate description on currency still detects payment & generic 确认.
        fun makeNode(id: Int, text: String, desc: String, l: Int, t: Int, r: Int, b: Int, clickable: Boolean = false) =
            ClawAccessibilityService.SnapshotNode(
                id = id,
                className = if (clickable) "Button" else "TextView",
                text = text,
                desc = desc,
                bounds = android.graphics.Rect().apply {
                    left = l; top = t; right = r; bottom = b
                },
                clickable = clickable,
                editable = false,
                scrollable = false,
                checked = false,
            )
        val currency = makeNode(1, "¥", "人民币", 100, 1200, 150, 1280)
        val price = makeNode(2, "99.00", "", 160, 1200, 320, 1280)
        val method = makeNode(3, "支付方式", "", 100, 1500, 400, 1580)
        val confirm = makeNode(4, "确认", "", 100, 1900, 980, 2050, clickable = true)
        val splitSheet = listOf(currency, price, method, confirm)
        assertEquals(
            "payment sheet with amount",
            IrreversibleActionGuard.detectPaymentSheet(splitSheet, 2400),
        )
        assertEquals(
            IrreversibleCategory.PAY,
            IrreversibleActionGuard.classifyClick(splitSheet, confirm, null, null, null, 1080, 2400)?.category,
        )

        // R8-02: payment cue in contentDescription triggers PAY confirmation on click.
        assertEquals(
            IrreversibleCategory.PAY,
            IrreversibleActionGuard.classifyClick(listOf(descPayNode), descPayNode, null, null, null, 1080, 2400)?.category,
        )

        // R9-01: total label in description still triggers PAY confirmation for generic 确认.
        val payableDesc = makeNode(1, "99.00", "应付99.00", 100, 1200, 320, 1280)
        val payMethod = makeNode(2, "支付方式", "", 100, 1500, 400, 1580)
        val genericConfirm = makeNode(3, "确认", "", 100, 1900, 980, 2050, clickable = true)
        val r9Sheet = listOf(payableDesc, payMethod, genericConfirm)
        assertEquals(
            "payment sheet with amount",
            IrreversibleActionGuard.detectPaymentSheet(r9Sheet, 2400),
        )
        assertEquals(
            IrreversibleCategory.PAY,
            IrreversibleActionGuard.classifyClick(r9Sheet, genericConfirm, null, null, null, 1080, 2400)?.category,
        )

        // R9-02: explicit PAY in contentDescription wins over earlier SUBMIT in text.
        val submitPay = makeNode(1, "提交", "确认支付", 100, 1900, 980, 2050, clickable = true)
        val submitPayHit = IrreversibleActionGuard.classifyClick(listOf(submitPay), submitPay, null, null, null, 1080, 2400)
        assertEquals(IrreversibleCategory.PAY, submitPayHit?.category)
        assertEquals("确认支付", submitPayHit?.targetLabel)

        // R10-01: keypad DELETE description must not override contextual PAY for generic 确认.
        val keypadDel = makeNode(4, "⌫", "删除", 800, 1600, 1000, 1750, clickable = true)
        val r10Sheet = r9Sheet + keypadDel
        assertEquals(
            IrreversibleCategory.PAY,
            IrreversibleActionGuard.classifyClick(r10Sheet, genericConfirm, null, null, null, 1080, 2400)?.category,
        )

        // R10-02: PAY resourceId wins over non-PAY description match.
        val resPay = makeNode(1, "Continue", "提交", 100, 1900, 980, 2050, clickable = true)
            .copy(resourceId = "com.shop:id/btn_pay")
        assertEquals(
            IrreversibleCategory.PAY,
            IrreversibleActionGuard.classifyClick(listOf(resPay), resPay, null, null, null, 1080, 2400)?.category,
        )

        // R11-01: PAY in second child wins over SUBMIT in first child of a clickable container.
        val container = makeNode(1, "", "", 100, 1800, 980, 2100, clickable = true)
        val child1 = makeNode(2, "Continue", "提交", 120, 1850, 400, 1950)
        val child2 = makeNode(3, "确认支付", "", 420, 1850, 900, 1950)
        val containerHit = IrreversibleActionGuard.classifyClick(
            listOf(container, child1, child2), container, null, null, null, 1080, 2400,
        )
        assertEquals(IrreversibleCategory.PAY, containerHit?.category)
        assertEquals("确认支付", containerHit?.targetLabel)

        // R11-02: incidental ORDER_CONTEXT in secondary desc does not suppress cashier + amount.
        val cashier = makeNode(1, "收银台", "", 100, 800, 400, 900)
        val paidAmt = makeNode(2, "实付 ¥89.00", "", 100, 1200, 500, 1300)
        val payConfirm = makeNode(3, "确认", "", 100, 1900, 980, 2050, clickable = true)
        val addedCartDesc = makeNode(4, "商品", "已加入购物车", 100, 1500, 500, 1600)
        val cashierSheet = listOf(cashier, paidAmt, payConfirm, addedCartDesc)
        assertEquals(
            "payment sheet with amount",
            IrreversibleActionGuard.detectPaymentSheet(cashierSheet, 2400),
        )
        assertEquals(
            IrreversibleCategory.PAY,
            IrreversibleActionGuard.classifyClick(cashierSheet, payConfirm, null, null, null, 1080, 2400)?.category,
        )
        // R12-01: PAY rawTextQuery wins over non-PAY secondary description.
        val tapToPay = makeNode(1, "Tap to Pay Now", "Submit", 100, 1900, 980, 2050, clickable = true)
        val payQueryHit = IrreversibleActionGuard.classifyClick(
            listOf(tapToPay), tapToPay, null, null, "Pay Now", 1080, 2400,
        )
        assertEquals(IrreversibleCategory.PAY, payQueryHit?.category)
        assertEquals("Pay Now", payQueryHit?.targetLabel)

        // R13-01: actual payment row label wins over mismatched PAY rawTextQuery on unlabeled coordinate tap.
        val unlabeledBtn = makeNode(1, "", "", 700, 1900, 980, 2050, clickable = true)
        val payRowLabel = makeNode(2, "Pay ¥500", "", 100, 1920, 500, 2030)
        val rowPrecedenceHit = IrreversibleActionGuard.classifyClick(
            listOf(unlabeledBtn, payRowLabel), null, 800, 1975, "Pay ¥9", 1080, 2400,
        )
        assertEquals(IrreversibleCategory.PAY, rowPrecedenceHit?.category)
        assertEquals("Pay ¥500", rowPrecedenceHit?.targetLabel)

        // R14-01: earlier SUBMIT row label or primary text does not hide PAY in row.
        val submitRowLabel = makeNode(3, "Submit", "", 10, 1920, 90, 2030)
        val rowPayOverSubmit = IrreversibleActionGuard.classifyClick(
            listOf(unlabeledBtn, submitRowLabel, payRowLabel), null, 800, 1975, "Pay ¥9", 1080, 2400,
        )
        assertEquals(IrreversibleCategory.PAY, rowPayOverSubmit?.category)
        assertEquals("Pay ¥500", rowPayOverSubmit?.targetLabel)

        val payRowDesc = makeNode(4, "Info", "Pay ¥500", 100, 1920, 500, 2030)
        val rowDescHit = IrreversibleActionGuard.classifyClick(
            listOf(unlabeledBtn, payRowDesc), null, 800, 1975, "Pay ¥9", 1080, 2400,
        )
        assertEquals(IrreversibleCategory.PAY, rowDescHit?.category)
        assertEquals("Pay ¥500", rowDescHit?.targetLabel)
    }
}
