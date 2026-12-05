package com.anka.clawbot

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NotificationHistoryBufferTest {

    @Test
    fun recordsFiltersPrunesByTtlAndBlocksSensitiveAndSelfPackages() {
        val buf = NotificationHistoryBuffer(maxEntries = 3, ttlMs = 60_000L)
        val t0 = 1_000_000L

        assertFalse(
            buf.record(
                NotificationHistoryBuffer.NotificationEntry(
                    id = "self",
                    packageName = "com.anka.clawbot",
                    appName = "ClawChat",
                    title = "Done",
                    text = "Task done",
                    postedAtMs = t0,
                ),
                nowMs = t0,
            ),
        )
        assertFalse(
            buf.record(
                NotificationHistoryBuffer.NotificationEntry(
                    id = "bank",
                    packageName = "com.eg.android.AlipayGphone",
                    appName = "支付宝",
                    title = "收款",
                    text = "验证码 123456",
                    postedAtMs = t0,
                ),
                nowMs = t0,
            ),
        )

        assertTrue(
            buf.record(
                NotificationHistoryBuffer.NotificationEntry(
                    id = "n1",
                    packageName = "com.cainiao.wireless",
                    appName = "菜鸟",
                    title = "包裹已到驿站",
                    text = "取件码 8-2-1042",
                    postedAtMs = t0,
                ),
                nowMs = t0,
            ),
        )
        assertTrue(
            buf.record(
                NotificationHistoryBuffer.NotificationEntry(
                    id = "n2",
                    packageName = "com.tencent.mm",
                    appName = "微信",
                    title = "张三",
                    text = "晚上7点开会",
                    postedAtMs = t0 + 10_000L,
                ),
                nowMs = t0 + 10_000L,
            ),
        )

        val byQuery = buf.query(query = "取件码", nowMs = t0 + 20_000L)
        assertEquals(1, byQuery.size)
        assertEquals("菜鸟", byQuery.first().appName)

        val byPkg = buf.query(packageName = "tencent.mm", nowMs = t0 + 20_000L)
        assertEquals(1, byPkg.size)
        assertEquals("张三", byPkg.first().title)

        // After TTL expires for n1 (> 60s), only n2 remains.
        val afterTtl = buf.query(nowMs = t0 + 65_000L)
        assertEquals(1, afterTtl.size)
        assertEquals("n2", afterTtl.first().id)
    }

    @Test
    fun evictsOldestWhenCapacityExceededAndClipsLongText() {
        val buf = NotificationHistoryBuffer(maxEntries = 2, ttlMs = 60_000L)
        val now = 2_000_000L
        val longBody = "A".repeat(300)
        for (i in 1..3) {
            buf.record(
                NotificationHistoryBuffer.NotificationEntry(
                    id = "id-$i",
                    packageName = "com.example.app",
                    appName = "App",
                    title = "Title $i",
                    text = longBody,
                    postedAtMs = now + i,
                ),
                nowMs = now + i,
            )
        }
        val items = buf.query(nowMs = now + 10)
        assertEquals(2, items.size)
        assertEquals("id-3", items[0].id)
        assertEquals("id-2", items[1].id)
        assertEquals(160, items[0].text.length)
    }

    @Test
    fun keepsNewestFirstOrderAndEvictsOldestWhenRecordedOutOfOrder() {
        val buf = NotificationHistoryBuffer(maxEntries = 2, ttlMs = 60_000L)
        val now = 3_000_000L
        buf.record(
            NotificationHistoryBuffer.NotificationEntry(
                id = "mid",
                packageName = "com.example.app",
                appName = "App",
                title = "Mid",
                text = "Middle",
                postedAtMs = now + 200L,
            ),
            nowMs = now + 500L,
        )
        buf.record(
            NotificationHistoryBuffer.NotificationEntry(
                id = "newest",
                packageName = "com.example.app",
                appName = "App",
                title = "Newest",
                text = "Latest",
                postedAtMs = now + 400L,
            ),
            nowMs = now + 500L,
        )
        buf.record(
            NotificationHistoryBuffer.NotificationEntry(
                id = "oldest",
                packageName = "com.example.app",
                appName = "App",
                title = "Oldest",
                text = "Earliest",
                postedAtMs = now + 100L,
            ),
            nowMs = now + 500L,
        )
        val items = buf.query(nowMs = now + 500L)
        assertEquals(listOf("newest", "mid"), items.map { it.id })
    }
}
