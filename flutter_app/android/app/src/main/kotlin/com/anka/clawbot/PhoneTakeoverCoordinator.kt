package com.anka.clawbot

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import androidx.core.content.ContextCompat
import java.net.URLEncoder
import java.nio.charset.StandardCharsets
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

/**
 * Pure JVM-testable coordinator backing rootless human-in-the-loop takeover
 * (`android_ui` action `request_takeover`). Each waiting request holds a
 * [CountDownLatch] that wakes immediately when resolved from the floating
 * accessibility pill, notification action button, in-app Flutter banner,
 * agent cancellation, or service destruction.
 */
internal class TakeoverRegistry {
    data class PendingRequest(
        val requestId: String,
        val sessionId: String,
        val reason: String,
        val latch: CountDownLatch = CountDownLatch(1),
        val decision: AtomicReference<String?> = AtomicReference(null),
    )

    private val active = ConcurrentHashMap<String, PendingRequest>()

    fun activeCount(): Int = active.size

    fun awaitDecision(
        requestId: String,
        sessionId: String,
        reason: String,
        timeoutMs: Long = DEFAULT_TIMEOUT_MS,
        onStart: () -> Unit = {},
        onFinish: (String) -> Unit = {},
    ): String {
        val cleanId = requestId.trim()
        if (cleanId.isEmpty()) return DECISION_CANCELLED
        val entry = PendingRequest(
            requestId = cleanId,
            sessionId = sessionId.ifBlank { "default" },
            reason = reason.trim(),
        )
        val previous = active.put(cleanId, entry)
        if (previous != null) {
            previous.decision.compareAndSet(null, DECISION_CANCELLED)
            previous.latch.countDown()
        }
        var finalDecision = DECISION_CANCELLED
        try {
            onStart()
            val completed = try {
                entry.latch.await(timeoutMs.coerceAtLeast(1L), TimeUnit.MILLISECONDS)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
                entry.decision.compareAndSet(null, DECISION_CANCELLED)
                true
            }
            finalDecision = if (completed) {
                entry.decision.get() ?: DECISION_TIMEOUT
            } else {
                entry.decision.compareAndSet(null, DECISION_TIMEOUT)
                entry.decision.get() ?: DECISION_TIMEOUT
            }
            return finalDecision
        } finally {
            active.remove(cleanId, entry)
            runCatching { onFinish(finalDecision) }
        }
    }

    fun resolve(requestId: String, decision: String): Boolean {
        val cleanId = requestId.trim()
        val normalized = decision.trim().lowercase()
        if (cleanId.isEmpty() || normalized !in VALID_DECISIONS) return false
        val entry = active[cleanId] ?: return false
        val won = entry.decision.compareAndSet(null, normalized)
        if (won) {
            entry.latch.countDown()
        }
        return won
    }

    fun cancelAll(decision: String = DECISION_CANCELLED) {
        val normalized = if (decision in VALID_DECISIONS) decision else DECISION_CANCELLED
        for (entry in active.values) {
            if (entry.decision.compareAndSet(null, normalized)) {
                entry.latch.countDown()
            }
        }
    }

    companion object {
        const val DECISION_DONE = "done"
        const val DECISION_SKIPPED = "skipped"
        const val DECISION_CANCELLED = "cancelled"
        const val DECISION_TIMEOUT = "timeout"
        const val DEFAULT_TIMEOUT_MS = 10 * 60_000L
        private val VALID_DECISIONS = setOf(DECISION_DONE, DECISION_SKIPPED, DECISION_CANCELLED)
    }
}

internal object PhoneTakeoverCoordinator {
    const val ACTION_TAKEOVER_DECISION = "com.anka.clawbot.phone.TAKEOVER_DECISION"
    const val EXTRA_REQUEST_ID = "requestId"
    const val EXTRA_DECISION = "decision"

    val registry = TakeoverRegistry()

    fun awaitDecision(
        requestId: String,
        sessionId: String,
        reason: String,
        timeoutMs: Long = TakeoverRegistry.DEFAULT_TIMEOUT_MS,
        onStart: () -> Unit = {},
        onFinish: (String) -> Unit = {},
    ): String = registry.awaitDecision(
        requestId = requestId,
        sessionId = sessionId,
        reason = reason,
        timeoutMs = timeoutMs,
        onStart = onStart,
        onFinish = onFinish,
    )

    fun resolve(requestId: String, decision: String): Boolean =
        registry.resolve(requestId, decision)

    fun cancelAll(decision: String = TakeoverRegistry.DECISION_CANCELLED) =
        registry.cancelAll(decision)
}

/**
 * Lock-screen-private notification prompting the user to complete a manual step
 * (CAPTCHA, login, 2FA, payment) and tap "处理好了" or "跳过".
 */
internal object PhoneTakeoverNotifier {
    @Suppress("DEPRECATION")
    fun show(
        context: Context,
        sessionId: String,
        requestId: String,
        reason: String,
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
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N && !manager.areNotificationsEnabled()) {
            return
        }
        val cleanSession = sessionId.ifBlank { "default" }
        val cleanReason = reason.trim().ifEmpty { "请完成当前页面的手动操作（如验证、登录或支付）" }.take(220)
        val notificationId = AgentNotificationIds.takeover(cleanSession)

        val openIntent = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT
            putExtra("navigateToSession", cleanSession)
        }
        val openPending = PendingIntent.getActivity(
            context,
            notificationId,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val donePending = actionPendingIntent(
            context = context,
            requestId = requestId,
            decision = TakeoverRegistry.DECISION_DONE,
            requestCode = notificationId + 1,
        )
        val skipPending = actionPendingIntent(
            context = context,
            requestId = requestId,
            decision = TakeoverRegistry.DECISION_SKIPPED,
            requestCode = notificationId + 2,
        )

        val spec = NotificationChannelCatalog.approval
        val channelId = spec.id
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            manager.getNotificationChannel(channelId) == null
        ) {
            val channel = NotificationChannel(spec.id, spec.name, spec.importance).apply {
                description = spec.description
                lockscreenVisibility = Notification.VISIBILITY_PRIVATE
            }
            runCatching { manager.createNotificationChannel(channel) }
        }
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(context, channelId)
        } else {
            Notification.Builder(context)
        }
        val notification = builder
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle("ClawChat 需要你处理一步")
            .setContentText(cleanReason)
            .setStyle(Notification.BigTextStyle().bigText(cleanReason))
            .setContentIntent(openPending)
            .setOngoing(true)
            .setCategory(Notification.CATEGORY_REMINDER)
            .setPriority(Notification.PRIORITY_HIGH)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setPublicVersion(
                buildPublicNotification(
                    context,
                    channelId,
                    NotificationPrivacy.takeoverNeeded(),
                ),
            )
            .addAction(R.mipmap.ic_launcher, "处理好了", donePending)
            .addAction(R.mipmap.ic_launcher, "跳过", skipPending)
            .build()
        runCatching { manager.notify(notificationId, notification) }
    }

    fun cancel(context: Context, sessionId: String) {
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        val cleanSession = sessionId.ifBlank { "default" }
        runCatching { manager.cancel(AgentNotificationIds.takeover(cleanSession)) }
    }

    private fun actionPendingIntent(
        context: Context,
        requestId: String,
        decision: String,
        requestCode: Int,
    ): PendingIntent {
        val encodedId = URLEncoder.encode(requestId, StandardCharsets.UTF_8.name()).replace("+", "%20")
        val intent = Intent(context, PhoneTakeoverActionReceiver::class.java).apply {
            action = PhoneTakeoverCoordinator.ACTION_TAKEOVER_DECISION
            data = Uri.parse("clawchat-takeover://$encodedId/$decision")
            setPackage(context.packageName)
            putExtra(PhoneTakeoverCoordinator.EXTRA_REQUEST_ID, requestId)
            putExtra(PhoneTakeoverCoordinator.EXTRA_DECISION, decision)
        }
        return PendingIntent.getBroadcast(
            context,
            requestCode,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }
}

class PhoneTakeoverActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != PhoneTakeoverCoordinator.ACTION_TAKEOVER_DECISION) return
        val requestId = intent.getStringExtra(PhoneTakeoverCoordinator.EXTRA_REQUEST_ID) ?: return
        val decision = intent.getStringExtra(PhoneTakeoverCoordinator.EXTRA_DECISION) ?: return
        PhoneTakeoverCoordinator.resolve(requestId, decision)
    }
}
