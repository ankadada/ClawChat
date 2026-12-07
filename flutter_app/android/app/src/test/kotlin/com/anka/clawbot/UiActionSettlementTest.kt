package com.anka.clawbot

import android.graphics.Rect
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class UiActionSettlementTest {

    private fun rect(l: Int, t: Int, r: Int, b: Int) = Rect().apply {
        left = l
        top = t
        right = r
        bottom = b
    }

    private fun state(pkg: String, winId: Int, vararg labels: String): UiLightTreeState {
        val nodes = labels.mapIndexed { idx, label ->
            ClawAccessibilityService.SnapshotNode(
                id = idx + 1,
                className = "TextView",
                text = label,
                desc = "",
                bounds = rect(0, idx * 100, 500, idx * 100 + 80),
                clickable = true,
                editable = false,
                scrollable = false,
                checked = false,
            )
        }
        return UiLightTreeState.fromSnapshot(pkg, winId, nodes)
    }

    @Test
    fun settlesImmediatelyWhenTreeChangesAndEventsQuiet() {
        var clock = 1000L
        val before = state("com.netease.cloudmusic", 1, "搜索", "发现")
        val after = state("com.netease.cloudmusic", 1, "搜索结果", "晴天 - 周杰伦")
        var events = 5L
        var lastEvent = 1000L

        val outcome = UiActionSettlement.awaitSettled(
            before = before,
            eventCountBefore = 5L,
            nowMs = { clock },
            sleepMs = { dt ->
                clock += dt
                if (clock >= 1100L && events == 5L) {
                    events = 7L
                    lastEvent = 1100L
                }
            },
            readTree = { if (clock >= 1100L) after else before },
            readEventCount = { events },
            readLastEventAtMs = { lastEvent },
        )

        assertTrue(outcome.settled)
        assertTrue("Expected fast settle < 600ms, got ${outcome.waitedMs}", outcome.waitedMs <= 600L)
        val effect = UiActionEffectAnalyzer.analyze(before, outcome)
        assertEquals(UiEffect.DONE, effect.effect)
        assertFalse(effect.treeBlind)
        assertNull(effect.limitNotice)
    }

    @Test
    fun fastFailsOnDeadTapWhenZeroEventsAndNoTreeChange() {
        var clock = 5000L
        val before = state("com.app", 1, "按钮A", "按钮B")

        val outcome = UiActionSettlement.awaitSettled(
            before = before,
            eventCountBefore = 10L,
            nowMs = { clock },
            sleepMs = { dt -> clock += dt },
            readTree = { before },
            readEventCount = { 10L },
            readLastEventAtMs = { 4000L },
        )

        assertTrue(outcome.settled)
        assertEquals(UiActionSettlement.NO_EVENT_CAP_MS, outcome.waitedMs)
        val effect = UiActionEffectAnalyzer.analyze(before, outcome)
        assertEquals(UiEffect.NO_EFFECT, effect.effect)
        assertFalse(effect.treeBlind)
    }

    @Test
    fun exitsEarlyOnTreeBlindCanvasAndDetectsPlaceChanged() {
        var clock = 2000L
        val blind = state("com.game.canvas", 1)

        val outcome = UiActionSettlement.awaitSettled(
            before = blind,
            eventCountBefore = 1L,
            nowMs = { clock },
            sleepMs = { dt -> clock += dt },
            readTree = { blind },
            readEventCount = { 2L },
            readLastEventAtMs = { 1500L },
        )
        assertTrue(outcome.settled)
        assertTrue(outcome.waitedMs <= 550L)
        val blindEffect = UiActionEffectAnalyzer.analyze(blind, outcome)
        assertTrue(blindEffect.treeBlind)

        val otherApp = state("com.tencent.mm", 2, "微信", "通讯录")
        val movedEffect = UiActionEffectAnalyzer.analyze(
            blind,
            UiSettleOutcome(otherApp, settled = true, waitedMs = 300L, eventsObserved = 3L),
        )
        assertEquals(UiEffect.PLACE_CHANGED, movedEffect.effect)
    }

    @Test
    fun limitNoticeDetectorFindsOnlyNewShortNotices() {
        val before = listOf("首页", "今日次数已用完")
        // Already present before action -> ignored.
        assertNull(LimitNoticeDetector.findNewNotice(before, listOf("首页", "今日次数已用完")))

        // Newly appeared Chinese notice -> caught.
        val cn = LimitNoticeDetector.findNewNotice(listOf("首页"), listOf("首页", "操作过于频繁，请稍后再试"))
        assertEquals("操作过于频繁，请稍后再试", cn)

        // Newly appeared English notice -> caught.
        val en = LimitNoticeDetector.findNewNotice(listOf("Home"), listOf("Home", "You have reached your daily limit"))
        assertNotNull(en)

        // Long paragraph > 120 chars -> ignored.
        val longText = "操作过于频繁" + "说明".repeat(80)
        assertNull(LimitNoticeDetector.findNewNotice(emptyList(), listOf(longText)))
    }
}
