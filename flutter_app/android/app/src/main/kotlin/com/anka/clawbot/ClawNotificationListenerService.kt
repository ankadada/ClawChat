package com.anka.clawbot

import android.app.Notification
import android.content.ComponentName
import android.content.Context
import android.provider.Settings
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification

/**
 * Pure JVM-testable bounded in-memory notification ring buffer.
 * Never persists notifications to disk, strictly excludes ClawChat itself and
 * sensitive banking/payment apps, bounds text lengths, and expires entries
 * automatically after [ttlMs].
 */
internal class NotificationHistoryBuffer(
    private val maxEntries: Int = 50,
    private val ttlMs: Long = 2 * 60 * 60 * 1000L,
    private val selfPackage: String = "com.anka.clawbot",
) {
    data class NotificationEntry(
        val id: String,
        val packageName: String,
        val appName: String,
        val title: String,
        val text: String,
        val postedAtMs: Long,
    ) {
        fun toMap(): Map<String, Any> = mapOf(
            "packageName" to packageName,
            "appName" to appName,
            "title" to title,
            "text" to text,
            "postedAtMs" to postedAtMs,
        )
    }

    private val entries = ArrayList<NotificationEntry>()

    @Synchronized
    fun record(entry: NotificationEntry, nowMs: Long = System.currentTimeMillis()): Boolean {
        val pkg = entry.packageName.trim()
        if (pkg.isEmpty() || pkg == selfPackage) return false
        if (FloatingAssistLogic.isSensitivePackage(pkg)) return false

        val cleanTitle = entry.title.replace(Regex("\\s+"), " ").trim().take(160)
        val cleanText = entry.text.replace(Regex("\\s+"), " ").trim().take(160)
        if (cleanTitle.isEmpty() && cleanText.isEmpty()) return false

        pruneExpiredLocked(nowMs)
        entries.removeAll { it.id == entry.id }
        entries.add(
            0,
            entry.copy(
                packageName = pkg,
                appName = entry.appName.trim().ifEmpty { pkg }.take(64),
                title = cleanTitle,
                text = cleanText,
            ),
        )
        entries.sortByDescending { it.postedAtMs }
        while (entries.size > maxEntries) {
            entries.removeAt(entries.lastIndex)
        }
        return true
    }

    @Synchronized
    fun query(
        query: String = "",
        packageName: String = "",
        limit: Int = 15,
        nowMs: Long = System.currentTimeMillis(),
    ): List<NotificationEntry> {
        pruneExpiredLocked(nowMs)
        val q = query.trim().lowercase()
        val pkgFilter = packageName.trim().lowercase()
        val cap = limit.coerceIn(1, 30)
        val out = ArrayList<NotificationEntry>(cap)
        for (entry in entries) {
            if (pkgFilter.isNotEmpty() && !entry.packageName.lowercase().contains(pkgFilter)) {
                continue
            }
            if (q.isNotEmpty()) {
                val hay = "${entry.appName} ${entry.packageName} ${entry.title} ${entry.text}".lowercase()
                if (!hay.contains(q)) continue
            }
            out.add(entry)
            if (out.size >= cap) break
        }
        return out
    }

    @Synchronized
    fun clear() {
        entries.clear()
    }

    private fun pruneExpiredLocked(nowMs: Long) {
        val cutoff = nowMs - ttlMs
        entries.removeAll { it.postedAtMs < cutoff }
    }
}

/**
 * Opt-in rootless Android [NotificationListenerService] that retains only a
 * bounded in-memory ring buffer of recent non-sensitive notifications so the
 * user can ask ClawChat to check recent pickup codes, delivery updates, or
 * missed reminders via `phone_read(listNotifications)`.
 */
class ClawNotificationListenerService : NotificationListenerService() {

    override fun onListenerConnected() {
        super.onListenerConnected()
        connected = true
        seedFromActiveNotifications()
    }

    override fun onListenerDisconnected() {
        connected = false
        super.onListenerDisconnected()
    }

    override fun onDestroy() {
        connected = false
        historyBuffer.clear()
        super.onDestroy()
    }

    override fun onNotificationPosted(sbn: StatusBarNotification?) {
        if (sbn == null) return
        ingestStatusBarNotification(sbn)
    }

    private fun seedFromActiveNotifications() {
        try {
            val active = activeNotifications ?: return
            for (sbn in active) {
                ingestStatusBarNotification(sbn)
            }
        } catch (_: Exception) {
        }
    }

    private fun ingestStatusBarNotification(sbn: StatusBarNotification) {
        if (sbn.isOngoing) return
        val notification = sbn.notification ?: return
        if (notification.visibility == Notification.VISIBILITY_SECRET) return
        val category = notification.category
        if (category == Notification.CATEGORY_CALL ||
            category == Notification.CATEGORY_SERVICE ||
            category == Notification.CATEGORY_TRANSPORT ||
            category == Notification.CATEGORY_PROGRESS
        ) {
            return
        }
        val pkg = sbn.packageName.orEmpty()
        if (pkg.isEmpty() || pkg == packageName || FloatingAssistLogic.isSensitivePackage(pkg)) {
            return
        }
        val extras = notification.extras ?: return
        val title = extras.getCharSequence(Notification.EXTRA_TITLE)?.toString().orEmpty()
        val bigText = extras.getCharSequence(Notification.EXTRA_BIG_TEXT)?.toString().orEmpty()
        val text = bigText.ifBlank {
            extras.getCharSequence(Notification.EXTRA_TEXT)?.toString().orEmpty()
        }
        val appName = try {
            val info = packageManager.getApplicationInfo(pkg, 0)
            packageManager.getApplicationLabel(info).toString()
        } catch (_: Exception) {
            pkg
        }
        historyBuffer.record(
            NotificationHistoryBuffer.NotificationEntry(
                id = sbn.key ?: "$pkg:${sbn.id}:${sbn.postTime}",
                packageName = pkg,
                appName = appName,
                title = title,
                text = text,
                postedAtMs = if (sbn.postTime > 0L) sbn.postTime else System.currentTimeMillis(),
            ),
        )
    }

    companion object {
        @Volatile
        private var connected = false

        internal val historyBuffer = NotificationHistoryBuffer()

        fun isAccessEnabled(context: Context): Boolean {
            if (connected) return true
            return try {
                val flat = Settings.Secure.getString(
                    context.contentResolver,
                    "enabled_notification_listeners",
                ).orEmpty()
                val expected = ComponentName(context, ClawNotificationListenerService::class.java)
                    .flattenToString()
                val shortExpected = ComponentName(context, ClawNotificationListenerService::class.java)
                    .flattenToShortString()
                flat.contains(expected) || flat.contains(shortExpected)
            } catch (_: Exception) {
                false
            }
        }

        fun listRecent(
            context: Context,
            query: String = "",
            packageName: String = "",
            limit: Int = 15,
        ): Map<String, Any?> {
            if (!isAccessEnabled(context)) {
                return mapOf(
                    "ok" to false,
                    "error" to "notification_access_disabled",
                    "message" to "通知使用权未开启。请调用 phone_act(openNotificationAccessSettings) 或引导用户在系统设置 → 通知使用权中允许 ClawChat。",
                )
            }
            val items = historyBuffer.query(
                query = query,
                packageName = packageName,
                limit = limit,
            )
            val result = mutableMapOf<String, Any?>(
                "ok" to true,
                "connected" to connected,
                "count" to items.size,
                "notifications" to items.map { it.toMap() },
            )
            if (!connected && items.isEmpty()) {
                result["hint"] = "通知使用权已开启但系统服务尚未完成绑定；若长期为空，可在系统「通知使用权」中关闭再重新开启 ClawChat。"
            }
            return result
        }
    }
}
