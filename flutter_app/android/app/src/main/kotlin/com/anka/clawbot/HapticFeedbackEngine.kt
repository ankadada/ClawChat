package com.anka.clawbot

import android.app.NotificationManager
import android.content.Context
import android.media.AudioAttributes
import android.media.AudioManager
import android.os.Build
import android.os.VibrationAttributes
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.provider.Settings
import java.util.concurrent.atomic.AtomicLong

internal enum class HapticTier(val wireName: String) {
    COMPOSED("composed"),
    TUNED("tuned"),
    AMPLITUDE("amplitude"),
    BASIC("basic"),
}

internal enum class HapticPattern(val wireName: String) {
    TAP("tap"),
    STREAM_TICK("streamTick"),
    TOOL_STEP("toolStep"),
    THRESHOLD("threshold"),
    DONE("done"),
    ERROR("error");

    companion object {
        fun parse(raw: String?): HapticPattern? = when (raw?.trim()) {
            "tap" -> TAP
            "streamTick", "stream_tick" -> STREAM_TICK
            "toolStep", "tool_step" -> TOOL_STEP
            "threshold" -> THRESHOLD
            "done" -> DONE
            "error" -> ERROR
            else -> null
        }
    }
}

internal data class HapticCapabilitiesSnapshot(
    val tier: HapticTier,
    val hasVibrator: Boolean,
    val sdkInt: Int,
    val supportsPrimitives: Boolean,
    val supportsPredefinedEffects: Boolean,
    val hasAmplitudeControl: Boolean,
) {
    fun toMap(): Map<String, Any?> = mapOf(
        "tier" to tier.wireName,
        "hasVibrator" to hasVibrator,
        "sdkInt" to sdkInt,
        "supportsPrimitives" to supportsPrimitives,
        "supportsPredefinedEffects" to supportsPredefinedEffects,
        "hasAmplitudeControl" to hasAmplitudeControl,
    )
}

internal enum class HapticExecutionKind {
    SKIP,
    COMPOSED_PRIMITIVES,
    PREDEFINED_EFFECT,
    WAVEFORM,
    ONE_SHOT,
}

internal data class PrimitiveStep(
    val primitiveId: Int,
    val scale: Float,
    val delayMs: Int = 0,
)

internal data class HapticPlan(
    val kind: HapticExecutionKind,
    val primitives: List<PrimitiveStep> = emptyList(),
    val predefinedEffectId: Int? = null,
    val timingsMs: LongArray = longArrayOf(),
    val amplitudes: IntArray = intArrayOf(),
    val durationMs: Long = 0L,
    val amplitude: Int = 0,
    val pulseCount: Int = 0,
)

/**
 * 4-tier hardware-aware haptics engine:
 * - COMPOSED: Android 12+ (API 31+) primitive composition (explicitly skips
 *   Android 11 API 30 `arePrimitivesSupported` HAL quirk)
 * - TUNED: Predefined HAL effects (API 30+)
 * - AMPLITUDE: Variable-amplitude waveforms
 * - BASIC: Eccentric rotor fallback (suppresses continuous stream ticks so
 *   rotor motors never buzz muddily)
 */
internal object HapticFeedbackEngine {
    const val ANDROID_12_API = 31
    const val ANDROID_11_API = 30
    const val STREAM_TICK_MIN_INTERVAL_COMPOSED_MS = 55L
    const val STREAM_TICK_MIN_INTERVAL_TUNED_MS = 70L
    const val STREAM_TICK_MIN_INTERVAL_AMPLITUDE_MS = 220L

    /** Every primitive referenced by [planComposed] must be probed before enabling COMPOSED. */
    val REQUIRED_COMPOSED_PRIMITIVES: IntArray = intArrayOf(
        VibrationEffect.Composition.PRIMITIVE_CLICK,
        VibrationEffect.Composition.PRIMITIVE_TICK,
        VibrationEffect.Composition.PRIMITIVE_QUICK_RISE,
        VibrationEffect.Composition.PRIMITIVE_THUD,
    )

    private val lastStreamTickMs = AtomicLong(0L)

    /**
     * Pure tier classifier for unit testing and runtime probing.
     * Deliberately requires API 31+ for [HapticTier.COMPOSED] to avoid the
     * Android 11 (API 30) `arePrimitivesSupported` quirk.
     */
    fun classifyTier(
        sdkInt: Int,
        hasVibrator: Boolean,
        hasAmplitudeControl: Boolean,
        supportsComposedPrimitives: Boolean,
        supportsPredefinedEffects: Boolean,
    ): HapticTier {
        if (!hasVibrator) return HapticTier.BASIC
        if (sdkInt >= ANDROID_12_API && supportsComposedPrimitives) {
            return HapticTier.COMPOSED
        }
        if (sdkInt >= ANDROID_11_API && supportsPredefinedEffects) {
            return HapticTier.TUNED
        }
        if (hasAmplitudeControl) {
            return HapticTier.AMPLITUDE
        }
        return HapticTier.BASIC
    }

    /**
     * Suppresses haptics when the device is in silent mode, strict DND, or
     * system haptic feedback is disabled.
     */
    fun shouldSuppress(
        ringerMode: Int,
        interruptionFilter: Int,
        systemHapticEnabled: Boolean,
    ): Boolean {
        if (!systemHapticEnabled) return true
        if (ringerMode == AudioManager.RINGER_MODE_SILENT) return true
        if (interruptionFilter == NotificationManager.INTERRUPTION_FILTER_NONE ||
            interruptionFilter == NotificationManager.INTERRUPTION_FILTER_ALARMS
        ) {
            return true
        }
        return false
    }

    /**
     * Pure hardware-tier pattern planner.
     * - `done` is always a 2-pulse confirmation.
     * - `error` is always a 3-pulse warning.
     * - `streamTick` is completely skipped on BASIC rotor motors and heavily
     *   throttled/softened on AMPLITUDE motors to avoid muddy buzzing.
     */
    fun planPattern(
        tier: HapticTier,
        pattern: HapticPattern,
        nowMs: Long = 0L,
        previousStreamTickMs: Long = -10_000L,
    ): HapticPlan {
        if (pattern == HapticPattern.STREAM_TICK) {
            val minInterval = when (tier) {
                HapticTier.BASIC -> return HapticPlan(HapticExecutionKind.SKIP, pulseCount = 0)
                HapticTier.AMPLITUDE -> STREAM_TICK_MIN_INTERVAL_AMPLITUDE_MS
                HapticTier.TUNED -> STREAM_TICK_MIN_INTERVAL_TUNED_MS
                HapticTier.COMPOSED -> STREAM_TICK_MIN_INTERVAL_COMPOSED_MS
            }
            if (nowMs - previousStreamTickMs < minInterval) {
                return HapticPlan(HapticExecutionKind.SKIP, pulseCount = 0)
            }
        }

        return when (tier) {
            HapticTier.COMPOSED -> planComposed(pattern)
            HapticTier.TUNED -> planTuned(pattern)
            HapticTier.AMPLITUDE -> planAmplitude(pattern)
            HapticTier.BASIC -> planBasic(pattern)
        }
    }

    private fun planComposed(pattern: HapticPattern): HapticPlan = when (pattern) {
        HapticPattern.TAP -> HapticPlan(
            kind = HapticExecutionKind.COMPOSED_PRIMITIVES,
            primitives = listOf(PrimitiveStep(VibrationEffect.Composition.PRIMITIVE_CLICK, 0.45f)),
            pulseCount = 1,
        )
        HapticPattern.STREAM_TICK -> HapticPlan(
            kind = HapticExecutionKind.COMPOSED_PRIMITIVES,
            primitives = listOf(PrimitiveStep(VibrationEffect.Composition.PRIMITIVE_TICK, 0.30f)),
            pulseCount = 1,
        )
        HapticPattern.TOOL_STEP -> HapticPlan(
            kind = HapticExecutionKind.COMPOSED_PRIMITIVES,
            primitives = listOf(PrimitiveStep(VibrationEffect.Composition.PRIMITIVE_QUICK_RISE, 0.55f)),
            pulseCount = 1,
        )
        HapticPattern.THRESHOLD -> HapticPlan(
            kind = HapticExecutionKind.COMPOSED_PRIMITIVES,
            primitives = listOf(PrimitiveStep(VibrationEffect.Composition.PRIMITIVE_THUD, 0.70f)),
            pulseCount = 1,
        )
        HapticPattern.DONE -> HapticPlan(
            kind = HapticExecutionKind.COMPOSED_PRIMITIVES,
            primitives = listOf(
                PrimitiveStep(VibrationEffect.Composition.PRIMITIVE_CLICK, 0.55f, 0),
                PrimitiveStep(VibrationEffect.Composition.PRIMITIVE_QUICK_RISE, 0.85f, 65),
            ),
            pulseCount = 2,
        )
        HapticPattern.ERROR -> HapticPlan(
            kind = HapticExecutionKind.COMPOSED_PRIMITIVES,
            primitives = listOf(
                PrimitiveStep(VibrationEffect.Composition.PRIMITIVE_CLICK, 0.75f, 0),
                PrimitiveStep(VibrationEffect.Composition.PRIMITIVE_CLICK, 0.75f, 45),
                PrimitiveStep(VibrationEffect.Composition.PRIMITIVE_THUD, 0.95f, 45),
            ),
            pulseCount = 3,
        )
    }

    private fun planTuned(pattern: HapticPattern): HapticPlan = when (pattern) {
        HapticPattern.TAP -> HapticPlan(
            kind = HapticExecutionKind.PREDEFINED_EFFECT,
            predefinedEffectId = VibrationEffect.EFFECT_CLICK,
            pulseCount = 1,
        )
        HapticPattern.STREAM_TICK -> HapticPlan(
            kind = HapticExecutionKind.PREDEFINED_EFFECT,
            predefinedEffectId = VibrationEffect.EFFECT_TICK,
            pulseCount = 1,
        )
        HapticPattern.TOOL_STEP -> HapticPlan(
            kind = HapticExecutionKind.PREDEFINED_EFFECT,
            predefinedEffectId = VibrationEffect.EFFECT_CLICK,
            pulseCount = 1,
        )
        HapticPattern.THRESHOLD -> HapticPlan(
            kind = HapticExecutionKind.PREDEFINED_EFFECT,
            predefinedEffectId = VibrationEffect.EFFECT_HEAVY_CLICK,
            pulseCount = 1,
        )
        HapticPattern.DONE -> HapticPlan(
            kind = HapticExecutionKind.WAVEFORM,
            timingsMs = longArrayOf(0, 14, 60, 20),
            amplitudes = intArrayOf(0, 120, 0, 195),
            pulseCount = 2,
        )
        HapticPattern.ERROR -> HapticPlan(
            kind = HapticExecutionKind.WAVEFORM,
            timingsMs = longArrayOf(0, 18, 45, 18, 45, 24),
            amplitudes = intArrayOf(0, 175, 0, 175, 0, 230),
            pulseCount = 3,
        )
    }

    private fun planAmplitude(pattern: HapticPattern): HapticPlan = when (pattern) {
        HapticPattern.TAP -> HapticPlan(
            kind = HapticExecutionKind.ONE_SHOT,
            durationMs = 10L,
            amplitude = 90,
            pulseCount = 1,
        )
        HapticPattern.STREAM_TICK -> HapticPlan(
            kind = HapticExecutionKind.ONE_SHOT,
            durationMs = 8L,
            amplitude = 40,
            pulseCount = 1,
        )
        HapticPattern.TOOL_STEP -> HapticPlan(
            kind = HapticExecutionKind.ONE_SHOT,
            durationMs = 14L,
            amplitude = 130,
            pulseCount = 1,
        )
        HapticPattern.THRESHOLD -> HapticPlan(
            kind = HapticExecutionKind.ONE_SHOT,
            durationMs = 20L,
            amplitude = 180,
            pulseCount = 1,
        )
        HapticPattern.DONE -> HapticPlan(
            kind = HapticExecutionKind.WAVEFORM,
            timingsMs = longArrayOf(0, 16, 55, 22),
            amplitudes = intArrayOf(0, 110, 0, 185),
            pulseCount = 2,
        )
        HapticPattern.ERROR -> HapticPlan(
            kind = HapticExecutionKind.WAVEFORM,
            timingsMs = longArrayOf(0, 20, 45, 20, 45, 26),
            amplitudes = intArrayOf(0, 170, 0, 170, 0, 225),
            pulseCount = 3,
        )
    }

    private fun planBasic(pattern: HapticPattern): HapticPlan = when (pattern) {
        HapticPattern.TAP -> HapticPlan(
            kind = HapticExecutionKind.ONE_SHOT,
            durationMs = 12L,
            amplitude = VibrationEffect.DEFAULT_AMPLITUDE,
            pulseCount = 1,
        )
        HapticPattern.STREAM_TICK -> HapticPlan(HapticExecutionKind.SKIP, pulseCount = 0)
        HapticPattern.TOOL_STEP -> HapticPlan(
            kind = HapticExecutionKind.ONE_SHOT,
            durationMs = 16L,
            amplitude = VibrationEffect.DEFAULT_AMPLITUDE,
            pulseCount = 1,
        )
        HapticPattern.THRESHOLD -> HapticPlan(
            kind = HapticExecutionKind.ONE_SHOT,
            durationMs = 22L,
            amplitude = VibrationEffect.DEFAULT_AMPLITUDE,
            pulseCount = 1,
        )
        HapticPattern.DONE -> HapticPlan(
            kind = HapticExecutionKind.WAVEFORM,
            timingsMs = longArrayOf(0, 18, 55, 24),
            amplitudes = intArrayOf(
                0,
                VibrationEffect.DEFAULT_AMPLITUDE,
                0,
                VibrationEffect.DEFAULT_AMPLITUDE,
            ),
            pulseCount = 2,
        )
        HapticPattern.ERROR -> HapticPlan(
            kind = HapticExecutionKind.WAVEFORM,
            timingsMs = longArrayOf(0, 22, 45, 22, 45, 28),
            amplitudes = intArrayOf(
                0,
                VibrationEffect.DEFAULT_AMPLITUDE,
                0,
                VibrationEffect.DEFAULT_AMPLITUDE,
                0,
                VibrationEffect.DEFAULT_AMPLITUDE,
            ),
            pulseCount = 3,
        )
    }

    fun getCapabilities(context: Context): HapticCapabilitiesSnapshot {
        val vibrator = resolveVibrator(context)
        val hasVibrator = vibrator?.hasVibrator() == true
        val sdkInt = Build.VERSION.SDK_INT
        val hasAmplitude = hasVibrator && vibrator?.hasAmplitudeControl() == true

        // Skip Android 11 (API 30) arePrimitivesSupported HAL quirk: probe only on API 31+
        // and verify every primitive used by planComposed() is supported so pulses never drop silently.
        val supportsPrimitives = hasVibrator && sdkInt >= ANDROID_12_API && runCatching {
            vibrator!!.areAllPrimitivesSupported(*REQUIRED_COMPOSED_PRIMITIVES)
        }.getOrDefault(false)

        val supportsEffects = hasVibrator && sdkInt >= ANDROID_11_API && runCatching {
            val res = vibrator!!.areEffectsSupported(
                VibrationEffect.EFFECT_CLICK,
                VibrationEffect.EFFECT_TICK,
            )
            res.size == 2 && res.all { it == Vibrator.VIBRATION_EFFECT_SUPPORT_YES }
        }.getOrDefault(false)

        val tier = classifyTier(
            sdkInt = sdkInt,
            hasVibrator = hasVibrator,
            hasAmplitudeControl = hasAmplitude,
            supportsComposedPrimitives = supportsPrimitives,
            supportsPredefinedEffects = supportsEffects,
        )
        return HapticCapabilitiesSnapshot(
            tier = tier,
            hasVibrator = hasVibrator,
            sdkInt = sdkInt,
            supportsPrimitives = supportsPrimitives,
            supportsPredefinedEffects = supportsEffects,
            hasAmplitudeControl = hasAmplitude,
        )
    }

    fun perform(context: Context, patternName: String?): Boolean {
        val pattern = HapticPattern.parse(patternName) ?: return false
        val capabilities = getCapabilities(context)
        if (!capabilities.hasVibrator) return false
        if (isSuppressedBySystem(context)) return false

        val nowMs = System.currentTimeMillis()
        val prevTick = lastStreamTickMs.get()
        val plan = planPattern(capabilities.tier, pattern, nowMs, prevTick)
        if (plan.kind == HapticExecutionKind.SKIP) return false
        if (pattern == HapticPattern.STREAM_TICK) {
            lastStreamTickMs.set(nowMs)
        }

        val vibrator = resolveVibrator(context) ?: return false
        val effect = buildVibrationEffect(plan) ?: return false
        return runCatching {
            vibrateWithTouchUsage(vibrator, effect)
            true
        }.getOrDefault(false)
    }

    @Suppress("DEPRECATION")
    private fun isSuppressedBySystem(context: Context): Boolean {
        val audioManager = context.getSystemService(AudioManager::class.java)
        val ringerMode = audioManager?.ringerMode ?: AudioManager.RINGER_MODE_NORMAL
        val notificationManager = context.getSystemService(NotificationManager::class.java)
        val interruptionFilter = notificationManager?.currentInterruptionFilter
            ?: NotificationManager.INTERRUPTION_FILTER_ALL
        val hapticSetting = runCatching {
            Settings.System.getInt(
                context.contentResolver,
                Settings.System.HAPTIC_FEEDBACK_ENABLED,
                1,
            )
        }.getOrDefault(1)
        return shouldSuppress(
            ringerMode = ringerMode,
            interruptionFilter = interruptionFilter,
            systemHapticEnabled = hapticSetting != 0,
        )
    }

    private fun buildVibrationEffect(plan: HapticPlan): VibrationEffect? = when (plan.kind) {
        HapticExecutionKind.SKIP -> null
        HapticExecutionKind.COMPOSED_PRIMITIVES -> {
            if (Build.VERSION.SDK_INT < ANDROID_12_API) null
            else {
                val comp = VibrationEffect.startComposition()
                for (step in plan.primitives) {
                    comp.addPrimitive(step.primitiveId, step.scale, step.delayMs)
                }
                comp.compose()
            }
        }
        HapticExecutionKind.PREDEFINED_EFFECT -> {
            plan.predefinedEffectId?.let { VibrationEffect.createPredefined(it) }
        }
        HapticExecutionKind.WAVEFORM -> {
            if (plan.timingsMs.isEmpty()) null
            else VibrationEffect.createWaveform(plan.timingsMs, plan.amplitudes, -1)
        }
        HapticExecutionKind.ONE_SHOT -> {
            if (plan.durationMs <= 0L) null
            else VibrationEffect.createOneShot(plan.durationMs, plan.amplitude)
        }
    }

    @Suppress("DEPRECATION")
    private fun vibrateWithTouchUsage(vibrator: Vibrator, effect: VibrationEffect) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val attrs = VibrationAttributes.Builder()
                .setUsage(VibrationAttributes.USAGE_TOUCH)
                .build()
            vibrator.vibrate(effect, attrs)
        } else {
            val audioAttrs = AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_ASSISTANCE_SONIFICATION)
                .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                .build()
            vibrator.vibrate(effect, audioAttrs)
        }
    }

    @Suppress("DEPRECATION")
    private fun resolveVibrator(context: Context): Vibrator? {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            context.getSystemService(VibratorManager::class.java)?.defaultVibrator
        } else {
            context.getSystemService(Vibrator::class.java)
        }
    }
}
