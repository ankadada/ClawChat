package com.anka.clawbot

import android.graphics.Rect
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ClawAccessibilityServiceTest {

    @Test
    fun dispatchStatusReportsDisabledWhenServiceNotRunning() {
        val result = ClawAccessibilityService.dispatch("status", emptyMap())
        assertEquals(true, result["ok"])
        assertEquals(false, result["enabled"])

        val overlay = ClawAccessibilityService.dispatch("overlay_status", mapOf("visible" to true))
        assertEquals(true, overlay["ok"])
        assertEquals(false, overlay["shown"])
    }

    @Test
    fun dispatchActionFailsClosedWhenServiceNotRunning() {
        val result = ClawAccessibilityService.dispatch("dump", emptyMap())
        assertEquals(false, result["ok"])
        assertTrue((result["error"] as String).contains("not enabled"))

        val shotResult = ClawAccessibilityService.dispatch("screenshot", emptyMap())
        assertEquals(false, shotResult["ok"])
        assertTrue((shotResult["error"] as String).contains("not enabled"))
    }

    @Test
    fun findSnapshotByTextPrefersExactThenSubstringMatch() {
        val nodes = listOf(
            ClawAccessibilityService.SnapshotNode(
                id = 1,
                className = "Button",
                text = "Send Message Now",
                desc = "",
                bounds = Rect(0, 0, 100, 50),
                clickable = true,
                editable = false,
                scrollable = false,
                checked = false,
            ),
            ClawAccessibilityService.SnapshotNode(
                id = 2,
                className = "Button",
                text = "Send",
                desc = "",
                bounds = Rect(0, 60, 100, 110),
                clickable = true,
                editable = false,
                scrollable = false,
                checked = false,
            ),
        )

        val exact = ClawAccessibilityService.findSnapshotByText(nodes, "send")
        assertNotNull(exact)
        assertEquals(2, exact!!.id)

        val partial = ClawAccessibilityService.findSnapshotByText(nodes, "message")
        assertNotNull(partial)
        assertEquals(1, partial!!.id)

        assertNull(ClawAccessibilityService.findSnapshotByText(nodes, "nonexistent"))
        assertFalse(ClawAccessibilityService.isRunning())
    }
}
