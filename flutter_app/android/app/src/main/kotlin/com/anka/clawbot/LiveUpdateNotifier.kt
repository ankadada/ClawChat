package com.anka.clawbot

import android.Manifest
import android.app.KeyguardManager
import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import androidx.core.content.ContextCompat
import java.util.concurrent.ConcurrentHashMap

internal enum class LiveUpdatePhase {
    RUNNING,
    WAITING,
    APPROVAL,
    DONE,
    FAILED,
}

internal data class LiveUpdatePayload(
    val sessionId: String,
    val sessionTitle: String,
    val status: String,
    val preview: String,
    val toolName: String? = null,
    val needsApproval: Boolean = false,
    val progressPercent: Int? = null,
)

internal data class LiveUpdateDisplayCopy(
    val title: String,
    val text: String,
    val chip: String,
    val redacted: Boolean,
)

internal data class LiveTransitionDecision(
    val shouldHold: Boolean,
    val holdDurationMs: Long,
    val phase: LiveUpdatePhase,
)

internal data class ChannelDiagnosticInput(
    val key: String,
    val id: String,
    val name: String,
    val enabled: Boolean,
    val importance: Int,
)

/**
 * Pure per-session transition tracker that enforces a 1.5s hold window when an
 * active live update moves from running/waiting/approval into a terminal state
 * (DONE / FAILED), preventing status-bar capsule flicker.
 */
internal class LiveUpdateTransitionTracker(
    private val holdMs: Long = LiveUpdateNotifier.TRANSITION_HOLD_MS,
) {
    private val phases = ConcurrentHashMap<String, LiveUpdatePhase>()
    private val holdUntilMs = ConcurrentHashMap<String, Long>()

    fun onTransition(
        sessionId: String,
        nextPhase: LiveUpdatePhase,
        nowMs: Long,
    ): LiveTransitionDecision {
        val previous = phases.put(sessionId, nextPhase)
        val wasActive = previous == LiveUpdatePhase.RUNNING ||
            previous == LiveUpdatePhase.WAITING ||
            previous == LiveUpdatePhase.APPROVAL
        val isTerminal = nextPhase == LiveUpdatePhase.DONE ||
            nextPhase == LiveUpdatePhase.FAILED
        if (wasActive && isTerminal) {
            holdUntilMs[sessionId] = nowMs + holdMs
            return LiveTransitionDecision(
                shouldHold = true,
                holdDurationMs = holdMs,
                phase = nextPhase,
            )
        }
        if (!isTerminal) {
            holdUntilMs.remove(sessionId)
        }
        return LiveTransitionDecision(
            shouldHold = false,
            holdDurationMs = 0L,
            phase = nextPhase,
        )
    }

    fun remainingHoldMs(sessionId: String, nowMs: Long): Long {
        val deadline = holdUntilMs[sessionId] ?: return 0L
        return (deadline - nowMs).coerceAtLeast(0L)
    }

    fun clear(sessionId: String) {
        phases.remove(sessionId)
        holdUntilMs.remove(sessionId)
    }

    fun clearAll() {
        phases.clear()
        holdUntilMs.clear()
    }
}

/**
 * Android 16 Live Updates, HyperOS Focus capsule template, strict lockscreen
 * redaction, 1.5s terminal transition hold, and diagnostics helpers.
 */
internal object LiveUpdateNotifier {
    const val ANDROID_16_API = 36
    const val TRANSITION_HOLD_MS = 1_500L
    const val MAX_CHIP_LENGTH = 6
    const val EXTRA_REQUEST_PROMOTED_ONGOING = "android.requestPromotedOngoing"
    const val EXTRA_HYPEROS_FOCUS_PARAM = "miui.focus.param"
    const val TEST_NOTIFICATION_BASE_ID = 9820

    private val transitionTracker = LiveUpdateTransitionTracker(TRANSITION_HOLD_MS)
    private val pendingHoldDismissals = ConcurrentHashMap<String, Runnable>()
    private val mainHandler by lazy { Handler(Looper.getMainLooper()) }

    fun phaseFor(status: String, needsApproval: Boolean): LiveUpdatePhase {
        if (needsApproval) return LiveUpdatePhase.APPROVAL
        return when (status.lowercase()) {
            "complete", "done" -> LiveUpdatePhase.DONE
            "error", "failed" -> LiveUpdatePhase.FAILED
            "waiting", "queued", "paused" -> LiveUpdatePhase.WAITING
            else -> LiveUpdatePhase.RUNNING
        }
    }

    /**
     * Word-safe <= 6-char status-bar chip mapping for Android 16 Live Updates
     * and HyperOS Focus capsules.
     */
    fun chipLabelFor(phase: LiveUpdatePhase): String = when (phase) {
        LiveUpdatePhase.RUNNING -> "Run"
        LiveUpdatePhase.WAITING -> "Wait"
        LiveUpdatePhase.APPROVAL -> "Ask"
        LiveUpdatePhase.DONE -> "Done"
        LiveUpdatePhase.FAILED -> "Fail"
    }

    fun isErrorSummary(summary: String): Boolean {
        val trimmed = summary.trim()
        return trimmed.startsWith("任务出错") ||
            trimmed.startsWith("任务失败") ||
            trimmed.startsWith("运行出错")
    }

    /**
     * Strict lockscreen redaction: when the keyguard is locked, neither the
     * session title nor reply preview/tool detail may leave the unlock boundary.
     */
    fun buildDisplayCopy(
        payload: LiveUpdatePayload,
        isDeviceLocked: Boolean,
    ): LiveUpdateDisplayCopy {
        val phase = phaseFor(payload.status, payload.needsApproval)
        val chip = chipLabelFor(phase)
        if (isDeviceLocked) {
            val publicCopy = when (phase) {
                LiveUpdatePhase.APPROVAL -> PublicNotificationCopy(
                    "ClawChat",
                    "有工具等待你的确认，解锁后查看",
                )
                LiveUpdatePhase.WAITING -> PublicNotificationCopy(
                    "ClawChat",
                    "任务等待处理中",
                )
                LiveUpdatePhase.DONE -> NotificationPrivacy.sessionStatus("complete")
                LiveUpdatePhase.FAILED -> NotificationPrivacy.sessionStatus("error")
                LiveUpdatePhase.RUNNING -> NotificationPrivacy.sessionStatus(payload.status)
            }
            return LiveUpdateDisplayCopy(
                title = publicCopy.title,
                text = publicCopy.text,
                chip = chip,
                redacted = true,
            )
        }
        val title = payload.sessionTitle.ifBlank { "ClawChat" }
        val text = payload.preview.replace(Regex("\\s+"), " ").trim().take(120)
            .ifBlank {
                when (phase) {
                    LiveUpdatePhase.APPROVAL -> "等待确认操作"
                    LiveUpdatePhase.WAITING -> "排队等待中"
                    LiveUpdatePhase.DONE -> "任务已完成"
                    LiveUpdatePhase.FAILED -> "任务出错"
                    LiveUpdatePhase.RUNNING ->
                        if (payload.toolName.isNullOrBlank()) "正在执行任务..."
                        else "执行工具: ${payload.toolName}"
                }
            }
        return LiveUpdateDisplayCopy(
            title = title,
            text = text,
            chip = chip,
            redacted = false,
        )
    }

    fun isHyperOsDevice(
        manufacturer: String?,
        brand: String?,
        hyperOsVersion: String?,
    ): Boolean {
        if (!hyperOsVersion.isNullOrBlank()) return true
        val vendor = listOfNotNull(manufacturer, brand).joinToString(" ").lowercase()
        return vendor.contains("xiaomi") ||
            vendor.contains("redmi") ||
            vendor.contains("poco")
    }

    /**
     * Builds the HyperOS Focus (`miui.focus.param`) JSON template using pure
     * string escaping so it works identically on Android and plain JVM tests.
     * Always redacts private session text when [isDeviceLocked] is true.
     */
    fun buildHyperOsFocusParam(
        payload: LiveUpdatePayload,
        isDeviceLocked: Boolean,
    ): String {
        val phase = phaseFor(payload.status, payload.needsApproval)
        val copy = buildDisplayCopy(payload, isDeviceLocked)
        val enableFloat = phase == LiveUpdatePhase.APPROVAL
        val title = escapeJson(copy.title)
        val content = escapeJson(copy.text)
        val chip = escapeJson(copy.chip)
        return "{\"param_v2\":{" +
            "\"business\":\"clawchat_agent\"," +
            "\"protocol\":1," +
            "\"ticker\":\"$chip\"," +
            "\"enableFloat\":$enableFloat," +
            "\"updatable\":true," +
            "\"islandOrder\":true," +
            "\"baseInfo\":{\"title\":\"$title\",\"content\":\"$content\",\"type\":1,\"showDivider\":false}," +
            "\"highlightInfo\":{\"title\":\"$chip\",\"type\":1}" +
            "}}"
    }

    private fun escapeJson(raw: String): String {
        val sb = StringBuilder(raw.length + 8)
        for (ch in raw) {
            when (ch) {
                '\\' -> sb.append("\\\\")
                '"' -> sb.append("\\\"")
                '\n' -> sb.append("\\n")
                '\r' -> sb.append("\\r")
                '\t' -> sb.append("\\t")
                else -> if (ch.code < 0x20) sb.append(String.format("\\u%04x", ch.code)) else sb.append(ch)
            }
        }
        return sb.toString()
    }

    fun isKeyguardLocked(context: Context): Boolean = try {
        val km = context.getSystemService(KeyguardManager::class.java)
        km?.isKeyguardLocked == true
    } catch (_: Throwable) {
        false
    }

    /**
     * Decorates a session notification builder with Android 16 promoted ongoing
     * metadata, reflection-safe ProgressStyle, and HyperOS Focus template.
     */
    fun decorateSessionBuilder(
        context: Context,
        builder: Notification.Builder,
        payload: LiveUpdatePayload,
        sdkInt: Int = Build.VERSION.SDK_INT,
    ) {
        val phase = phaseFor(payload.status, payload.needsApproval)
        transitionTracker.onTransition(payload.sessionId, phase, System.currentTimeMillis())
        val locked = isKeyguardLocked(context)
        val copy = buildDisplayCopy(payload, locked)

        val extras = Bundle().apply {
            putString("clawchat.live.phase", phase.name)
            putString("clawchat.live.chip", copy.chip)
            if (sdkInt >= ANDROID_16_API) {
                putBoolean(EXTRA_REQUEST_PROMOTED_ONGOING, true)
            }
            if (isHyperOsDevice(Build.MANUFACTURER, Build.BRAND, readHyperOsVersion())) {
                putString(
                    EXTRA_HYPEROS_FOCUS_PARAM,
                    buildHyperOsFocusParam(payload, locked),
                )
            }
        }
        builder.addExtras(extras)

        if (sdkInt >= ANDROID_16_API) {
            applyAndroid16LiveUpdateStyle(builder, copy.chip, payload.progressPercent)
        }
    }

    private fun applyAndroid16LiveUpdateStyle(
        builder: Notification.Builder,
        chip: String,
        progressPercent: Int?,
    ) {
        runCatching {
            val promotedMethod = Notification.Builder::class.java.getMethod(
                "setRequestPromotedOngoing",
                Boolean::class.javaPrimitiveType,
            )
            promotedMethod.invoke(builder, true)
        }
        runCatching {
            val shortTextMethod = Notification.Builder::class.java.getMethod(
                "setShortCriticalText",
                CharSequence::class.java,
            )
            shortTextMethod.invoke(builder, chip.take(MAX_CHIP_LENGTH))
        }
        if (progressPercent != null) {
            runCatching {
                val styleClass = Class.forName("android.app.Notification\$ProgressStyle")
                val styleInstance = styleClass.getDeclaredConstructor().newInstance()
                val setProgress = styleClass.getMethod("setProgress", Int::class.javaPrimitiveType)
                setProgress.invoke(styleInstance, progressPercent.coerceIn(0, 100))
                val setStyle = Notification.Builder::class.java.getMethod(
                    "setStyle",
                    Notification.Style::class.java,
                )
                setStyle.invoke(builder, styleInstance)
            }
        }
    }

    /**
     * Schedules the 1.5s transition hold when transitioning from active live
     * update into DONE/FAILED, then invokes [onRelease] so the capsule settles
     * cleanly without flicker.
     */
    fun transitionToTerminalWithHold(
        sessionId: String,
        isError: Boolean,
        onRelease: () -> Unit,
    ): Boolean {
        val nextPhase = if (isError) LiveUpdatePhase.FAILED else LiveUpdatePhase.DONE
        val decision = transitionTracker.onTransition(
            sessionId,
            nextPhase,
            System.currentTimeMillis(),
        )
        cancelPendingHold(sessionId)
        if (!decision.shouldHold) {
            transitionTracker.clear(sessionId)
            return false
        }
        val runnable = Runnable {
            pendingHoldDismissals.remove(sessionId)
            transitionTracker.clear(sessionId)
            onRelease()
        }
        pendingHoldDismissals[sessionId] = runnable
        mainHandler.postDelayed(runnable, decision.holdDurationMs)
        return true
    }

    fun cancelPendingHold(sessionId: String) {
        pendingHoldDismissals.remove(sessionId)?.let { mainHandler.removeCallbacks(it) }
    }

    fun clearAllHolds() {
        for ((_, runnable) in pendingHoldDismissals) {
            mainHandler.removeCallbacks(runnable)
        }
        pendingHoldDismissals.clear()
        transitionTracker.clearAll()
    }

    fun decorateResultBuilder(
        context: Context,
        builder: Notification.Builder,
        payload: LiveUpdatePayload,
    ) {
        if (isHyperOsDevice(Build.MANUFACTURER, Build.BRAND, readHyperOsVersion())) {
            val locked = isKeyguardLocked(context)
            builder.addExtras(
                Bundle().apply {
                    putString(
                        EXTRA_HYPEROS_FOCUS_PARAM,
                        buildHyperOsFocusParam(payload, locked),
                    )
                },
            )
        }
    }

    @Suppress("DEPRECATION")
    fun showResultNotification(
        context: Context,
        sessionId: String,
        sessionTitle: String,
        summary: String,
    ) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(
                context,
                Manifest.permission.POST_NOTIFICATIONS,
            ) != PackageManager.PERMISSION_GRANTED
        ) {
            return
        }
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        val launchIntent = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT
            putExtra("navigateToSession", sessionId)
        }
        val notificationId = AgentNotificationIds.completion(sessionId)
        val pendingIntent = PendingIntent.getActivity(
            context,
            notificationId,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val text = summary.ifBlank { "点击查看回复" }
        val isError = isErrorSummary(text)
        val channelSpec = NotificationChannelCatalog.forResult(isError)
        val titleSuffix = when {
            isError -> "任务出错"
            sessionId == "__clawchat_app_update__" -> "下载完成"
            else -> "回复已完成"
        }
        val locked = isKeyguardLocked(context)
        val payload = LiveUpdatePayload(
            sessionId = sessionId,
            sessionTitle = sessionTitle.ifBlank { "ClawChat" },
            status = if (isError) "error" else "complete",
            preview = text,
        )
        val publicCopy = if (isError) {
            NotificationPrivacy.sessionStatus("error")
        } else {
            NotificationPrivacy.completion()
        }
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(context, channelSpec.id)
        } else {
            Notification.Builder(context)
        }
        builder
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle("${sessionTitle.ifBlank { "ClawChat" }} · $titleSuffix")
            .setContentText(text)
            .setStyle(Notification.BigTextStyle().bigText(text))
            .setContentIntent(pendingIntent)
            .setAutoCancel(true)
            .setPriority(Notification.PRIORITY_HIGH)
            .setDefaults(Notification.DEFAULT_ALL)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setPublicVersion(buildPublicNotification(context, channelSpec.id, publicCopy))

        if (isHyperOsDevice(Build.MANUFACTURER, Build.BRAND, readHyperOsVersion())) {
            builder.addExtras(
                Bundle().apply {
                    putString(
                        EXTRA_HYPEROS_FOCUS_PARAM,
                        buildHyperOsFocusParam(payload, locked),
                    )
                },
            )
        }
        manager.notify(notificationId, builder.build())
    }

    /**
     * Pure diagnostics computation for unit testing and settings UI rendering.
     */
    fun computeLiveStatus(
        sdkInt: Int,
        postNotificationsGranted: Boolean,
        notificationsEnabled: Boolean,
        canScheduleExactAlarms: Boolean,
        channels: List<ChannelDiagnosticInput>,
        canPostPromotedNotifications: Boolean,
        manufacturer: String,
        brand: String,
        hyperOsVersion: String?,
    ): Map<String, Any?> {
        val isHyperOs = isHyperOsDevice(manufacturer, brand, hyperOsVersion)
        val android16Supported = sdkInt >= ANDROID_16_API
        val channelMaps = channels.map { ch ->
            mapOf(
                "key" to ch.key,
                "id" to ch.id,
                "name" to ch.name,
                "enabled" to (notificationsEnabled && ch.enabled && ch.importance != NotificationManager.IMPORTANCE_NONE),
                "importance" to ch.importance,
                "isHighImportance" to (notificationsEnabled && ch.enabled && ch.importance >= NotificationManager.IMPORTANCE_HIGH),
            )
        }
        val completionReady = channelMaps.firstOrNull { it["key"] == "completion" }
            ?.get("enabled") == true
        val failureReady = channelMaps.firstOrNull { it["key"] == "failure" }
            ?.get("enabled") == true
        val approvalReady = channelMaps.firstOrNull { it["key"] == "approval" }
            ?.get("enabled") == true

        val (guideType, guideSummary) = when {
            android16Supported && !canPostPromotedNotifications ->
                "android16_live_updates" to "Android 16 支持实时状态胶囊，请在系统通知设置中允许「实时更新」以置顶展示任务进度。"
            isHyperOs ->
                "hyperos_focus" to "检测到小米 HyperOS / MIUI 设备：开启「焦点通知」并保持悬浮通知与锁屏通知权限，可获得实时胶囊体验。"
            android16Supported ->
                "android16_live_updates" to "Android 16 实时更新胶囊已就绪，运行中任务将在状态栏置顶显示。"
            else ->
                "standard" to "标准 Android 通知通道已配置：运行状态静默更新，审批/完成/失败通道分别提醒。"
        }

        val overallReady = postNotificationsGranted &&
            notificationsEnabled &&
            completionReady &&
            failureReady &&
            approvalReady

        return mapOf(
            "granted" to postNotificationsGranted,
            "notificationsEnabled" to notificationsEnabled,
            "canScheduleExactAlarms" to canScheduleExactAlarms,
            "sdkInt" to sdkInt,
            "manufacturer" to manufacturer,
            "isHyperOs" to isHyperOs,
            "hyperOsVersion" to (hyperOsVersion ?: ""),
            "android16Supported" to android16Supported,
            "promotedLiveUpdatesAllowed" to (android16Supported && canPostPromotedNotifications),
            "oemGuideType" to guideType,
            "oemGuideSummary" to guideSummary,
            "overallReady" to overallReady,
            "channels" to channelMaps,
        )
    }

    fun inspectDiagnostics(context: Context): Map<String, Any?> {
        val granted = Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
            ContextCompat.checkSelfPermission(
                context,
                Manifest.permission.POST_NOTIFICATIONS,
            ) == PackageManager.PERMISSION_GRANTED
        val manager = context.getSystemService(NotificationManager::class.java)
        val notificationsEnabled = Build.VERSION.SDK_INT < Build.VERSION_CODES.N ||
            (manager?.areNotificationsEnabled() == true)
        val promotedAllowed = canPostPromotedNotifications(manager, Build.VERSION.SDK_INT)
        val keyForId = mapOf(
            NotificationChannelSpec.STATUS_ID to "status",
            NotificationChannelSpec.APPROVAL_ID to "approval",
            NotificationChannelSpec.COMPLETION_ID to "completion",
            NotificationChannelSpec.FAILURE_ID to "failure",
        )
        val channels = NotificationChannelCatalog.diagnosticSpecs.map { spec ->
            val key = keyForId[spec.id] ?: "status"
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && manager != null) {
                val ch = manager.getNotificationChannel(spec.id)
                ChannelDiagnosticInput(
                    key = key,
                    id = spec.id,
                    name = spec.name,
                    enabled = ch != null && ch.importance != NotificationManager.IMPORTANCE_NONE,
                    importance = ch?.importance ?: spec.importance,
                )
            } else {
                ChannelDiagnosticInput(
                    key = key,
                    id = spec.id,
                    name = spec.name,
                    enabled = notificationsEnabled,
                    importance = spec.importance,
                )
            }
        }
        return computeLiveStatus(
            sdkInt = Build.VERSION.SDK_INT,
            postNotificationsGranted = granted,
            notificationsEnabled = notificationsEnabled,
            canScheduleExactAlarms = ScheduleWakeupScheduler.canScheduleExactAlarms(context),
            channels = channels,
            canPostPromotedNotifications = promotedAllowed,
            manufacturer = Build.MANUFACTURER ?: "",
            brand = Build.BRAND ?: "",
            hyperOsVersion = readHyperOsVersion(),
        )
    }

    @Suppress("DEPRECATION")
    fun sendTestNotification(
        context: Context,
        channelKey: String = "completion",
    ): Map<String, Any?> {
        val spec = NotificationChannelCatalog.byKey(channelKey)
        val granted = Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
            ContextCompat.checkSelfPermission(
                context,
                Manifest.permission.POST_NOTIFICATIONS,
            ) == PackageManager.PERMISSION_GRANTED
        if (!granted) {
            return mapOf(
                "sent" to false,
                "channelId" to spec.id,
                "reason" to "POST_NOTIFICATIONS 未授权",
            )
        }
        val manager = context.getSystemService(NotificationManager::class.java)
            ?: return mapOf(
                "sent" to false,
                "channelId" to spec.id,
                "reason" to "系统通知服务不可用",
            )
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N && !manager.areNotificationsEnabled()) {
            return mapOf(
                "sent" to false,
                "channelId" to spec.id,
                "reason" to "系统通知总开关已关闭",
            )
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val ch = manager.getNotificationChannel(spec.id)
            if (ch != null && ch.importance == NotificationManager.IMPORTANCE_NONE) {
                return mapOf(
                    "sent" to false,
                    "channelId" to spec.id,
                    "reason" to "通道「${spec.name}」已被系统关闭",
                )
            }
        }

        val launchIntent = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT
        }
        val notificationId = TEST_NOTIFICATION_BASE_ID +
            NotificationChannelCatalog.diagnosticSpecs.indexOfFirst { it.id == spec.id }
                .coerceAtLeast(0)
        val pendingIntent = PendingIntent.getActivity(
            context,
            notificationId,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(context, spec.id)
        } else {
            Notification.Builder(context)
        }
        val body = "这是一条来自「${spec.name}」通道的诊断测试通知，锁屏隐私脱敏已生效。"
        builder
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle("ClawChat · 通知诊断测试")
            .setContentText(body)
            .setContentIntent(pendingIntent)
            .setAutoCancel(true)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setPublicVersion(
                buildPublicNotification(
                    context,
                    spec.id,
                    PublicNotificationCopy("ClawChat", "收到一条测试通知"),
                ),
            )
        if (spec.id == NotificationChannelSpec.STATUS_ID) {
            decorateSessionBuilder(
                context,
                builder,
                LiveUpdatePayload(
                    sessionId = "__diagnostic_test__",
                    sessionTitle = "ClawChat",
                    status = "thinking",
                    preview = body,
                    progressPercent = 65,
                ),
            )
        }
        manager.notify(notificationId, builder.build())
        return mapOf(
            "sent" to true,
            "channelId" to spec.id,
            "reason" to "ok",
        )
    }

    private fun canPostPromotedNotifications(
        manager: NotificationManager?,
        sdkInt: Int,
    ): Boolean {
        if (manager == null || sdkInt < ANDROID_16_API) return false
        return runCatching {
            val method = NotificationManager::class.java.getMethod("canPostPromotedNotifications")
            method.invoke(manager) as? Boolean ?: false
        }.getOrDefault(false)
    }

    private fun readHyperOsVersion(): String? = runCatching {
        val sysProps = Class.forName("android.os.SystemProperties")
        val getMethod = sysProps.getMethod("get", String::class.java, String::class.java)
        val hyperOs = getMethod.invoke(null, "ro.mi.os.version.name", "") as? String
        if (!hyperOs.isNullOrBlank()) return@runCatching hyperOs
        val miui = getMethod.invoke(null, "ro.miui.ui.version.name", "") as? String
        miui?.takeIf { it.isNotBlank() }
    }.getOrNull()
}
