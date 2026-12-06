package com.anka.clawbot

import android.accessibilityservice.AccessibilityService
import android.graphics.Bitmap
import android.os.Build
import android.util.Base64
import android.view.Display
import java.io.ByteArrayOutputStream
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

/**
 * Android 11+ (API 30+) on-demand visual screenshot helper backed by
 * [AccessibilityService.takeScreenshot]. Respects both Android's native
 * `FLAG_SECURE` window protection and ClawChat's sensitive-package blocklist,
 * downscales frames for fast multimodal LLM upload, and cleans up all
 * hardware/software buffers deterministically.
 */
internal object ScreenCaptureHelper {
    private const val SCREENSHOT_TIMEOUT_SECONDS = 3L
    private const val JPEG_QUALITY_PRIMARY = 80
    private const val JPEG_QUALITY_COMPACT = 65

    private val captureExecutor = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "clawchat-a11y-screenshot").apply {
            isDaemon = true
        }
    }

    fun captureScreenshotSync(
        service: ClawAccessibilityService,
        excludePackage: String = service.packageName,
        annotate: Boolean = false,
        overlayNodes: List<ClawAccessibilityService.SnapshotNode> = emptyList(),
        screenWidth: Int = 0,
        screenHeight: Int = 0,
        maxDimension: Int = FloatingAssistLogic.MAX_SCREENSHOT_DIMENSION,
        maxBytes: Int = FloatingAssistLogic.MAX_SCREENSHOT_BYTES,
        computeFingerprint: Boolean = false,
    ): Map<String, Any?> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            return mapOf(
                "ok" to false,
                "error" to "当前系统版本低于 Android 11，不支持视觉截屏识屏",
            )
        }

        val (pkg, blocked) = service.inspectForegroundPackageForCapture(excludePackage)
        if (blocked) {
            return mapOf(
                "ok" to false,
                "blocked" to true,
                "packageName" to pkg,
                "error" to "为保护隐私，支付与银行类应用不支持截屏识屏",
            )
        }

        val resultRef = AtomicReference<Map<String, Any?>?>(null)
        val latch = CountDownLatch(1)

        try {
            service.takeScreenshot(
                Display.DEFAULT_DISPLAY,
                captureExecutor,
                object : AccessibilityService.TakeScreenshotCallback {
                    override fun onSuccess(screenshot: AccessibilityService.ScreenshotResult) {
                        try {
                            resultRef.set(
                                encodeScreenshotResult(
                                    screenshot = screenshot,
                                    packageName = pkg,
                                    annotate = annotate,
                                    overlayNodes = overlayNodes,
                                    screenWidth = screenWidth,
                                    screenHeight = screenHeight,
                                    maxDimension = maxDimension,
                                    maxBytes = maxBytes,
                                    computeFingerprint = computeFingerprint,
                                ),
                            )
                        } catch (e: Exception) {
                            resultRef.set(
                                mapOf(
                                    "ok" to false,
                                    "packageName" to pkg,
                                    "error" to (e.message ?: "截屏图像处理失败"),
                                ),
                            )
                        } finally {
                            latch.countDown()
                        }
                    }

                    override fun onFailure(errorCode: Int) {
                        resultRef.set(
                            mapOf(
                                "ok" to false,
                                "packageName" to pkg,
                                "errorCode" to errorCode,
                                "error" to errorMessageForCode(errorCode),
                            ),
                        )
                        latch.countDown()
                    }
                },
            )
        } catch (e: Exception) {
            return mapOf(
                "ok" to false,
                "packageName" to pkg,
                "error" to (e.message ?: "无法调用系统截屏能力"),
            )
        }

        val completed = try {
            latch.await(SCREENSHOT_TIMEOUT_SECONDS, TimeUnit.SECONDS)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            false
        }
        if (!completed) {
            return mapOf(
                "ok" to false,
                "packageName" to pkg,
                "error" to "截屏超时，请稍后重试",
            )
        }
        return resultRef.get() ?: mapOf(
            "ok" to false,
            "packageName" to pkg,
            "error" to "截屏未返回图像数据",
        )
    }

    private fun encodeScreenshotResult(
        screenshot: AccessibilityService.ScreenshotResult,
        packageName: String,
        annotate: Boolean = false,
        overlayNodes: List<ClawAccessibilityService.SnapshotNode> = emptyList(),
        screenWidth: Int = 0,
        screenHeight: Int = 0,
        maxDimension: Int = FloatingAssistLogic.MAX_SCREENSHOT_DIMENSION,
        maxBytes: Int = FloatingAssistLogic.MAX_SCREENSHOT_BYTES,
        computeFingerprint: Boolean = false,
    ): Map<String, Any?> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            return mapOf("ok" to false, "error" to "当前系统不支持截屏识屏")
        }
        val hardwareBuffer = screenshot.hardwareBuffer
        var hardwareBitmap: Bitmap? = null
        var softwareBitmap: Bitmap? = null
        var scaledBitmap: Bitmap? = null
        var annotatedBitmap: Bitmap? = null
        try {
            hardwareBitmap = Bitmap.wrapHardwareBuffer(hardwareBuffer, screenshot.colorSpace)
                ?: return mapOf(
                    "ok" to false,
                    "packageName" to packageName,
                    "error" to "当前页面受系统保护或未返回有效画面",
                )
            softwareBitmap = hardwareBitmap.copy(Bitmap.Config.ARGB_8888, false)
                ?: return mapOf(
                    "ok" to false,
                    "packageName" to packageName,
                    "error" to "截屏图像转换失败",
                )

            // Use full physical display screenshot dimensions so Set-of-Mark
            // bounds and pixel rulers align 1:1 with getBoundsInScreen and
            // dispatchGesture (displayMetrics can exclude nav/status bars).
            val realW = if (softwareBitmap.width > 0) softwareBitmap.width else screenWidth
            val realH = if (softwareBitmap.height > 0) softwareBitmap.height else screenHeight
            val (targetW, targetH) = FloatingAssistLogic.computeScaledDimensions(
                softwareBitmap.width,
                softwareBitmap.height,
                maxDimension,
            )
            if (targetW <= 0 || targetH <= 0) {
                return mapOf("ok" to false, "packageName" to packageName, "error" to "截屏尺寸无效")
            }

            var finalBitmap = if (targetW != softwareBitmap.width || targetH != softwareBitmap.height) {
                scaledBitmap = Bitmap.createScaledBitmap(softwareBitmap, targetW, targetH, true)
                scaledBitmap
            } else {
                softwareBitmap
            }

            var annotatedCount = 0
            if (annotate) {
                val mutableTarget = if (finalBitmap.isMutable) {
                    finalBitmap
                } else {
                    finalBitmap.copy(Bitmap.Config.ARGB_8888, true)?.also {
                        annotatedBitmap = it
                    } ?: finalBitmap
                }
                if (mutableTarget.isMutable) {
                    annotatedCount = ScreenAnnotationRenderer.annotateMutableBitmap(
                        bitmap = mutableTarget,
                        nodes = overlayNodes,
                        screenWidth = realW,
                        screenHeight = realH,
                    )
                    finalBitmap = mutableTarget
                }
            }

            val fingerprint = if (computeFingerprint) sampleContentStripSignature(finalBitmap) else null
            val bytes = compressJpegBounded(finalBitmap, maxBytes)
            val base64 = Base64.encodeToString(bytes, Base64.NO_WRAP)
            val result = mutableMapOf<String, Any?>(
                "ok" to true,
                "packageName" to packageName,
                "imageBase64" to base64,
                "mimeType" to "image/jpeg",
                "width" to finalBitmap.width,
                "height" to finalBitmap.height,
                "screenWidth" to realW,
                "screenHeight" to realH,
                "annotated" to annotate,
                "annotatedCount" to annotatedCount,
                "byteCount" to bytes.size,
            )
            if (fingerprint != null) {
                result["fingerprint"] = fingerprint
            }
            return result
        } finally {
            try {
                val extraAnnotated = annotatedBitmap
                if (extraAnnotated != null &&
                    extraAnnotated !== scaledBitmap &&
                    extraAnnotated !== softwareBitmap
                ) {
                    extraAnnotated.recycle()
                }
            } catch (_: Exception) {
            }
            try {
                if (scaledBitmap != null && scaledBitmap !== softwareBitmap) {
                    scaledBitmap.recycle()
                }
            } catch (_: Exception) {
            }
            try {
                softwareBitmap?.recycle()
            } catch (_: Exception) {
            }
            try {
                hardwareBitmap?.recycle()
            } catch (_: Exception) {
            }
            try {
                hardwareBuffer.close()
            } catch (_: Exception) {
            }
        }
    }

    private fun compressJpegBounded(
        bitmap: Bitmap,
        maxBytes: Int = FloatingAssistLogic.MAX_SCREENSHOT_BYTES,
    ): ByteArray {
        val qualities = if (maxBytes < FloatingAssistLogic.MAX_SCREENSHOT_BYTES) {
            intArrayOf(78, 62, 50)
        } else {
            intArrayOf(JPEG_QUALITY_PRIMARY, JPEG_QUALITY_COMPACT)
        }
        val out = ByteArrayOutputStream()
        var lastBytes = ByteArray(0)
        for (q in qualities) {
            out.reset()
            bitmap.compress(Bitmap.CompressFormat.JPEG, q, out)
            lastBytes = out.toByteArray()
            if (lastBytes.size <= maxBytes) return lastBytes
        }
        return lastBytes
    }

    /**
     * Samples an 8x8 grayscale luma grid across the central content strip
     * (15%..85% X, 18%..82% Y) to detect whether a scroll actually moved page
     * content without being fooled by status-bar clock ticks or bottom bars.
     */
    private fun sampleContentStripSignature(bitmap: Bitmap): IntArray {
        val w = bitmap.width
        val h = bitmap.height
        if (w <= 4 || h <= 4) return IntArray(0)
        val grid = 8
        val sig = IntArray(grid * grid)
        val xStart = (w * 0.15f).toInt()
        val xEnd = (w * 0.85f).toInt().coerceAtLeast(xStart + 1)
        val yStart = (h * 0.18f).toInt()
        val yEnd = (h * 0.82f).toInt().coerceAtLeast(yStart + 1)
        var idx = 0
        for (gy in 0 until grid) {
            val py = (yStart + ((yEnd - yStart) * gy) / (grid - 1)).coerceIn(0, h - 1)
            for (gx in 0 until grid) {
                val px = (xStart + ((xEnd - xStart) * gx) / (grid - 1)).coerceIn(0, w - 1)
                val pixel = bitmap.getPixel(px, py)
                val r = (pixel shr 16) and 0xFF
                val g = (pixel shr 8) and 0xFF
                val b = pixel and 0xFF
                sig[idx++] = (r * 77 + g * 150 + b * 29) shr 8
            }
        }
        return sig
    }

    internal fun errorMessageForCode(errorCode: Int): String = when (errorCode) {
        AccessibilityService.ERROR_TAKE_SCREENSHOT_SECURE_WINDOW ->
            "当前页面受系统安全保护（如支付/密码界面），不支持截屏识屏"
        AccessibilityService.ERROR_TAKE_SCREENSHOT_INTERVAL_TIME_SHORT ->
            "截屏触发过快，请稍等 1 秒后重试"
        AccessibilityService.ERROR_TAKE_SCREENSHOT_NO_ACCESSIBILITY_ACCESS ->
            "无障碍服务未获得截屏权限，请重新开关一次「ClawChat」无障碍服务"
        else ->
            "无法截取当前屏幕画面（错误码 $errorCode）"
    }
}
