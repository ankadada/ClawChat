package com.anka.clawbot

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class AccessibilityInteractionGuardTest {

    @Test
    fun windowContentGenerationsAdvancesMonotonicallyAcrossEvictions() {
        val tracker = WindowContentGenerations(capacity = 2)
        val g1 = tracker.current(10)
        val g2 = tracker.advance(10)
        assertTrue(g2 > g1)
        tracker.advance(20)
        // Inserting window 30 evicts window 10; querying window 10 again must assign a newer generation.
        tracker.advance(30)
        val g1Again = tracker.current(10)
        assertTrue(g1Again > g2)
    }

    @Test
    fun snapshotFreshnessPolicyDetectsPackageWindowGenerationAndAgeStaleness() {
        val meta = SnapshotMeta(
            packageName = "com.netease.cloudmusic",
            windowId = 7,
            generation = 4L,
            capturedAtMs = 10_000L,
        )

        assertTrue(
            SnapshotFreshnessPolicy.check(
                meta = meta,
                currentPackage = "com.netease.cloudmusic",
                currentWindowId = 7,
                currentGeneration = 4L,
                nowMs = 15_000L,
            ).fresh,
        )

        val pkgChanged = SnapshotFreshnessPolicy.check(
            meta = meta,
            currentPackage = "com.tencent.mm",
            currentWindowId = 7,
            currentGeneration = 4L,
            nowMs = 15_000L,
        )
        assertFalse(pkgChanged.fresh)
        assertTrue(pkgChanged.reason!!.contains("Foreground app changed"))

        val winChanged = SnapshotFreshnessPolicy.check(
            meta = meta,
            currentPackage = "com.netease.cloudmusic",
            currentWindowId = 8,
            currentGeneration = 4L,
            nowMs = 15_000L,
        )
        assertFalse(winChanged.fresh)
        assertTrue(winChanged.reason!!.contains("Active window changed"))

        val genChanged = SnapshotFreshnessPolicy.check(
            meta = meta,
            currentPackage = "com.netease.cloudmusic",
            currentWindowId = 7,
            currentGeneration = 5L,
            nowMs = 15_000L,
        )
        assertFalse(genChanged.fresh)
        assertTrue(genChanged.reason!!.contains("Screen content updated"))

        val expired = SnapshotFreshnessPolicy.check(
            meta = meta,
            currentPackage = "com.netease.cloudmusic",
            currentWindowId = 7,
            currentGeneration = 4L,
            nowMs = 50_000L,
        )
        assertFalse(expired.fresh)
        assertTrue(expired.reason!!.contains("expired"))
    }

    @Test
    fun textEditPlannerSupportsReplaceAppendInsertAndFailsClosedOnPasswords() {
        val replaced = TextEditPlanner.compute("replace", "old", "new", 0, 3, false)
        assertEquals("new", replaced?.text)
        assertEquals(3, replaced?.cursor)

        val appended = TextEditPlanner.compute("append", "周杰伦", " 晴天", 0, 0, false)
        assertEquals("周杰伦 晴天", appended?.text)
        assertEquals(6, appended?.cursor)

        val inserted = TextEditPlanner.compute("insert", "hello world", "Claw ", 6, 6, false)
        assertEquals("hello Claw world", inserted?.text)
        assertEquals(11, inserted?.cursor)

        val replacedSelection = TextEditPlanner.compute("insert", "hello world", "Claw", 6, 11, false)
        assertEquals("hello Claw", replacedSelection?.text)
        assertEquals(10, replacedSelection?.cursor)

        val insertNoCaret = TextEditPlanner.compute("insert", "abc", "def", -1, -1, false)
        assertNotNull(insertNoCaret)
        assertEquals("abcdef", insertNoCaret!!.text)

        assertNull(TextEditPlanner.compute("replace", "", "secret", 0, 0, isPassword = true))
        assertNull(TextEditPlanner.compute("unknown_mode", "abc", "def", 0, 0, false))
    }
}
