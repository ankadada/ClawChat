package com.anka.clawbot

import android.graphics.Rect
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class ScreenAnnotationGeometryTest {

    private fun node(
        id: Int,
        left: Int,
        top: Int,
        right: Int,
        bottom: Int,
        clickable: Boolean = true,
        editable: Boolean = false,
        text: String = "item$id",
    ) = ClawAccessibilityService.SnapshotNode(
        id = id,
        className = if (editable) "EditText" else "TextView",
        text = text,
        desc = "",
        bounds = Rect().apply {
            this.left = left
            this.top = top
            this.right = right
            this.bottom = bottom
        },
        clickable = clickable,
        editable = editable,
        scrollable = false,
        checked = false,
    )

    @Test
    fun selectAnnotatedBoxesScalesCoordinatesAndFiltersTinyOrFullScreenContainers() {
        val nodes = listOf(
            // Full-screen wrapper (> 88% area) -> filtered out.
            node(1, 0, 0, 1080, 2400, clickable = false, text = ""),
            // Tiny 4x4 noise node -> filtered out.
            node(2, 10, 10, 14, 14, clickable = true),
            // Regular clickable button.
            node(3, 100, 200, 500, 400, clickable = true, editable = false),
            // Editable search box -> prioritized first.
            node(4, 54, 120, 1026, 240, clickable = true, editable = true),
        )

        val boxes = ScreenAnnotationGeometry.selectAnnotatedBoxes(
            nodes = nodes,
            screenWidth = 1080,
            screenHeight = 2400,
            bitmapWidth = 540,
            bitmapHeight = 1200,
        )

        assertEquals(2, boxes.size)
        // Editable search box is prioritized ahead of clickable button.
        assertEquals(4, boxes[0].id)
        assertTrue(boxes[0].editable)
        assertEquals(27f, boxes[0].left, 0.5f)
        assertEquals(60f, boxes[0].top, 0.5f)
        assertEquals(513f, boxes[0].right, 0.5f)
        assertEquals(120f, boxes[0].bottom, 0.5f)

        assertEquals(3, boxes[1].id)
        assertEquals(50f, boxes[1].left, 0.5f)
        assertEquals(100f, boxes[1].top, 0.5f)
        assertEquals(250f, boxes[1].right, 0.5f)
        assertEquals(200f, boxes[1].bottom, 0.5f)
    }

    @Test
    fun selectAnnotatedBoxesRespectsMaxBoxesCap() {
        val many = (1..60).map { i ->
            node(i, 20, i * 30, 300, i * 30 + 24, clickable = true)
        }
        val boxes = ScreenAnnotationGeometry.selectAnnotatedBoxes(
            nodes = many,
            screenWidth = 1080,
            screenHeight = 2400,
            bitmapWidth = 540,
            bitmapHeight = 1200,
            maxBoxes = 12,
        )
        assertEquals(12, boxes.size)
    }

    @Test
    fun computeRulerTicksMapsBitmapPositionsToRealScreenPixels() {
        val xTicks = ScreenAnnotationGeometry.computeRulerTicks(
            screenDimension = 1080,
            bitmapDimension = 540,
            divisions = 4,
        )
        assertEquals(3, xTicks.size)
        assertEquals(135f, xTicks[0].first, 0.1f)
        assertEquals(270, xTicks[0].second)
        assertEquals(270f, xTicks[1].first, 0.1f)
        assertEquals(540, xTicks[1].second)
        assertEquals(405f, xTicks[2].first, 0.1f)
        assertEquals(810, xTicks[2].second)
    }
}
