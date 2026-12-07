package com.anka.clawbot

import android.graphics.Rect
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class UiScreenDiffTest {

    private fun rect(l: Int, t: Int, r: Int, b: Int) = Rect().apply {
        left = l
        top = t
        right = r
        bottom = b
    }

    private fun node(
        id: Int,
        text: String,
        className: String = "TextView",
        l: Int = 40,
        t: Int = 200,
        r: Int = 900,
        b: Int = 300,
        editable: Boolean = false,
        checked: Boolean = false,
        resourceId: String = "",
    ) = ClawAccessibilityService.SnapshotNode(
        id = id,
        className = className,
        text = text,
        desc = "",
        bounds = rect(l, t, r, b),
        clickable = true,
        editable = editable,
        scrollable = false,
        checked = checked,
        resourceId = resourceId,
    )

    @Test
    fun refStabilizerKeepsIdsAcrossScrollAndTextEditAndResetsOnAppSwitch() {
        val stabilizer = UiSnapshotRefStabilizer()
        val frame1 = stabilizer.assign(
            packageName = "com.netease.cloudmusic",
            rawNodes = listOf(
                node(1, "", className = "EditText", t = 100, b = 180, editable = true, resourceId = "app:id/search"),
                node(2, "晴天", t = 400, b = 500),
                node(3, "七里香", t = 520, b = 620),
            ),
            sessionKey = "s1",
        )
        assertEquals(listOf(1, 2, 3), frame1.map { it.id })

        // Typed text in search box + scrolled list up by 120px + new item at bottom.
        val frame2 = stabilizer.assign(
            packageName = "com.netease.cloudmusic",
            rawNodes = listOf(
                node(1, "周杰伦", className = "EditText", t = 100, b = 180, editable = true, resourceId = "app:id/search"),
                node(2, "晴天", t = 280, b = 380),
                node(3, "七里香", t = 400, b = 500),
                node(4, "稻香", t = 520, b = 620),
            ),
            sessionKey = "s1",
        )
        assertEquals(listOf(1, 2, 3, 4), frame2.map { it.id })

        // Switching foreground package resets IDs cleanly back to 1..N.
        val otherApp = stabilizer.assign(
            packageName = "com.android.settings",
            rawNodes = listOf(node(99, "Wi-Fi", t = 200, b = 300)),
            sessionKey = "s1",
        )
        assertEquals(listOf(1), otherApp.map { it.id })
    }

    @Test
    fun screenDiffComputesUnchangedDeltaWithScrollShiftAndFullFallback() {
        val n1 = node(1, "标题栏", t = 80, b = 160)
        val n2 = node(2, "歌曲A", t = 400, b = 500)
        val n3 = node(3, "歌曲B", t = 600, b = 700)
        val n4 = node(4, "歌曲C", t = 800, b = 900)
        val n5 = node(5, "歌曲D", t = 1000, b = 1100)
        val baseNodes = listOf(n1, n2, n3, n4, n5)
        val baseline = DeliveredDumpBaseline(
            packageName = "com.netease.cloudmusic",
            sessionKey = "s1",
            nodes = baseNodes,
            screenWidth = 1080,
            screenHeight = 2400,
            capturedAtMs = 10_000L,
        )

        // Identical screen -> unchanged.
        val same = UiScreenDiff.compute(
            prev = baseline,
            curPackage = "com.netease.cloudmusic",
            curSessionKey = "s1",
            curNodes = baseNodes,
            screenWidth = 1080,
            screenHeight = 2400,
            nowMs = 12_000L,
        )
        assertEquals(UiScreenDiff.MODE_UNCHANGED, same.mode)
        assertEquals(5, same.unchangedCount)

        // Scroll up by 200px: n2, n3, n4 move together by -200px (counted unchanged!), n5 removed, n6 added.
        val scrolledNodes = listOf(
            n1,
            node(2, "歌曲A", t = 200, b = 300),
            node(3, "歌曲B", t = 400, b = 500),
            node(4, "歌曲C", t = 600, b = 700),
            node(6, "歌曲E", t = 800, b = 900),
        )
        val delta = UiScreenDiff.compute(
            prev = baseline,
            curPackage = "com.netease.cloudmusic",
            curSessionKey = "s1",
            curNodes = scrolledNodes,
            screenWidth = 1080,
            screenHeight = 2400,
            nowMs = 15_000L,
        )
        assertEquals(UiScreenDiff.MODE_DELTA, delta.mode)
        assertEquals(-200, delta.shiftY)
        assertEquals(listOf(6), delta.added.map { it.id })
        assertEquals(listOf(5), delta.removed.map { it.id })
        assertTrue(delta.changed.isEmpty())
        assertEquals(4, delta.unchangedCount)

        // Force full or expired baseline (>60s) or session switch -> full.
        val expired = UiScreenDiff.compute(
            prev = baseline,
            curPackage = "com.netease.cloudmusic",
            curSessionKey = "s1",
            curNodes = baseNodes,
            screenWidth = 1080,
            screenHeight = 2400,
            nowMs = 80_000L,
        )
        assertEquals(UiScreenDiff.MODE_FULL, expired.mode)

        val diffSession = UiScreenDiff.compute(
            prev = baseline,
            curPackage = "com.netease.cloudmusic",
            curSessionKey = "s2",
            curNodes = baseNodes,
            screenWidth = 1080,
            screenHeight = 2400,
            nowMs = 12_000L,
        )
        assertEquals(UiScreenDiff.MODE_FULL, diffSession.mode)
    }

    @Test
    fun changedNodeMapEmitsPrevDescWithoutPrevTextWhenOnlyDescChanges() {
        val before = ClawAccessibilityService.SnapshotNode(
            id = 5,
            className = "ImageButton",
            text = "",
            desc = "播放",
            bounds = rect(480, 2000, 600, 2120),
            clickable = true,
            editable = false,
            scrollable = false,
            checked = false,
        )
        val after = before.copy(desc = "暂停")
        val changed = ChangedSnapshotNode(
            before = before,
            after = after,
            textChanged = true,
            stateChanged = false,
            movedIndependently = false,
        )
        val map = changed.toMap()
        assertEquals("播放", map["prevDesc"])
        assertEquals(false, map.containsKey("prevText"))
    }
}
