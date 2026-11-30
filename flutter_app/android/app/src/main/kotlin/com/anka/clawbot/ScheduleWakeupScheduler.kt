package com.anka.clawbot

import android.Manifest
import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.util.Log
import androidx.core.content.ContextCompat

internal enum class ScheduleWakeupAction {
    CANCEL,
    NOTIFY_DUE_NOW,
    SCHEDULE_FUTURE,
}

internal object ScheduleWakeupPlanner {
    fun decide(nowMs: Long, nextRunAtMs: Long?): ScheduleWakeupAction {
        if (nextRunAtMs == null || nextRunAtMs <= 0L) return ScheduleWakeupAction.CANCEL
        return if (nextRunAtMs <= nowMs) {
            ScheduleWakeupAction.NOTIFY_DUE_NOW
        } else {
            ScheduleWakeupAction.SCHEDULE_FUTURE
        }
    }
}

internal object ScheduleWakeupScheduler {
    const val ACTION_SCHEDULE_WAKEUP = "com.anka.clawbot.ACTION_SCHEDULE_WAKEUP"
    const val EXTRA_TRIGGER_DUE_SCHEDULES = "triggerDueSchedules"
    private const val PREFS_NAME = "clawchat_schedule_wakeup"
    private const val KEY_NEXT_RUN_MS = "next_run_ms"
    private const val KEY_TASK_TITLE = "task_title"
    private const val KEY_TASK_ID = "task_id"
    private const val ALARM_REQUEST_CODE = 42001
    private const val DUE_NOTIFICATION_ID = 42002

    fun canScheduleExactAlarms(context: Context): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return true
        val am = context.getSystemService(AlarmManager::class.java) ?: return false
        return am.canScheduleExactAlarms()
    }

    fun syncNextWakeup(
        context: Context,
        nextRunAtMs: Long?,
        taskTitle: String?,
        taskId: String?,
    ): Boolean {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        if (nextRunAtMs == null || nextRunAtMs <= 0L) {
            prefs.edit().clear().apply()
            cancelAlarm(context)
            return true
        }
        prefs.edit()
            .putLong(KEY_NEXT_RUN_MS, nextRunAtMs)
            .putString(KEY_TASK_TITLE, taskTitle?.trim().orEmpty())
            .putString(KEY_TASK_ID, taskId?.trim().orEmpty())
            .apply()
        return armAlarm(context, nextRunAtMs, taskTitle)
    }

    fun rescheduleFromStorage(context: Context) {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val nextRunAtMs = prefs.getLong(KEY_NEXT_RUN_MS, 0L)
        if (nextRunAtMs <= 0L) return
        val taskTitle = prefs.getString(KEY_TASK_TITLE, null)
        when (ScheduleWakeupPlanner.decide(System.currentTimeMillis(), nextRunAtMs)) {
            ScheduleWakeupAction.CANCEL -> cancelAlarm(context)
            ScheduleWakeupAction.NOTIFY_DUE_NOW -> {
                if (!AgentTaskService.dispatchScheduledTasksDue()) {
                    showDueWakeupNotification(context, taskTitle)
                }
            }
            ScheduleWakeupAction.SCHEDULE_FUTURE -> {
                armAlarm(context, nextRunAtMs, taskTitle)
            }
        }
    }

    private fun buildAlarmPendingIntent(
        context: Context,
        taskTitle: String?,
    ): PendingIntent {
        val intent = Intent(context, ScheduleWakeupReceiver::class.java).apply {
            action = ACTION_SCHEDULE_WAKEUP
            if (!taskTitle.isNullOrBlank()) {
                putExtra(KEY_TASK_TITLE, taskTitle)
            }
        }
        val flags = PendingIntent.FLAG_UPDATE_CURRENT or
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                PendingIntent.FLAG_IMMUTABLE
            } else {
                0
            }
        return PendingIntent.getBroadcast(context, ALARM_REQUEST_CODE, intent, flags)
    }

    private fun armAlarm(
        context: Context,
        triggerAtMs: Long,
        taskTitle: String?,
    ): Boolean {
        val am = context.getSystemService(AlarmManager::class.java) ?: return false
        val pi = buildAlarmPendingIntent(context, taskTitle)
        val safeTriggerAt = maxOf(triggerAtMs, System.currentTimeMillis() + 1_000L)
        return try {
            when {
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.S -> {
                    if (am.canScheduleExactAlarms()) {
                        am.setExactAndAllowWhileIdle(
                            AlarmManager.RTC_WAKEUP,
                            safeTriggerAt,
                            pi,
                        )
                    } else {
                        am.setAndAllowWhileIdle(
                            AlarmManager.RTC_WAKEUP,
                            safeTriggerAt,
                            pi,
                        )
                    }
                }
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.M -> {
                    am.setExactAndAllowWhileIdle(
                        AlarmManager.RTC_WAKEUP,
                        safeTriggerAt,
                        pi,
                    )
                }
                else -> {
                    am.setExact(AlarmManager.RTC_WAKEUP, safeTriggerAt, pi)
                }
            }
            true
        } catch (e: SecurityException) {
            // Fall back cleanly if exact alarm permission was revoked mid-flight.
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    am.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, safeTriggerAt, pi)
                } else {
                    am.set(AlarmManager.RTC_WAKEUP, safeTriggerAt, pi)
                }
                true
            } catch (inner: Exception) {
                Log.w("ClawChat", "Schedule alarm fallback failed", inner)
                false
            }
        } catch (e: Exception) {
            Log.w("ClawChat", "Schedule alarm registration failed", e)
            false
        }
    }

    fun cancelAlarm(context: Context) {
        val am = context.getSystemService(AlarmManager::class.java) ?: return
        val pi = buildAlarmPendingIntent(context, null)
        try {
            am.cancel(pi)
        } catch (_: Exception) {
        }
    }

    @Suppress("DEPRECATION")
    fun showDueWakeupNotification(context: Context, taskTitle: String?) {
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
            putExtra(EXTRA_TRIGGER_DUE_SCHEDULES, true)
        }
        val pendingFlags = PendingIntent.FLAG_UPDATE_CURRENT or
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                PendingIntent.FLAG_IMMUTABLE
            } else {
                0
            }
        val pendingIntent = PendingIntent.getActivity(
            context,
            DUE_NOTIFICATION_ID,
            launchIntent,
            pendingFlags,
        )
        val cleanTitle = taskTitle?.trim().orEmpty()
        val title = if (cleanTitle.isNotEmpty()) {
            "定时任务到期 · $cleanTitle"
        } else {
            "定时任务到期"
        }
        val text = "点击打开 ClawChat 立即执行该定时任务"
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(context, MainActivity.AGENT_COMPLETE_CHANNEL_ID)
        } else {
            Notification.Builder(context)
        }
        val notification = builder
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(title)
            .setContentText(text)
            .setStyle(Notification.BigTextStyle().bigText(text))
            .setContentIntent(pendingIntent)
            .setAutoCancel(true)
            .setPriority(Notification.PRIORITY_HIGH)
            .setDefaults(Notification.DEFAULT_ALL)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setPublicVersion(
                buildPublicNotification(
                    context,
                    MainActivity.AGENT_COMPLETE_CHANNEL_ID,
                    NotificationPrivacy.scheduledTaskDue(),
                )
            )
            .build()
        manager.notify(DUE_NOTIFICATION_ID, notification)
    }

    fun storedTaskTitle(context: Context): String? {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        return prefs.getString(KEY_TASK_TITLE, null)?.takeIf { it.isNotBlank() }
    }
}

class ScheduleWakeupReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        if (intent?.action != ScheduleWakeupScheduler.ACTION_SCHEDULE_WAKEUP) return
        val dispatched = AgentTaskService.dispatchScheduledTasksDue()
        if (!dispatched) {
            val title = intent.getStringExtra("task_title")
                ?: ScheduleWakeupScheduler.storedTaskTitle(context)
            ScheduleWakeupScheduler.showDueWakeupNotification(context, title)
        }
    }
}

class ScheduleBootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        when (intent?.action) {
            Intent.ACTION_BOOT_COMPLETED,
            Intent.ACTION_MY_PACKAGE_REPLACED,
            Intent.ACTION_TIME_CHANGED,
            Intent.ACTION_TIMEZONE_CHANGED -> {
                ScheduleWakeupScheduler.rescheduleFromStorage(context)
            }
        }
    }
}
