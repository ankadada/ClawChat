package com.anka.clawbot

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.DashPathEffect
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * Pure JVM-testable geometry helpers for Set-of-Mark node overlays and
 * real-screen pixel coordinate rulers drawn onto downscaled screenshots.
 */
internal object ScreenAnnotationGeometry {
    data class AnnotatedBox(
        val id: Int,
        val left: Float,
        val top: Float,
        val right: Float,
        val bottom: Float,
        val editable: Boolean,
    )

    private const val MIN_SCREEN_SIDE_PX = 12
    private const val MAX_AREA_RATIO = 0.88f

    fun selectAnnotatedBoxes(
        nodes: List<ClawAccessibilityService.SnapshotNode>,
        screenWidth: Int,
        screenHeight: Int,
        bitmapWidth: Int,
        bitmapHeight: Int,
        maxBoxes: Int = 36,
    ): List<AnnotatedBox> {
        if (nodes.isEmpty() || screenWidth <= 0 || screenHeight <= 0 ||
            bitmapWidth <= 0 || bitmapHeight <= 0 || maxBoxes <= 0
        ) {
            return emptyList()
        }

        val scaleX = bitmapWidth.toFloat() / screenWidth.toFloat()
        val scaleY = bitmapHeight.toFloat() / screenHeight.toFloat()
        val screenArea = screenWidth.toFloat() * screenHeight.toFloat()

        val candidates = nodes.filter { node ->
            val w = node.bounds.right - node.bounds.left
            val h = node.bounds.bottom - node.bounds.top
            if (w < MIN_SCREEN_SIDE_PX || h < MIN_SCREEN_SIDE_PX) return@filter false
            val areaRatio = (w.toFloat() * h.toFloat()) / screenArea
            if (areaRatio > MAX_AREA_RATIO) return@filter false
            node.editable || node.clickable || node.scrollable ||
                node.text.isNotEmpty() || node.desc.isNotEmpty()
        }

        // Prioritize editable and clickable targets first while keeping stable ID order.
        val prioritized = candidates.sortedWith(
            compareByDescending<ClawAccessibilityService.SnapshotNode> { it.editable }
                .thenByDescending { it.clickable }
                .thenBy { it.id },
        ).take(maxBoxes)

        return prioritized.map { node ->
            val l = (node.bounds.left * scaleX).coerceIn(0f, bitmapWidth.toFloat())
            val t = (node.bounds.top * scaleY).coerceIn(0f, bitmapHeight.toFloat())
            val r = (node.bounds.right * scaleX).coerceIn(l, bitmapWidth.toFloat())
            val b = (node.bounds.bottom * scaleY).coerceIn(t, bitmapHeight.toFloat())
            AnnotatedBox(
                id = node.id,
                left = l,
                top = t,
                right = r,
                bottom = b,
                editable = node.editable,
            )
        }
    }

    fun computeRulerTicks(
        screenDimension: Int,
        bitmapDimension: Int,
        divisions: Int = 4,
    ): List<Pair<Float, Int>> {
        if (screenDimension <= 0 || bitmapDimension <= 0 || divisions < 2) {
            return emptyList()
        }
        val result = ArrayList<Pair<Float, Int>>(divisions - 1)
        for (i in 1 until divisions) {
            val frac = i.toFloat() / divisions.toFloat()
            val bitmapPos = bitmapDimension * frac
            val screenPx = (screenDimension * frac).roundToInt()
            result.add(bitmapPos to screenPx)
        }
        return result
    }
}

/**
 * Draws lightweight Set-of-Mark `[N]` node bounding boxes and real-screen
 * pixel coordinate rulers onto a mutable downscaled screenshot bitmap so
 * multimodal vision models can tap accurately by `node_id` or real `(x, y)`.
 */
internal object ScreenAnnotationRenderer {
    fun annotateMutableBitmap(
        bitmap: Bitmap,
        nodes: List<ClawAccessibilityService.SnapshotNode>,
        screenWidth: Int,
        screenHeight: Int,
    ): Int {
        val canvas = Canvas(bitmap)
        val bw = bitmap.width
        val bh = bitmap.height
        val effectiveW = if (screenWidth > 0) screenWidth else bw
        val effectiveH = if (screenHeight > 0) screenHeight else bh
        val scaleUnit = max(1f, min(bw, bh) / 540f)

        drawCoordinateRuler(canvas, bw, bh, effectiveW, effectiveH, scaleUnit)

        val boxes = ScreenAnnotationGeometry.selectAnnotatedBoxes(
            nodes = nodes,
            screenWidth = effectiveW,
            screenHeight = effectiveH,
            bitmapWidth = bw,
            bitmapHeight = bh,
        )
        if (boxes.isEmpty()) return 0

        val clickStroke = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            color = Color.argb(220, 239, 68, 68) // crisp coral red
            strokeWidth = 2f * scaleUnit
        }
        val editStroke = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            color = Color.argb(230, 14, 165, 233) // crisp sky blue
            strokeWidth = 2.2f * scaleUnit
        }
        val badgeBgClick = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.FILL
            color = Color.argb(235, 220, 38, 38)
        }
        val badgeBgEdit = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.FILL
            color = Color.argb(235, 2, 132, 199)
        }
        val badgeText = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            textSize = 13f * scaleUnit
            typeface = Typeface.create(Typeface.MONOSPACE, Typeface.BOLD)
        }

        val fm = badgeText.fontMetrics
        val badgePadH = 4f * scaleUnit
        val badgePadV = 2f * scaleUnit
        val badgeH = (fm.descent - fm.ascent) + badgePadV * 2f
        val radius = 3.5f * scaleUnit

        for (box in boxes) {
            val rect = RectF(box.left, box.top, box.right, box.bottom)
            canvas.drawRoundRect(
                rect,
                radius,
                radius,
                if (box.editable) editStroke else clickStroke,
            )

            val label = box.id.toString()
            val textW = badgeText.measureText(label)
            val badgeW = textW + badgePadH * 2f
            val bx = box.left.coerceIn(0f, max(0f, bw - badgeW))
            val by = (box.top - badgeH * 0.25f).coerceIn(0f, max(0f, bh - badgeH))
            val badgeRect = RectF(bx, by, bx + badgeW, by + badgeH)
            canvas.drawRoundRect(
                badgeRect,
                radius,
                radius,
                if (box.editable) badgeBgEdit else badgeBgClick,
            )
            canvas.drawText(
                label,
                bx + badgePadH,
                by + badgePadV - fm.ascent,
                badgeText,
            )
        }
        return boxes.size
    }

    private fun drawCoordinateRuler(
        canvas: Canvas,
        bw: Int,
        bh: Int,
        screenW: Int,
        screenH: Int,
        scaleUnit: Float,
    ) {
        val gridPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            color = Color.argb(90, 255, 255, 255)
            strokeWidth = 1f * scaleUnit
            pathEffect = DashPathEffect(floatArrayOf(6f * scaleUnit, 6f * scaleUnit), 0f)
        }
        val labelBg = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.FILL
            color = Color.argb(165, 15, 23, 42)
        }
        val labelText = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.argb(235, 248, 250, 252)
            textSize = 11f * scaleUnit
            typeface = Typeface.MONOSPACE
        }
        val fm = labelText.fontMetrics
        val pad = 3f * scaleUnit
        val pillH = (fm.descent - fm.ascent) + pad * 2f

        for ((bx, sx) in ScreenAnnotationGeometry.computeRulerTicks(screenW, bw, divisions = 4)) {
            canvas.drawLine(bx, 0f, bx, bh.toFloat(), gridPaint)
            val tag = "x$sx"
            val tw = labelText.measureText(tag)
            val lx = (bx - (tw + pad * 2f) / 2f).coerceIn(0f, max(0f, bw - tw - pad * 2f))
            val rect = RectF(lx, 2f * scaleUnit, lx + tw + pad * 2f, 2f * scaleUnit + pillH)
            canvas.drawRoundRect(rect, 3f * scaleUnit, 3f * scaleUnit, labelBg)
            canvas.drawText(tag, lx + pad, rect.top + pad - fm.ascent, labelText)
        }

        for ((by, sy) in ScreenAnnotationGeometry.computeRulerTicks(screenH, bh, divisions = 6)) {
            canvas.drawLine(0f, by, bw.toFloat(), by, gridPaint)
            val tag = "y$sy"
            val tw = labelText.measureText(tag)
            val ly = (by - pillH / 2f).coerceIn(0f, max(0f, bh - pillH))
            val rect = RectF(2f * scaleUnit, ly, 2f * scaleUnit + tw + pad * 2f, ly + pillH)
            canvas.drawRoundRect(rect, 3f * scaleUnit, 3f * scaleUnit, labelBg)
            canvas.drawText(tag, rect.left + pad, ly + pad - fm.ascent, labelText)
        }
    }
}
