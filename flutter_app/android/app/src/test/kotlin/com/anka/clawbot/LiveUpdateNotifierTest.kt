package com.anka.clawbot

import android.app.NotificationManager
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class LiveUpdateNotifierTest {
    @Test
    fun chipLabelsAreWordSafeAndAtMostSixChars() {
        val expected = mapOf(
            LiveUpdatePhase.RUNNING to "Run",
            LiveUpdatePhase.WAITING to "Wait",
            LiveUpdatePhase.APPROVAL to "Ask",
            LiveUpdatePhase.DONE to "Done",
            LiveUpdatePhase.FAILED to "Fail",
        )
        for ((phase, label) in expected) {
            val actual = LiveUpdateNotifier.chipLabelFor(phase)
            assertEquals(label, actual)
            assertTrue("chip '$actual' exceeds 6 chars", actual.length <= LiveUpdateNotifier.MAX_CHIP_LENGTH)
            assertFalse("chip must not contain spaces", actual.contains(' '))
        }
    }

    @Test
    fun lockscreenRedactionHidesSessionTitlePreviewAndToolName() {
        val sensitive = LiveUpdatePayload(
            sessionId = "s-secret",
            sessionTitle = "Salary Negotiation 2026",
            status = "tooling",
            preview = "Checking private token sk-secret-12345 in /etc/hosts",
            toolName = "bash",
            needsApproval = true,
        )

        val lockedCopy = LiveUpdateNotifier.buildDisplayCopy(sensitive, isDeviceLocked = true)
        assertTrue(lockedCopy.redacted)
        assertEquals("ClawChat", lockedCopy.title)
        assertEquals("Ask", lockedCopy.chip)
        assertFalse(lockedCopy.title.contains("Salary"))
        assertFalse(lockedCopy.text.contains("sk-secret-12345"))
        assertFalse(lockedCopy.text.contains("bash"))

        val lockedFocusJson = LiveUpdateNotifier.buildSafeHyperOsFocusParam(sensitive)
        assertFalse(lockedFocusJson.contains("Salary"))
        assertFalse(lockedFocusJson.contains("sk-secret-12345"))
        assertFalse(lockedFocusJson.contains("bash"))
        assertTrue(lockedFocusJson.contains("\"ticker\":\"Ask\""))

        val unlockedCopy = LiveUpdateNotifier.buildDisplayCopy(sensitive, isDeviceLocked = false)
        assertFalse(unlockedCopy.redacted)
        assertEquals("Salary Negotiation 2026", unlockedCopy.title)
        assertTrue(unlockedCopy.text.contains("sk-secret-12345"))
    }

    @Test
    fun decoratingTerminalNotificationDoesNotConsumeActiveToTerminalHold() {
        val tracker = LiveUpdateTransitionTracker(holdMs = 1_500L)

        // Simulates decorateSessionBuilder while active, followed by decorating
        // the terminal notification BEFORE transitionToTerminalWithHold runs.
        tracker.recordActivePhase("s-hold", LiveUpdatePhase.RUNNING)
        tracker.recordActivePhase("s-hold", LiveUpdatePhase.DONE)
        val decision = tracker.onTransition("s-hold", LiveUpdatePhase.DONE, 5_000L)

        assertTrue(decision.shouldHold)
        assertEquals(1_500L, decision.holdDurationMs)
        assertEquals(1_500L, tracker.remainingHoldMs("s-hold", 5_000L))
    }

    @Test
    fun transitionHoldAppliesOnlyForActiveToTerminalTransitions() {
        val tracker = LiveUpdateTransitionTracker(holdMs = 1_500L)

        val start = tracker.onTransition("s1", LiveUpdatePhase.RUNNING, 1_000L)
        assertFalse(start.shouldHold)

        val done = tracker.onTransition("s1", LiveUpdatePhase.DONE, 2_000L)
        assertTrue(done.shouldHold)
        assertEquals(1_500L, done.holdDurationMs)
        assertEquals(1_000L, tracker.remainingHoldMs("s1", 2_500L))
        assertEquals(0L, tracker.remainingHoldMs("s1", 3_600L))

        // Repeated terminal state does not re-trigger hold.
        val repeatedDone = tracker.onTransition("s1", LiveUpdatePhase.DONE, 3_700L)
        assertFalse(repeatedDone.shouldHold)

        // Starting a new run clears hold; failing afterwards triggers 1.5s hold.
        tracker.onTransition("s1", LiveUpdatePhase.RUNNING, 4_000L)
        assertEquals(0L, tracker.remainingHoldMs("s1", 4_100L))
        val failed = tracker.onTransition("s1", LiveUpdatePhase.FAILED, 5_000L)
        assertTrue(failed.shouldHold)
        assertEquals(1_500L, failed.holdDurationMs)
    }

    @Test
    fun computeLiveStatusReportsAndroid16HyperOsAndAllFourChannels() {
        val channels = listOf(
            ChannelDiagnosticInput("status", NotificationChannelSpec.STATUS_ID, "运行状态", true, NotificationManager.IMPORTANCE_LOW),
            ChannelDiagnosticInput("approval", NotificationChannelSpec.APPROVAL_ID, "待确认操作", true, NotificationManager.IMPORTANCE_HIGH),
            ChannelDiagnosticInput("completion", NotificationChannelSpec.COMPLETION_ID, "完成提醒", true, NotificationManager.IMPORTANCE_HIGH),
            ChannelDiagnosticInput("failure", NotificationChannelSpec.FAILURE_ID, "异常提醒", true, NotificationManager.IMPORTANCE_HIGH),
        )

        val a16Pending = LiveUpdateNotifier.computeLiveStatus(
            sdkInt = 36,
            postNotificationsGranted = true,
            notificationsEnabled = true,
            canScheduleExactAlarms = true,
            channels = channels,
            canPostPromotedNotifications = false,
            manufacturer = "Google",
            brand = "google",
            hyperOsVersion = null,
        )
        assertEquals(true, a16Pending["android16Supported"])
        assertEquals(false, a16Pending["promotedLiveUpdatesAllowed"])
        assertEquals("android16_live_updates", a16Pending["oemGuideType"])
        assertEquals(true, a16Pending["overallReady"])
        @Suppress("UNCHECKED_CAST")
        val reportedChannels = a16Pending["channels"] as List<Map<String, Any?>>
        assertEquals(4, reportedChannels.size)

        val hyperOs = LiveUpdateNotifier.computeLiveStatus(
            sdkInt = 35,
            postNotificationsGranted = true,
            notificationsEnabled = true,
            canScheduleExactAlarms = false,
            channels = channels,
            canPostPromotedNotifications = false,
            manufacturer = "Xiaomi",
            brand = "Redmi",
            hyperOsVersion = "OS2.0.10",
        )
        assertEquals(true, hyperOs["isHyperOs"])
        assertEquals("hyperos_focus", hyperOs["oemGuideType"])
        assertEquals(false, hyperOs["android16Supported"])
    }

    @Test
    fun errorSummaryDetectionSplitsFailureFromCompletion() {
        assertTrue(LiveUpdateNotifier.isErrorSummary("任务出错：网络中断"))
        assertTrue(LiveUpdateNotifier.isErrorSummary("任务失败：工具超时"))
        assertFalse(LiveUpdateNotifier.isErrorSummary("已完成代码修改并通过测试"))
    }

    @Test
    fun approvalAndTakeoverStatusesMapToApprovalPhaseEvenWithoutToolCard() {
        for (status in listOf("approval", "takeover", "ask", "APPROVAL")) {
            assertEquals(
                LiveUpdatePhase.APPROVAL,
                LiveUpdateNotifier.phaseFor(status, needsApproval = false),
            )
            val copy = LiveUpdateNotifier.buildDisplayCopy(
                LiveUpdatePayload(
                    sessionId = "s-takeover",
                    sessionTitle = "Private Bank Session",
                    status = status,
                    preview = "Sensitive OTP prompt",
                    needsApproval = false,
                ),
                isDeviceLocked = true,
            )
            assertEquals("Ask", copy.chip)
            assertTrue(copy.redacted)
            assertFalse(copy.title.contains("Bank"))
            assertFalse(copy.text.contains("OTP"))
        }

        val publicApproval = NotificationPrivacy.sessionStatus("approval")
        assertEquals("ClawChat", publicApproval.title)
        assertEquals("有操作等待确认，请在应用内查看", publicApproval.text)
    }
}
