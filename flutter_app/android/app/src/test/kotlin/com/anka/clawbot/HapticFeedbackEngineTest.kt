package com.anka.clawbot

import android.app.NotificationManager
import android.media.AudioManager
import android.os.PowerManager
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class HapticFeedbackEngineTest {
    @Test
    fun classifiesAllFourTiersAndSkipsAndroid11PrimitiveQuirk() {
        // Android 12+ with primitives -> COMPOSED
        assertEquals(
            HapticTier.COMPOSED,
            HapticFeedbackEngine.classifyTier(
                sdkInt = 31,
                hasVibrator = true,
                hasAmplitudeControl = true,
                supportsComposedPrimitives = true,
                supportsPredefinedEffects = true,
            ),
        )

        // Android 11 (API 30) MUST skip COMPOSED even if supportsComposedPrimitives reports true.
        assertEquals(
            HapticTier.TUNED,
            HapticFeedbackEngine.classifyTier(
                sdkInt = 30,
                hasVibrator = true,
                hasAmplitudeControl = true,
                supportsComposedPrimitives = true,
                supportsPredefinedEffects = true,
            ),
        )

        // Android 11 without predefined effects -> AMPLITUDE when amplitude control exists
        assertEquals(
            HapticTier.AMPLITUDE,
            HapticFeedbackEngine.classifyTier(
                sdkInt = 30,
                hasVibrator = true,
                hasAmplitudeControl = true,
                supportsComposedPrimitives = true,
                supportsPredefinedEffects = false,
            ),
        )

        // Eccentric rotor without amplitude control -> BASIC
        assertEquals(
            HapticTier.BASIC,
            HapticFeedbackEngine.classifyTier(
                sdkInt = 34,
                hasVibrator = true,
                hasAmplitudeControl = false,
                supportsComposedPrimitives = false,
                supportsPredefinedEffects = false,
            ),
        )
    }

    @Test
    fun respectsSilentDndAndSystemHapticSetting() {
        assertFalse(
            HapticFeedbackEngine.shouldSuppress(
                ringerMode = AudioManager.RINGER_MODE_NORMAL,
                interruptionFilter = NotificationManager.INTERRUPTION_FILTER_ALL,
                systemHapticEnabled = true,
            ),
        )
        assertTrue(
            HapticFeedbackEngine.shouldSuppress(
                ringerMode = AudioManager.RINGER_MODE_SILENT,
                interruptionFilter = NotificationManager.INTERRUPTION_FILTER_ALL,
                systemHapticEnabled = true,
            ),
        )
        assertTrue(
            HapticFeedbackEngine.shouldSuppress(
                ringerMode = AudioManager.RINGER_MODE_NORMAL,
                interruptionFilter = NotificationManager.INTERRUPTION_FILTER_NONE,
                systemHapticEnabled = true,
            ),
        )
        assertTrue(
            HapticFeedbackEngine.shouldSuppress(
                ringerMode = AudioManager.RINGER_MODE_NORMAL,
                interruptionFilter = NotificationManager.INTERRUPTION_FILTER_ALARMS,
                systemHapticEnabled = true,
            ),
        )
        assertTrue(
            HapticFeedbackEngine.shouldSuppress(
                ringerMode = AudioManager.RINGER_MODE_NORMAL,
                interruptionFilter = NotificationManager.INTERRUPTION_FILTER_ALL,
                systemHapticEnabled = false,
            ),
        )
    }

    @Test
    fun everyComposedPrimitiveUsedInPlansIsProbedInRequiredList() {
        val probed = HapticFeedbackEngine.REQUIRED_COMPOSED_PRIMITIVES.toSet()
        for (pattern in HapticPattern.values()) {
            val plan = HapticFeedbackEngine.planPattern(
                tier = HapticTier.COMPOSED,
                pattern = pattern,
                nowMs = 10_000L,
                previousStreamTickMs = 0L,
            )
            assertEquals(HapticExecutionKind.COMPOSED_PRIMITIVES, plan.kind)
            for (step in plan.primitives) {
                assertTrue(
                    "primitive ${step.primitiveId} used by $pattern must be probed in REQUIRED_COMPOSED_PRIMITIVES",
                    step.primitiveId in probed,
                )
            }
        }
    }

    @Test
    fun doneIsTwoPulseAndErrorIsThreePulseAcrossAllTiers() {
        for (tier in HapticTier.values()) {
            val donePlan = HapticFeedbackEngine.planPattern(tier, HapticPattern.DONE)
            assertEquals("done pulse count for $tier", 2, donePlan.pulseCount)
            assertTrue(donePlan.kind != HapticExecutionKind.SKIP)

            val errorPlan = HapticFeedbackEngine.planPattern(tier, HapticPattern.ERROR)
            assertEquals("error pulse count for $tier", 3, errorPlan.pulseCount)
            assertTrue(errorPlan.kind != HapticExecutionKind.SKIP)
        }
    }

    @Test
    fun streamTickDowngradesAndSuppressesOnBasicAndAmplitudeMotors() {
        // BASIC rotor motor NEVER fires continuous streamTick.
        val basicTick = HapticFeedbackEngine.planPattern(
            tier = HapticTier.BASIC,
            pattern = HapticPattern.STREAM_TICK,
            nowMs = 10_000L,
            previousStreamTickMs = 0L,
        )
        assertEquals(HapticExecutionKind.SKIP, basicTick.kind)

        // AMPLITUDE motor throttles aggressively (<220ms skipped, >=220ms low-amplitude micro pulse).
        val ampSkipped = HapticFeedbackEngine.planPattern(
            tier = HapticTier.AMPLITUDE,
            pattern = HapticPattern.STREAM_TICK,
            nowMs = 1_100L,
            previousStreamTickMs = 1_000L,
        )
        assertEquals(HapticExecutionKind.SKIP, ampSkipped.kind)

        val ampAllowed = HapticFeedbackEngine.planPattern(
            tier = HapticTier.AMPLITUDE,
            pattern = HapticPattern.STREAM_TICK,
            nowMs = 1_250L,
            previousStreamTickMs = 1_000L,
        )
        assertEquals(HapticExecutionKind.ONE_SHOT, ampAllowed.kind)
        assertTrue(ampAllowed.amplitude <= 50)

        // COMPOSED motor fires primitive tick when >=55ms elapsed.
        val composedAllowed = HapticFeedbackEngine.planPattern(
            tier = HapticTier.COMPOSED,
            pattern = HapticPattern.STREAM_TICK,
            nowMs = 1_060L,
            previousStreamTickMs = 1_000L,
        )
        assertEquals(HapticExecutionKind.COMPOSED_PRIMITIVES, composedAllowed.kind)
    }

    @Test
    fun devicePerformanceHelperMapsThermalAndSelectsRefreshRateMode() {
        val none = DevicePerformanceHelper.mapThermalStatus(PowerManager.THERMAL_STATUS_NONE)
        assertFalse(none.shouldDegradeVisuals)
        assertFalse(none.shouldThrottleAnimations)

        val moderate = DevicePerformanceHelper.mapThermalStatus(PowerManager.THERMAL_STATUS_MODERATE)
        assertTrue(moderate.shouldDegradeVisuals)
        assertFalse(moderate.shouldThrottleAnimations)

        val severe = DevicePerformanceHelper.mapThermalStatus(PowerManager.THERMAL_STATUS_SEVERE)
        assertTrue(severe.shouldDegradeVisuals)
        assertTrue(severe.shouldThrottleAnimations)

        val modes = listOf(
            DisplayModeCandidate(1, 1080, 2400, 60f),
            DisplayModeCandidate(2, 1080, 2400, 120f),
            DisplayModeCandidate(3, 1440, 3200, 120f),
        )
        assertEquals(
            0 to 0f,
            DevicePerformanceHelper.selectPreferredDisplaySettings("system", 1080, 2400, modes, false, false),
        )
        assertEquals(
            2 to 120f,
            DevicePerformanceHelper.selectPreferredDisplaySettings("max", 1080, 2400, modes, false, false),
        )
        assertEquals(
            1 to 60f,
            DevicePerformanceHelper.selectPreferredDisplaySettings("auto", 1080, 2400, modes, true, false),
        )
    }
}
