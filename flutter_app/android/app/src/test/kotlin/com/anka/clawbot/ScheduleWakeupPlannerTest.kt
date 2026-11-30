package com.anka.clawbot

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ScheduleWakeupPlannerTest {
    @Test
    fun decidesCancelNotifyAndFutureCorrectly() {
        val now = 1_700_000_000_000L
        assertEquals(ScheduleWakeupAction.CANCEL, ScheduleWakeupPlanner.decide(now, null))
        assertEquals(ScheduleWakeupAction.CANCEL, ScheduleWakeupPlanner.decide(now, 0L))
        assertEquals(ScheduleWakeupAction.CANCEL, ScheduleWakeupPlanner.decide(now, -100L))
        assertEquals(ScheduleWakeupAction.NOTIFY_DUE_NOW, ScheduleWakeupPlanner.decide(now, now))
        assertEquals(ScheduleWakeupAction.NOTIFY_DUE_NOW, ScheduleWakeupPlanner.decide(now, now - 5_000L))
        assertEquals(ScheduleWakeupAction.SCHEDULE_FUTURE, ScheduleWakeupPlanner.decide(now, now + 60_000L))
    }

    @Test
    fun scheduledTaskDueLockScreenCopyIsGeneric() {
        val copy = NotificationPrivacy.scheduledTaskDue()
        assertEquals("ClawChat", copy.title)
        assertTrue(copy.text.contains("定时任务"))
        assertFalse(copy.text.contains("会话"))
        assertFalse(copy.text.contains("http"))
    }
}
