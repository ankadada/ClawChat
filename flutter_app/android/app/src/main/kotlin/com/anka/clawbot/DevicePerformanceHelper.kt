package com.anka.clawbot

import android.app.Activity
import android.content.Context
import android.os.Build
import android.os.PowerManager
import android.view.Display

internal data class ThermalSnapshot(
    val statusCode: Int,
    val level: String,
    val shouldDegradeVisuals: Boolean,
    val shouldThrottleAnimations: Boolean,
)

internal data class DisplayModeCandidate(
    val modeId: Int,
    val physicalWidth: Int,
    val physicalHeight: Int,
    val refreshRate: Float,
)

/**
 * Native device thermal snapshot and window refresh-rate mode helper.
 */
internal object DevicePerformanceHelper {
    const val MODE_SYSTEM = "system"
    const val MODE_AUTO = "auto"
    const val MODE_MAX = "max"

    @Volatile
    private var activeRefreshRateMode: String = MODE_AUTO

    fun normalizeRefreshRateMode(raw: String?): String = when (raw?.trim()?.lowercase()) {
        MODE_SYSTEM -> MODE_SYSTEM
        MODE_MAX -> MODE_MAX
        else -> MODE_AUTO
    }

    fun mapThermalStatus(statusCode: Int): ThermalSnapshot = when (statusCode) {
        PowerManager.THERMAL_STATUS_NONE -> ThermalSnapshot(
            statusCode = statusCode,
            level = "none",
            shouldDegradeVisuals = false,
            shouldThrottleAnimations = false,
        )
        PowerManager.THERMAL_STATUS_LIGHT -> ThermalSnapshot(
            statusCode = statusCode,
            level = "light",
            shouldDegradeVisuals = false,
            shouldThrottleAnimations = false,
        )
        PowerManager.THERMAL_STATUS_MODERATE -> ThermalSnapshot(
            statusCode = statusCode,
            level = "moderate",
            shouldDegradeVisuals = true,
            shouldThrottleAnimations = false,
        )
        PowerManager.THERMAL_STATUS_SEVERE -> ThermalSnapshot(
            statusCode = statusCode,
            level = "severe",
            shouldDegradeVisuals = true,
            shouldThrottleAnimations = true,
        )
        PowerManager.THERMAL_STATUS_CRITICAL -> ThermalSnapshot(
            statusCode = statusCode,
            level = "critical",
            shouldDegradeVisuals = true,
            shouldThrottleAnimations = true,
        )
        PowerManager.THERMAL_STATUS_EMERGENCY -> ThermalSnapshot(
            statusCode = statusCode,
            level = "emergency",
            shouldDegradeVisuals = true,
            shouldThrottleAnimations = true,
        )
        PowerManager.THERMAL_STATUS_SHUTDOWN -> ThermalSnapshot(
            statusCode = statusCode,
            level = "shutdown",
            shouldDegradeVisuals = true,
            shouldThrottleAnimations = true,
        )
        else -> ThermalSnapshot(
            statusCode = statusCode,
            level = "unknown",
            shouldDegradeVisuals = false,
            shouldThrottleAnimations = false,
        )
    }

    /**
     * Pure display-mode selector for `system` / `auto` / `max`.
     * Returns `(preferredDisplayModeId, preferredRefreshRate)`.
     */
    fun selectPreferredDisplaySettings(
        mode: String,
        currentWidth: Int,
        currentHeight: Int,
        candidates: List<DisplayModeCandidate>,
        shouldDegradeVisuals: Boolean,
        isPowerSaveMode: Boolean,
    ): Pair<Int, Float> {
        val normalized = normalizeRefreshRateMode(mode)
        if (normalized == MODE_SYSTEM) {
            return 0 to 0f
        }
        val sameRes = candidates.filter {
            it.physicalWidth == currentWidth && it.physicalHeight == currentHeight
        }.ifEmpty { candidates }
        if (sameRes.isEmpty()) {
            return 0 to 0f
        }
        if (normalized == MODE_AUTO) {
            if (shouldDegradeVisuals || isPowerSaveMode) {
                val balanced = sameRes
                    .filter { it.refreshRate <= 65f }
                    .maxByOrNull { it.refreshRate }
                    ?: sameRes.minByOrNull { it.refreshRate }
                return (balanced?.modeId ?: 0) to (balanced?.refreshRate ?: 60f)
            }
            return 0 to 0f
        }
        val highest = sameRes.maxByOrNull { it.refreshRate }
        return (highest?.modeId ?: 0) to (highest?.refreshRate ?: 0f)
    }

    fun getStatus(activity: Activity): Map<String, Any?> {
        val powerManager = activity.getSystemService(Context.POWER_SERVICE) as? PowerManager
        val thermalCode = runCatching {
            powerManager?.currentThermalStatus ?: PowerManager.THERMAL_STATUS_NONE
        }.getOrDefault(PowerManager.THERMAL_STATUS_NONE)
        val thermal = mapThermalStatus(thermalCode)
        val isPowerSave = runCatching {
            powerManager?.isPowerSaveMode == true
        }.getOrDefault(false)

        val display = resolveDisplay(activity)
        val currentHz = runCatching { display?.refreshRate ?: 60f }.getOrDefault(60f)
        val maxHz = runCatching {
            display?.supportedModes?.maxOfOrNull { it.refreshRate } ?: currentHz
        }.getOrDefault(currentHz)

        return mapOf(
            "thermalStatus" to thermal.statusCode,
            "thermalLevel" to thermal.level,
            "shouldDegradeVisuals" to thermal.shouldDegradeVisuals,
            "shouldThrottleAnimations" to thermal.shouldThrottleAnimations,
            "refreshRateMode" to activeRefreshRateMode,
            "currentRefreshRate" to currentHz.toDouble(),
            "maxSupportedRefreshRate" to maxHz.toDouble(),
            "isPowerSaveMode" to isPowerSave,
        )
    }

    fun setRefreshRateMode(activity: Activity, rawMode: String?): Map<String, Any?> {
        val normalized = normalizeRefreshRateMode(rawMode)
        activeRefreshRateMode = normalized

        val powerManager = activity.getSystemService(Context.POWER_SERVICE) as? PowerManager
        val thermalCode = runCatching {
            powerManager?.currentThermalStatus ?: PowerManager.THERMAL_STATUS_NONE
        }.getOrDefault(PowerManager.THERMAL_STATUS_NONE)
        val thermal = mapThermalStatus(thermalCode)
        val isPowerSave = runCatching {
            powerManager?.isPowerSaveMode == true
        }.getOrDefault(false)

        val display = resolveDisplay(activity)
        val currentMode = runCatching { display?.mode }.getOrNull()
        val candidates = runCatching {
            display?.supportedModes?.map {
                DisplayModeCandidate(
                    modeId = it.modeId,
                    physicalWidth = it.physicalWidth,
                    physicalHeight = it.physicalHeight,
                    refreshRate = it.refreshRate,
                )
            } ?: emptyList()
        }.getOrDefault(emptyList())

        val (targetModeId, targetHz) = selectPreferredDisplaySettings(
            mode = normalized,
            currentWidth = currentMode?.physicalWidth ?: 0,
            currentHeight = currentMode?.physicalHeight ?: 0,
            candidates = candidates,
            shouldDegradeVisuals = thermal.shouldDegradeVisuals,
            isPowerSaveMode = isPowerSave,
        )

        val applyWindowParams = {
            runCatching {
                val window = activity.window
                if (window != null) {
                    val params = window.attributes
                    params.preferredDisplayModeId = targetModeId
                    params.preferredRefreshRate = targetHz
                    window.attributes = params
                }
            }
        }
        if (activity is MainActivity) {
            activity.safeRunOnUiThread { applyWindowParams() }
        } else {
            activity.runOnUiThread { applyWindowParams() }
        }

        return getStatus(activity) + mapOf(
            "appliedModeId" to targetModeId,
            "appliedRefreshRate" to targetHz.toDouble(),
        )
    }

    @Suppress("DEPRECATION")
    private fun resolveDisplay(activity: Activity): Display? = runCatching {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            activity.display
        } else {
            activity.windowManager?.defaultDisplay
        }
    }.getOrNull()
}
