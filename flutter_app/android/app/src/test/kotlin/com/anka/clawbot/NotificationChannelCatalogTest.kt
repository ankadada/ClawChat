package com.anka.clawbot

import android.app.NotificationManager
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class NotificationChannelCatalogTest {
    @Test
    fun everyChannelIdIsDistinct() {
        val ids = NotificationChannelCatalog.specs.map { it.id }
        assertEquals(ids.size, ids.toSet().size)
    }

    @Test
    fun statusChannelIsSilent() {
        assertEquals(
            NotificationManager.IMPORTANCE_LOW,
            NotificationChannelCatalog.status.importance,
        )
    }

    @Test
    fun approvalCompletionAndFailureChannelsAlert() {
        // An agent blocked on approval or alerting on completion/failure must not sit on a silent channel.
        assertTrue(
            NotificationChannelCatalog.approval.importance >=
                NotificationManager.IMPORTANCE_HIGH,
        )
        assertTrue(
            NotificationChannelCatalog.completion.importance >=
                NotificationManager.IMPORTANCE_HIGH,
        )
        assertTrue(
            NotificationChannelCatalog.failure.importance >=
                NotificationManager.IMPORTANCE_HIGH,
        )
        assertEquals(
            "clawchat_agent_failure_v1",
            NotificationChannelCatalog.failure.id,
        )
        assertNotEquals(
            NotificationChannelCatalog.status.id,
            NotificationChannelCatalog.approval.id,
        )
        assertNotEquals(
            NotificationChannelCatalog.completion.id,
            NotificationChannelCatalog.failure.id,
        )
    }

    @Test
    fun resultChannelSplitsCompletionAndFailure() {
        assertEquals(
            NotificationChannelCatalog.completion.id,
            NotificationChannelCatalog.forResult(isError = false).id,
        )
        assertEquals(
            NotificationChannelCatalog.failure.id,
            NotificationChannelCatalog.forResult(isError = true).id,
        )
        assertEquals(4, NotificationChannelCatalog.diagnosticSpecs.size)
        assertEquals(
            setOf(
                NotificationChannelSpec.STATUS_ID,
                NotificationChannelSpec.APPROVAL_ID,
                NotificationChannelSpec.COMPLETION_ID,
                NotificationChannelSpec.FAILURE_ID,
            ),
            NotificationChannelCatalog.diagnosticSpecs.map { it.id }.toSet(),
        )
    }

    @Test
    fun noChannelIsDisabled() {
        NotificationChannelCatalog.specs.forEach { spec ->
            assertNotEquals(
                "channel ${spec.id} must not be IMPORTANCE_NONE",
                NotificationManager.IMPORTANCE_NONE,
                spec.importance,
            )
        }
    }

    @Test
    fun everyChannelKeepsTheLockScreenPrivate() {
        NotificationChannelCatalog.specs.forEach { spec ->
            assertTrue("channel ${spec.id} must stay private", spec.lockscreenPrivate)
        }
    }

    @Test
    fun sessionNotificationUsesTheApprovalChannelOnlyWhenBlocked() {
        assertEquals(
            NotificationChannelCatalog.approval.id,
            NotificationChannelCatalog.forSession(needsUserAction = true).id,
        )
        assertEquals(
            NotificationChannelCatalog.status.id,
            NotificationChannelCatalog.forSession(needsUserAction = false).id,
        )
        assertEquals(
            NotificationChannelCatalog.approval.id,
            NotificationChannelCatalog.forBackgroundTask(needsReview = true).id,
        )
        assertEquals(
            NotificationChannelCatalog.status.id,
            NotificationChannelCatalog.forBackgroundTask(needsReview = false).id,
        )
    }
}
